//! Crash-proof OS-level cross-agent foreground lease.
//!
//! Background automation runs concurrently across independent agent processes without touching
//! this lock. Only explicit `enter_foreground()` acquires it: a `flock` on a user-private lockfile
//! (`0600`) serializes foreground screen control across the agents sharing one desktop. If the
//! holding process dies, the kernel releases the lock immediately.

use std::fs::{DirBuilder, File, OpenOptions, Permissions, TryLockError};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};

use crate::driver::DriverError;
use crate::receipt::RefusalCode;

/// How long to queue before refusing with `RefusalCode::ForegroundBusy`.
const WAIT: Duration = Duration::from_secs(2);

/// Exclusive OS file lock held for the lifetime of an active foreground reservation.
pub struct CrossAgentForegroundLease {
    file: File,
}

#[allow(unsafe_code, reason = "read effective uid via POSIX geteuid")]
fn current_euid() -> u32 {
    // SAFETY: `geteuid` is always safe and cannot fail.
    unsafe { libc::geteuid() }
}

pub(crate) fn computah_lock_dir() -> PathBuf {
    std::env::home_dir().map_or_else(
        || std::env::temp_dir().join(format!("computah-{}", current_euid())),
        |home| home.join("Library/Application Support/Computah"),
    )
}

pub(crate) fn ensure_private_dir(dir: &Path) -> Result<(), DriverError> {
    if let Ok(meta) = std::fs::symlink_metadata(dir) {
        if meta.file_type().is_symlink() || !meta.is_dir() {
            return Err(DriverError::new(format!("private dir {} is not a real directory", dir.display())));
        }
    } else {
        DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)
            .map_err(|err| DriverError::new(format!("failed to create private dir {}: {err}", dir.display())))?;
    }
    let mut meta = std::fs::symlink_metadata(dir)
        .map_err(|err| DriverError::new(format!("failed to stat private dir {}: {err}", dir.display())))?;
    if !meta.file_type().is_symlink() && meta.is_dir() && meta.uid() == current_euid() && (meta.mode() & 0o777) != 0o700
    {
        std::fs::set_permissions(dir, Permissions::from_mode(0o700))
            .map_err(|err| DriverError::new(format!("failed to secure private dir {}: {err}", dir.display())))?;
        meta = std::fs::symlink_metadata(dir)
            .map_err(|err| DriverError::new(format!("failed to stat private dir {}: {err}", dir.display())))?;
    }
    if meta.file_type().is_symlink() || !meta.is_dir() || meta.uid() != current_euid() || (meta.mode() & 0o777) != 0o700
    {
        return Err(DriverError::new(format!(
            "private dir {} failed ownership/mode check (uid={}, mode={:o})",
            dir.display(),
            meta.uid(),
            meta.mode() & 0o777
        )));
    }
    Ok(())
}

pub(crate) fn private_capture_dir() -> Result<PathBuf, DriverError> {
    let dir = computah_lock_dir().join("captures");
    ensure_private_dir(&dir)?;
    Ok(dir)
}

pub(crate) fn open_lockfile(path: &Path) -> Result<File, DriverError> {
    if let Some(parent) = path.parent() {
        ensure_private_dir(parent)?;
    }
    let mut opts = OpenOptions::new();
    opts.read(true).write(true).create(true).truncate(false);
    opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    let file = opts
        .open(path)
        .map_err(|err| DriverError::new(format!("failed to open lockfile {}: {err}", path.display())))?;
    file.set_permissions(Permissions::from_mode(0o600))
        .map_err(|err| DriverError::new(format!("failed to secure lockfile {}: {err}", path.display())))?;
    Ok(file)
}

fn read_holder_hint(file: &mut File) -> String {
    let mut buf = String::new();
    if file.seek(SeekFrom::Start(0)).is_ok() && file.read_to_string(&mut buf).is_ok() {
        let trimmed = buf.trim();
        if !trimmed.is_empty() && trimmed.len() <= 200 {
            return format!(" ({trimmed})");
        }
    }
    String::new()
}

