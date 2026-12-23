//! `start { launch_if_closed: true, open_paths: [...] }`: launch a closed, non-blocked app by
//! bundle ID strictly in the background (optionally opening validated document paths), then wait
//! (bounded, shutdown-aware) for it to appear before leasing it.

use std::path::Path;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::{Duration, Instant};

use crate::driver::DriverError;
use crate::policy::blocked_app_reason;
use crate::protocol::{AppInfo, StartRequest};
use crate::receipt::RefusalCode;

use super::ComputerEngine;
use super::validate::resolve_app;

const LAUNCH_WAIT: Duration = Duration::from_secs(12);
const LAUNCH_POLL: Duration = Duration::from_millis(150);

/// A launchable bundle ID (`com.apple.TextEdit`): no leading flags (`-`), whitespace, path traversal, or shell
/// metacharacters.
fn is_launchable_bundle_id(id: &str) -> bool {
    id.len() <= 255
        && id.contains('.')
        && !id.contains("..")
        && id.starts_with(|c: char| c.is_ascii_alphanumeric())
        && id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
}

const BLOCKED_OPEN_EXTS: &[&str] = &[
    "app", "command", "terminal", "workflow", "pkg", "mpkg", "dmg", "scpt", "applescript", "action", "sh",
];

/// Validate every document path is absolute, non-executable, exists, and canonicalizes to UTF-8.
fn canonicalize_open_paths(paths: &[String]) -> Result<Vec<String>, DriverError> {
    let mut out = Vec::with_capacity(paths.len());
    for raw in paths {
        let p = Path::new(raw);
        if raw.trim().is_empty() || !p.is_absolute() {
            return Err(DriverError::refused(RefusalCode::InvalidAction, "open_paths entries must be absolute paths"));
        }
        let check_ext = |path: &Path| {
            path.extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| BLOCKED_OPEN_EXTS.iter().any(|b| b.eq_ignore_ascii_case(e)))
        };
        let canonical = p.canonicalize().map_err(|err| {
            DriverError::refused(RefusalCode::InvalidAction, format!("open_paths \"{raw}\" unavailable: {err}"))
        })?;
        if check_ext(p) || check_ext(&canonical) {
            return Err(DriverError::refused(
                RefusalCode::BlockedApp,
                format!("open_paths refuses executable or bundle path \"{raw}\""),
            ));
        }
        let utf8 = canonical.into_os_string().into_string().map_err(|_| {
            DriverError::refused(RefusalCode::InvalidAction, format!("open_paths \"{raw}\" is not valid UTF-8"))
        })?;
        out.push(utf8);
    }
    Ok(out)
}

impl ComputerEngine {
    fn preflight_launch(&self, bundle_id: &str, open_paths: &[String]) -> Result<Vec<String>, DriverError> {
        if self.inner.shutting_down.load(Ordering::Acquire) {
            return Err(DriverError::refused(RefusalCode::LeaseRevoked, "helper is shutting down"));
        }
        if let Some(reason) = blocked_app_reason(bundle_id) {
            return Err(DriverError::refused(RefusalCode::BlockedApp, format!("{bundle_id} is blocked: {reason}")));
        }
        if !is_launchable_bundle_id(bundle_id) {
            return Err(DriverError::refused(
                RefusalCode::InvalidAction,
                format!("\"{bundle_id}\" is not a launchable bundle identifier"),
            ));
        }
        if self.inner.driver.session_security().0 {
            return Err(DriverError::refused(RefusalCode::ScreenLocked, "screen is locked"));
        }
        canonicalize_open_paths(open_paths)
    }

    /// Launch a closed, non-blocked app in the background (with optional `req.open_paths`) and wait
    /// up to 12 s for it to appear.
    pub(super) fn launch_closed_app(
        &self,
        req: &StartRequest,
        not_running: DriverError,
    ) -> Result<AppInfo, DriverError> {
        let Some(bundle_id) = req.app_id.as_deref().filter(|_| req.launch_if_closed || !req.open_paths.is_empty())
        else {
            return Err(not_running);
        };
        if !req.reset_user_stop && self.lock_leases()?.is_user_stopped(&req.session_id, bundle_id) {
            return Err(DriverError::refused(
                RefusalCode::LeaseRevoked,
                format!("user stopped automated control of {bundle_id}; wait for the next user turn"),
            ));
        }
        let canonical_paths = self.preflight_launch(bundle_id, &req.open_paths)?;
        let deadline = Instant::now() + LAUNCH_WAIT;
        if canonical_paths.is_empty() {
            self.inner.driver.launch_app_background(bundle_id, deadline, &self.inner.shutting_down)?;
        } else {
            self.inner.driver.open_documents_background(
                bundle_id,
                &canonical_paths,
                deadline,
                &self.inner.shutting_down,
            )?;
        }
        loop {
            if self.inner.shutting_down.load(Ordering::Acquire) {
                return Err(DriverError::refused(RefusalCode::LeaseRevoked, "helper is shutting down"));
            }
            if let Ok(apps) = self.inner.driver.list_apps()
                && let Some(app) = resolve_app(&apps, Some(bundle_id), None).ok()
            {
                if self.inner.shutting_down.load(Ordering::Acquire) {
                    return Err(DriverError::refused(RefusalCode::LeaseRevoked, "helper is shutting down"));
                }
                return Ok(app);
            }
            if Instant::now() >= deadline {
                return Err(DriverError::new(format!(
                    "launched {bundle_id} in the background but it did not appear within {} s",
                    LAUNCH_WAIT.as_secs()
                )));
            }
            thread::sleep(LAUNCH_POLL.min(deadline.saturating_duration_since(Instant::now())));
        }
    }

    /// Open `req.open_paths` in an already-running, leased app without activating it.
    pub(super) fn open_paths_in_running_app(&self, req: &StartRequest, app: &AppInfo) -> Result<(), DriverError> {
        if req.open_paths.is_empty() {
            return Ok(());
        }
        let bundle_id = super::validate::strip_pid_suffix(&app.app_id);
        let canonical_paths = self.preflight_launch(bundle_id, &req.open_paths)?;
        let deadline = Instant::now() + LAUNCH_WAIT;
        self.inner.driver.open_documents_background(bundle_id, &canonical_paths, deadline, &self.inner.shutting_down)
    }
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::{canonicalize_open_paths, is_launchable_bundle_id};
    use crate::receipt::RefusalCode;

    #[test]
    fn canonicalize_open_paths_validates_and_rejects_relative_missing_or_executable() {
        assert_eq!(canonicalize_open_paths(&[]), Ok(Vec::new()));
        assert_eq!(
            canonicalize_open_paths(&["relative.txt".to_string()]).err().and_then(|e| e.refusal),
            Some(RefusalCode::InvalidAction)
        );
        assert_eq!(
            canonicalize_open_paths(&["/tmp/computah-definitely-missing-doc-987654.txt".to_string()])
                .err()
                .and_then(|e| e.refusal),
            Some(RefusalCode::InvalidAction)
        );
        let manifest = env!("CARGO_MANIFEST_DIR").to_string();
        assert!(
            canonicalize_open_paths(&[manifest])
                .is_ok_and(|paths| paths.len() == 1 && Path::new(&paths[0]).is_absolute())
        );
    }

    #[test]
    fn only_bundle_ids_can_be_launched() {
        assert!(is_launchable_bundle_id("com.example.App"));
        for bad in ["", "notepad", "-flag.app", "com.bad;cmd", "com..example"] {
            assert!(!is_launchable_bundle_id(bad), "{bad:?}");
        }
    }
}
