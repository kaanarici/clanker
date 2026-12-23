//! The `SurfaceDriver` trait and action context types.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use crate::lease::{LeaseRecord, SnapshotRecord};
use crate::protocol::{
    ActionKind, AppInfo, CapturedImage, DeliveryMode, DisplayInfo, ElementSummary, ObserveSurface, PermissionStatus,
    Rect, WindowInfo,
};
use crate::receipt::{ActionEffect, RefusalCode};
use crate::tree::AxTree;

/// Structured driver error carrying an optional protocol refusal code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DriverError {
    pub refusal: Option<RefusalCode>,
    pub message: String,
}

impl DriverError {
    #[must_use]
    pub fn new(message: impl Into<String>) -> Self {
        Self { refusal: None, message: message.into() }
    }

    #[must_use]
    pub fn refused(code: RefusalCode, message: impl Into<String>) -> Self {
        Self { refusal: Some(code), message: message.into() }
    }
}

/// In-flight revocation fence armed under the lease lock for exactly one `act`.
///
/// The lease manager flips it when the acting lease is stopped/replaced or (for foreground
/// delivery) when the foreground reservation it was armed under is released, so drivers can
/// refuse every native post that would land after Escape, `-3817`, or a lease stop.
#[derive(Debug, Clone, Default)]
pub struct RevocationFence {
    revoked: Arc<AtomicBool>,
    foreground_id: Option<Arc<str>>,
}

impl RevocationFence {
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Fence for an `act` dispatched under foreground reservation `foreground_id`.
    #[must_use]
    pub fn for_foreground(foreground_id: &str) -> Self {
        Self { revoked: Arc::default(), foreground_id: Some(Arc::from(foreground_id)) }
    }

    /// The foreground reservation this fence was armed under, if any.
    #[must_use]
    pub fn foreground_id(&self) -> Option<&str> {
        self.foreground_id.as_deref()
    }

    #[must_use]
    pub fn is_revoked(&self) -> bool {
        self.revoked.load(Ordering::Acquire)
    }

    pub fn revoke(&self) {
        self.revoked.store(true, Ordering::Release);
    }

    /// Refuse with `LeaseRevoked` when the fence has been flipped.
    pub fn check(&self) -> Result<(), ActionEffect> {
        if self.is_revoked() {
            return Err(ActionEffect::refused(
                RefusalCode::LeaseRevoked,
                "lease or foreground lock was revoked mid-action; remaining native input was not posted",
            ));
        }
        Ok(())
    }

    pub(crate) fn downgrade(&self) -> std::sync::Weak<AtomicBool> {
        Arc::downgrade(&self.revoked)
    }
}

/// Verified, snapshot-pinned action context handed to a `SurfaceDriver`.
pub struct ActionContext<'a> {
    pub lease: &'a LeaseRecord,
    pub snapshot: &'a SnapshotRecord,
    pub delivery_mode: DeliveryMode,
    pub kind: &'a ActionKind,
    pub resolved_element: Option<&'a ElementSummary>,
    pub resolved_point: Option<(f64, f64)>,
    pub secondary_element: Option<&'a ElementSummary>,
    pub secondary_point: Option<(f64, f64)>,
    pub fence: &'a RevocationFence,
    /// This action's `non_replayable_id`, which names it in later focus notices.
    pub action_id: &'a str,
}

pub(crate) const FOREGROUND_KEPT: &str = "another window kept the foreground and macOS would not hand it over";

/// One accessibility walk.
#[derive(Debug, Clone, Copy)]
pub struct TreeRequest<'a> {
    pub pid: u32,
    pub window_id: Option<u64>,
    /// The caller named `window_id` itself, rather than inheriting it from the lease.
    pub explicit_window: bool,
    pub surface: ObserveSurface,
    pub whole: bool,
    pub max_chars: usize,
    /// Native element handles are kept under this id until `release_snapshot`.
    pub snapshot_id: &'a str,
    /// Look for this beyond what the walk's budget reaches.
    pub query: Option<&'a str>,
}