impl CrossAgentForegroundLease {
    /// Take the lock every agent of this user shares.
    pub fn acquire_shared(foreground_id: &str) -> Result<Self, DriverError> {
        Self::acquire(&computah_lock_dir().join("foreground.lock"), WAIT, foreground_id)
    }

    fn acquire(lock_path: &Path, wait: Duration, foreground_id: &str) -> Result<Self, DriverError> {
        let mut file = open_lockfile(lock_path)?;
        let deadline = Instant::now() + wait;
        loop {
            match file.try_lock() {
                Ok(()) => {
                    drop(file.set_len(0));
                    drop(file.seek(SeekFrom::Start(0)));
                    drop(writeln!(file, "pid={} foreground_id={}", std::process::id(), foreground_id));
                    drop(file.flush());
                    return Ok(Self { file });
                }
                Err(TryLockError::WouldBlock) => {
                    let now = Instant::now();
                    if now >= deadline {
                        let hint = read_holder_hint(&mut file);
                        return Err(DriverError::refused(
                            RefusalCode::ForegroundBusy,
                            format!(
                                "another agent holds foreground screen control{hint}; retry shortly or continue in background mode"
                            ),
                        ));
                    }
                    thread::sleep((deadline - now).min(Duration::from_millis(25)));
                }
                Err(TryLockError::Error(err)) => {
                    return Err(DriverError::new(format!("foreground lease lock failed: {err}")));
                }
            }
        }
    }
}

impl Drop for CrossAgentForegroundLease {
    fn drop(&mut self) {
        drop(self.file.set_len(0));
        drop(self.file.unlock());
    }
}

/// Who holds the foreground at one poll. `Nobody`: the gap between two holders, before the new one activates a window.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ForegroundNow {
    Target,
    Nobody,
    Other,
}

/// Another window can take the foreground straight back (an elevated app), so activation counts only when the target
/// holds it `checks` polls in a row, `step` apart. `None`: it never moved; a retry may help. `Some(false)`: it moved (to
/// the target or the gap before it), then another window took it; retrying only flashes the target until a grab lasts.
pub fn foreground_held(checks: u32, step: Duration, now: impl Fn() -> ForegroundNow) -> Option<bool> {
    let (mut moved, mut held) = (false, 0);
    for _ in 0..checks * 2 {
        match now() {
            ForegroundNow::Target => held += 1,
            ForegroundNow::Nobody => held = 0,
            ForegroundNow::Other => return moved.then_some(false),
        }
        moved = true;
        if held == checks {
            return Some(true);
        }
        std::thread::sleep(step);
    }
    None
}

#[cfg(test)]
mod tests {
    use std::thread;
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    use crate::receipt::RefusalCode;

    use super::CrossAgentForegroundLease;

    fn unique_lock_dir(tag: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos());
        std::env::temp_dir().join(format!("computah-fg-lease-test-{tag}-{}-{nanos}", std::process::id()))
    }

    #[test]
    fn foreground_lease_blocks_second_holder_then_grants_after_release() -> Result<(), String> {
        struct CleanupDir(std::path::PathBuf);
        impl Drop for CleanupDir {
            fn drop(&mut self) {
                drop(std::fs::remove_dir_all(&self.0));
            }
        }
        let dir = unique_lock_dir("contend");
        let _cleanup = CleanupDir(dir.clone());
        let path = dir.join("fg.lock");
        let acquire = |wait_ms, id| CrossAgentForegroundLease::acquire(&path, Duration::from_millis(wait_ms), id);

        let first = acquire(40, "fg-1").map_err(|e| e.message)?;

        // Immediate contender times out with ForegroundBusy.
        let busy = acquire(40, "fg-2");
        assert_eq!(busy.err().and_then(|e| e.refusal), Some(RefusalCode::ForegroundBusy));

        // Release first holder from another thread after 60 ms; queued contender must succeed.
        let releaser = thread::spawn(move || {
            thread::sleep(Duration::from_millis(60));
            drop(first);
        });
        let second = acquire(2_500, "fg-3").map_err(|e| e.message)?;
        drop(second);
        drop(releaser.join());
        Ok(())
    }
}
