//! The macOS driver and the one-time snapshot of its startup environment.

pub mod foreground_lease;
pub mod macos;
pub mod planner;

use std::path::PathBuf;
use std::sync::Arc;

use crate::driver::SurfaceDriver;
use crate::platform::foreground_lease::{DEFAULT_FOREGROUND_LOCK_WAIT_MS, ForegroundLeaseConfig};

/// Startup environment values read exactly once at the helper entry boundary.
#[derive(Debug, Clone, Default)]
pub struct StartupEnv {
    pub foreground_lock_path: Option<PathBuf>,
    pub foreground_lock_wait_ms: Option<u64>,
    pub ocr_timeout_ms: Option<u64>,
    pub idle_exit_secs: Option<u64>,
    pub shared_daemon_disabled: bool,
    pub agent_cursor: bool,
    pub home_dir: Option<PathBuf>,
}

impl StartupEnv {
    /// Capture process environment variables in one single startup boundary function.
    ///
    /// Does NOT read spoofable test flags.
    #[must_use]
    #[allow(clippy::disallowed_methods, reason = "single startup environment boundary")]
    pub fn capture() -> Self {
        let non_empty = |key: &str| std::env::var(key).ok().filter(|s| !s.trim().is_empty());
        let foreground_lock_path = non_empty("COMPUTAH_FOREGROUND_LOCK").map(PathBuf::from);
        let foreground_lock_wait_ms = non_empty("COMPUTAH_FOREGROUND_WAIT_MS").and_then(|s| s.parse::<u64>().ok());
        let ocr_timeout_ms = non_empty("COMPUTAH_OCR_TIMEOUT_MS").and_then(|s| s.parse::<u64>().ok());
        let idle_exit_secs = non_empty("COMPUTAH_IDLE_EXIT_SECS").and_then(|s| s.parse::<u64>().ok());
        let shared_daemon_disabled = non_empty("COMPUTAH_SHARED_DAEMON").as_deref() == Some("0");
        let agent_cursor = non_empty("COMPUTAH_AGENT_CURSOR")
            .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes"));
        let home_dir = non_empty("HOME").map(PathBuf::from);

        Self {
            foreground_lock_path,
            foreground_lock_wait_ms,
            ocr_timeout_ms,
            idle_exit_secs,
            shared_daemon_disabled,
            agent_cursor,
            home_dir,
        }
    }

    /// Resolve the shared user-scoped OS lockfile path for cross-agent foreground coordination.
    #[must_use]
    pub fn foreground_lease_config(&self) -> ForegroundLeaseConfig {
        let lock_path = if let Some(path) = &self.foreground_lock_path {
            path.clone()
        } else {
            self.default_foreground_lock_path()
        };
        ForegroundLeaseConfig {
            lock_path,
            wait_ms: self.foreground_lock_wait_ms.unwrap_or(DEFAULT_FOREGROUND_LOCK_WAIT_MS),
        }
    }

    fn default_foreground_lock_path(&self) -> PathBuf {
        if let Some(home) = &self.home_dir {
            return home.join("Library/Application Support/Computah/foreground.lock");
        }
        std::env::temp_dir().join("computah-foreground.lock")
    }
}

/// The driver for this Mac.
#[must_use]
pub fn create_native_driver(env: &StartupEnv) -> Arc<dyn SurfaceDriver> {
    Arc::new(macos::MacOsDriver::new(env))
}