/// What the engine needs from the desktop. `MacOsDriver` is the real one; tests bring their own.
pub trait SurfaceDriver: Send + Sync {
    fn permissions(&self) -> PermissionStatus;
    /// `(screen_locked, secure_input_active)`, asked for on every act and observe.
    fn session_security(&self) -> (bool, bool) {
        let perms = self.permissions();
        (perms.screen_locked, perms.secure_input_active)
    }
    fn list_apps(&self) -> Result<Vec<AppInfo>, DriverError>;
    fn list_displays(&self) -> Result<Vec<DisplayInfo>, DriverError> {
        Ok(Vec::new())
    }
    fn list_windows(&self, pid: Option<u32>) -> Result<Vec<WindowInfo>, DriverError>;
    /// Lightweight check that `(pid, window_id)` exists (default scans `list_windows`).
    fn has_window(&self, pid: u32, window_id: u64) -> Result<bool, DriverError> {
        Ok(self.list_windows(Some(pid))?.iter().any(|win| win.pid == pid && win.window_id == window_id))
    }
    /// Lightweight check that `(pid, window_id)` is currently the focused window for `pid`.
    fn is_window_focused(&self, pid: u32, window_id: u64) -> bool {
        self.list_windows(Some(pid))
            .is_ok_and(|windows| windows.iter().any(|win| win.pid == pid && win.window_id == window_id && win.focused))
    }
    fn window_bounds(&self, pid: u32, window_id: u64) -> Result<Option<Rect>, DriverError>;
    fn verify_app_identity(&self, app: &AppInfo) -> Result<(), RefusalCode>;
    fn human_interacted_since(&self, pid: u32, window_id: u64, since_epoch_ms: u64) -> bool;
    fn observe_tree(&self, req: &TreeRequest<'_>) -> Result<AxTree, DriverError>;
    fn capture_window(&self, pid: u32, window_id: u64) -> Result<CapturedImage, DriverError>;
    /// Optional pre-dispatch check allowing drivers to refuse unimplemented operations before
    /// persisting a `non_replayable` write-ahead marker.
    fn preflight_action(&self, _ctx: &ActionContext<'_>) -> Result<(), DriverError> {
        Ok(())
    }
    /// Dispatch the action. Implementations must check `ctx.fence` before every native post.
    fn perform_action(&self, ctx: &ActionContext<'_>) -> ActionEffect;
    /// Engage the OS foreground lock for reservation `foreground_id`.
    fn enter_foreground(&self, foreground_id: &str, reason: &str) -> Result<(), DriverError>;
    /// Bring the leased app/window to the foreground while reservation `foreground_id` remains live.
    /// Errs with the reason when the driver knows the target did not get the foreground.
    fn activate_foreground_app(&self, _foreground_id: &str, _pid: u32, _window_id: Option<u64>) -> Result<(), &'static str> {
        Ok(())
    }
    /// Release the OS foreground lock owned by reservation `foreground_id` (no-op for any other id).
    fn leave_foreground(&self, foreground_id: &str);
    /// Register an asynchronous callback invoked with the `foreground_id` whose lock saw Escape, so
    /// the engine releases exactly that reservation and emits push events without another RPC.
    fn set_escape_callback(&self, _callback: Arc<dyn Fn(String) + Send + Sync>) {}
    /// Register an asynchronous callback invoked when the OS revokes window sharing (e.g. user
    /// clicks macOS's native "Stop Sharing" button), passing `(lease_id, reason)`.
    fn set_sharing_stopped_callback(&self, _callback: Arc<dyn Fn(String, String) + Send + Sync>) {}
    /// Optional hook invoked when a lease starts or binds a window (e.g. to show OS sharing pill).
    fn on_lease_started(&self, _lease_id: &str, _generation: u64, _pid: u32, _window_id: Option<u64>) {}
    /// Optional hook invoked when a specific lease stops.
    fn on_lease_stopped(&self, _lease_id: &str) {}
    /// Optional hook invoked when all leases for `pid` have stopped (e.g. to revert AX flags).
    fn on_app_unleased(&self, _pid: u32) {}
    /// `(action_id, notice)`, oldest first, for each time an app moved the user's keyboard focus during or after a
    /// background action in `session_id`, and what computah did about it. Each is returned once.
    fn take_focus_notices(&self, _session_id: &str) -> Vec<(String, String)> {
        Vec::new()
    }
    /// Consume a latched Escape, returning the `foreground_id` of the lock that saw it.
    fn take_escape_triggered(&self) -> Option<String> {
        None
    }
    /// Copy any retained native element handles missing from `to_slot` out of `from_slot`
    /// when a same-window screenshot or partial observe preserves prior refs.
    fn inherit_snapshot_handles(&self, _from_slot: &str, _to_slot: &str) {}
    fn release_snapshot(&self, _snapshot_slot: &str) {}
}
