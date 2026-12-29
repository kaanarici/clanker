//! `ComputerEngine`: leases on apps, snapshots of their windows, the foreground reservation, and the acts in between.

mod act;
mod state;
mod validate;

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, Weak};
use std::time::{Duration, Instant};

use crate::driver::{DriverError, SurfaceDriver, TreeRequest};
use crate::lease::{ForegroundAcquisition, ForegroundCommit, LeaseManager, LeaseRecord, WINDOW_MOVED_TOLERANCE_PT};
use crate::policy::blocked_app_info_reason;
use crate::protocol::{
    AppInfo, AsyncEvent, CapturedImage, DEFAULT_FOREGROUND_DURATION_MS, DisplayInfo, EndForegroundRequest,
    EndForegroundResponse, ForegroundRequest, ForegroundResponse, MAX_FOREGROUND_DURATION_MS, ObserveRequest,
    ObserveResponse, PermissionStatus, RootKind, StartRequest, StartResponse, StopRequest, StopResponse, WindowInfo,
    WindowsRequest,
};
use crate::receipt::RefusalCode;
use crate::tree::{AxTree, summarize_elements};

use self::state::EngineInner;
use self::validate::{elapsed_ms, resolve_app, violation_to_error};

pub struct ComputerEngine {
    inner: Arc<EngineInner>,
}

impl ComputerEngine {
    #[must_use]
    pub fn new(driver: Arc<dyn SurfaceDriver>) -> Self {
        let inner = Arc::new(EngineInner {
            driver: Arc::clone(&driver),
            leases: Mutex::new(LeaseManager::new()),
            pid_lifecycle: Mutex::new(()),
            event_sink: OnceLock::new(),
            last_activity: Mutex::new(Instant::now()),
            fg_watchdog: Mutex::new(None),
            foreground_transition: Mutex::new(()),
            shutting_down: AtomicBool::new(false),
        });
        let weak: Weak<EngineInner> = Arc::downgrade(&inner);
        driver.set_escape_callback(Arc::new(move |foreground_id: String| {
            if let Some(engine) = weak.upgrade() {
                // Consume the latch so a later `act` never re-attributes it; abort any other latched id too.
                let latched = engine.driver.take_escape_triggered();
                drop(engine.handle_escape_abort(&foreground_id));
                if let Some(other) = latched.filter(|id| *id != foreground_id) {
                    drop(engine.handle_escape_abort(&other));
                }
            }
        }));
        Self { inner }
    }

    /// Install the callback for events nobody asked for: Escape or a watchdog expiry. The first one stays.
    pub fn set_event_sink(&self, sink: impl Fn(AsyncEvent) + Send + Sync + 'static) {
        drop(self.inner.event_sink.set(Box::new(sink)));
    }

    #[must_use]
    pub fn last_activity(&self) -> Instant {
        self.inner.last_activity.lock().map(|g| *g).unwrap_or_else(|_| Instant::now())
    }

    pub fn touch_activity(&self) {
        self.inner.touch_activity();
    }

    /// Enforce foreground heartbeat auto-release if no client activity arrived within `timeout`.
    pub fn check_heartbeat_timeout(&self, timeout: Duration) -> bool {
        let idle = self.last_activity().elapsed();
        if idle < timeout {
            return false;
        }
        let fg_id = self.inner.leases.lock().ok().and_then(|g| g.foreground_lock().map(|l| l.foreground_id.clone()));
        if let Some(id) = fg_id {
            return self.inner.expire_foreground(&id, "heartbeat_timeout");
        }
        false
    }

    /// Cleanly stop all leases and release any active foreground lock before shutdown.
    pub fn shutdown_all(&self) {
        // Flip the flag under the lease lock so any concurrent `start` strictly orders before or after.
        // Recover from lock poisoning so active leases and the foreground HID lock are still released.
        let lease_ids = {
            let guard = self.inner.leases.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            self.inner.shutting_down.store(true, Ordering::Release);
            guard.all_lease_ids()
        };
        for lease_id in lease_ids {
            drop(self.stop(&StopRequest { lease_id, reason: Some("shutdown".to_string()), user_initiated: false }));
        }
        self.inner.cancel_watchdog(None);
        let foreground =
            self.inner.leases.lock().unwrap_or_else(std::sync::PoisonError::into_inner).release_foreground_any();
        if let Some(fg) = foreground {
            self.inner.driver.leave_foreground(&fg.foreground_id);
        }
    }

    #[must_use]
    pub fn permissions(&self) -> PermissionStatus {
        self.inner.driver.permissions()
    }

    /// How many leases are live, and which one has the foreground (not while it is still taking it).
    #[must_use]
    pub fn leases(&self) -> (usize, Option<String>) {
        self.inner
            .leases
            .lock()
            .map(|g| (g.active_lease_count(), g.foreground_lease_id().map(ToString::to_string)))
            .unwrap_or_default()
    }

    /// List active displays with full and visible (work-area) bounds in global coordinates.
    pub fn list_displays(&self) -> Result<Vec<DisplayInfo>, DriverError> {
        self.inner.touch_activity();
        self.inner.driver.list_displays()
    }

    /// List running apps, filtering out blocked security/password/system apps for privacy.
    pub fn list_apps(&self) -> Result<Vec<AppInfo>, DriverError> {
        self.inner.touch_activity();
        let apps = self.inner.driver.list_apps()?;
        Ok(apps.into_iter().filter(|app| blocked_app_info_reason(app).is_none()).collect())
    }

    /// List windows, omitting windows belonging to blocked apps so sensitive titles never leak.
    pub fn list_windows(&self, req: &WindowsRequest) -> Result<Vec<WindowInfo>, DriverError> {
        self.inner.touch_activity();
        if let Some(lease_id) = &req.lease_id {
            let app = {
                let guard = self.lock_leases()?;
                guard
                    .get_lease(lease_id)
                    .ok_or_else(|| {
                        DriverError::refused(RefusalCode::LeaseRevoked, format!("lease {lease_id} not found"))
                    })?
                    .app
                    .clone()
            };
            self.verify_lease_app_identity(&app)?;
            if blocked_app_info_reason(&app).is_some() {
                return Ok(Vec::new());
            }
            return self.inner.driver.list_windows(Some(app.pid));
        }
        // Single-PID lookup: check only that PID's policy and fetch its focused window state directly.
        if let Some(pid) = req.pid
            && req.app_id.is_none()
        {
            if self.inner.driver.is_pid_blocked(pid)? {
                return Ok(Vec::new());
            }
            return self.inner.driver.list_windows(Some(pid));
        }
        if let Some(app_id) = &req.app_id {
            let all_apps = self.inner.driver.list_apps()?;
            let allowed: Vec<AppInfo> = all_apps.into_iter().filter(|a| blocked_app_info_reason(a).is_none()).collect();
            let Ok(app) = resolve_app(&allowed, Some(app_id), req.pid) else {
                return Ok(Vec::new());
            };
            // Route through `list_windows(Some(app.pid))` so per-PID AX focused-window state is accurate
            // without wasting a full-desktop window inventory.
            return self.inner.driver.list_windows(Some(app.pid));
        }
        // Full-desktop inventory.
        let (all_apps, windows) = self.inner.driver.list_apps_and_windows(None)?;
        let blocked_pids: HashSet<u32> =
            all_apps.iter().filter(|a| blocked_app_info_reason(a).is_some()).map(|a| a.pid).collect();
        Ok(windows.into_iter().filter(|w| !blocked_pids.contains(&w.pid)).collect())
    }

    pub fn start(&self, req: &StartRequest) -> Result<StartResponse, DriverError> {
        self.inner.touch_activity();
        let apps = self.inner.driver.list_apps()?;
        let app = resolve_app(&apps, req.app_id.as_deref(), req.pid)?;
        if let Some(reason) = blocked_app_info_reason(&app) {
            return Err(DriverError::refused(
                RefusalCode::BlockedApp,
                format!("{} ({}) is blocked: {reason}", app.name, app.app_id),
            ));
        }
        if let Err(code) = self.inner.driver.verify_app_identity(&app) {
            return Err(DriverError::refused(
                code,
                format!("application identity verification failed for {}", app.app_id),
            ));
        }
        let started = {
            let mut guard = self.lock_leases()?;
            if self.inner.shutting_down.load(Ordering::Acquire) {
                return Err(DriverError::refused(RefusalCode::LeaseRevoked, "helper is shutting down"));
            }
            guard
                .start_lease(
                    req.session_id.clone(),
                    app,
                    req.window_id,
                    req.permission_fingerprint.clone(),
                    req.delivery_mode,
                    req.reset_user_stop,
                )
                .map_err(violation_to_error)?
        };
        if let Some(fg) = started.released_foreground {
            self.inner.finish_foreground(fg, "lease_replaced".to_string());
        }
        for replaced in &started.replaced_lease_ids {
            self.inner.driver.on_lease_stopped(replaced);
        }
        for snap_id in &started.evicted_snapshots {
            self.inner.driver.release_snapshot(snap_id);
        }
        for pid in started.unleased_pids {
            self.inner.reconcile_unleased_pid(pid);
        }
        let lease = started.lease;
        self.announce(&lease);
        Ok(StartResponse {
            lease_id: lease.lease_id,
            generation: lease.generation,
            app: lease.app,
            window_id: lease.window_id,
            delivery_mode: lease.delivery_mode,
        })
    }

    pub fn stop(&self, req: &StopRequest) -> Result<StopResponse, DriverError> {
        self.inner.touch_activity();
        let outcome = {
            let mut guard = self.lock_leases()?;
            guard.stop_lease(&req.lease_id, req.user_initiated)
        };
        if outcome.stopped {
            self.inner.driver.on_lease_stopped(&req.lease_id);
        }
        if let Some(fg) = outcome.released_foreground {
            self.inner.finish_foreground(fg, req.reason.clone().unwrap_or_else(|| "lease_stopped".to_string()));
        }
        for snap_id in outcome.evicted_snapshots {
            self.inner.driver.release_snapshot(&snap_id);
        }
        if let Some(pid) = outcome.unleased_pid {
            self.inner.reconcile_unleased_pid(pid);
        }
        Ok(StopResponse {
            stopped: outcome.stopped,
            lease_id: req.lease_id.clone(),
            stop_generation: outcome.stop_generation,
        })
    }

    pub fn foreground(&self, req: &ForegroundRequest) -> Result<ForegroundResponse, DriverError> {
        self.inner.touch_activity();
        self.inner.check_expired_foreground_now();
        let max_duration_ms =
            req.max_duration_ms.unwrap_or(DEFAULT_FOREGROUND_DURATION_MS).clamp(50, MAX_FOREGROUND_DURATION_MS);
        let precheck_app = self.lock_leases()?.get_lease(&req.lease_id).map(|lease| lease.app.clone());
        if let Some(app) = precheck_app {
            self.verify_lease_app_identity(&app)?;
            if let Some(wid) = req.window_id
                && !self.inner.driver.has_window(app.pid, wid)?
            {
                return Err(DriverError::refused(RefusalCode::WindowMoved, "the requested window is unavailable"));
            }
        }
        let _transition = self
            .inner
            .foreground_transition
            .try_lock()
            .map_err(|_| DriverError::refused(RefusalCode::ForegroundBusy, "foreground transition in progress"))?;
        self.inner.check_expired_foreground_now();
        let (acquisition, target_pid, target_window_id) = {
            let mut guard = self.lock_leases()?;
            let acq = guard
                .acquire_foreground(&req.lease_id, req.reason.clone(), max_duration_ms)
                .map_err(violation_to_error)?;
            let lease = guard.get_lease(&req.lease_id);
            let pid = lease.map(|l| l.app.pid);
            let wid = req.window_id.or_else(|| lease.and_then(|lease| lease.window_id));
            (acq, pid, wid)
        };
        let renewing = matches!(acquisition, ForegroundAcquisition::AlreadyHeld(_));
        let lock = match acquisition {
            ForegroundAcquisition::HandedOff { previous, current } => {
                self.inner.finish_foreground(previous, "handed_off".to_string());
                current
            }
            ForegroundAcquisition::Acquired(lock) | ForegroundAcquisition::AlreadyHeld(lock) => lock,
        };
        if !renewing && let Err(err) = self.inner.driver.enter_foreground(&lock.foreground_id, &req.reason) {
            if let Ok(mut guard) = self.inner.leases.lock() {
                drop(guard.release_foreground_matching(&lock.foreground_id));
            }
            return Err(err);
        }
        let id = &lock.foreground_id;
        {
            let guard = self.lock_leases()?;
            if !guard.foreground_is_live(id) {
                drop(guard);
                if !renewing {
                    self.inner.driver.leave_foreground(id);
                }
                return Err(DriverError::refused(RefusalCode::LeaseRevoked, "reservation revoked during engage"));
            }
            if Instant::now() >= lock.expires_at {
                drop(guard);
                self.inner.check_expired_foreground_now();
                return Err(DriverError::refused(RefusalCode::ForegroundBusy, "reservation expired during engage"));
            }
            if let Err(error) = self.inner.arm_watchdog(id.clone(), lock.expires_at) {
                drop(guard);
                self.inner.expire_foreground(id, "watchdog_unavailable");
                return Err(DriverError::new(format!("cannot start foreground watchdog: {error}")));
            }
        }
        let activated = target_pid.ok_or("the leased app disappeared").and_then(|pid| {
            self.inner.driver.activate_foreground_app(&lock.foreground_id, pid, target_window_id)?;
            if let Some(wid) = req.window_id
                && !self.inner.driver.is_window_focused(pid, wid)
            {
                return Err("the requested window did not take focus");
            }
            Ok(())
        });
        if let Err(why) = activated {
            enum FailedActivation {
                Expired(crate::lease::ForegroundLock),
                NotActivated(crate::lease::ForegroundLock),
                AlreadyExpired,
                Revoked,
            }
            let outcome = {
                let mut guard = self.lock_leases()?;
                if guard.foreground_is_live(id) {
                    let expired = Instant::now() >= lock.expires_at;
                    match guard.release_foreground_matching(id) {
                        Some(fg) if expired => FailedActivation::Expired(fg),
                        Some(fg) => FailedActivation::NotActivated(fg),
                        None => FailedActivation::Revoked,
                    }
                } else if guard.get_lease(&lock.lease_id).is_some() && Instant::now() >= lock.expires_at {
                    FailedActivation::AlreadyExpired
                } else {
                    FailedActivation::Revoked
                }
            };
            return match outcome {
                FailedActivation::Expired(fg) => {
                    self.inner.finish_foreground(fg, "foreground_timeout".into());
                    Err(DriverError::refused(RefusalCode::ForegroundBusy, "reservation expired during activation"))
                }
                FailedActivation::AlreadyExpired => {
                    Err(DriverError::refused(RefusalCode::ForegroundBusy, "reservation expired during activation"))
                }
                FailedActivation::NotActivated(fg) => {
                    self.inner.finish_foreground(fg, "not_activated".into());
                    Err(DriverError::refused(
                        RefusalCode::ForegroundBusy,
                        format!("{why}; foreground control is not active"),
                    ))
                }
                FailedActivation::Revoked => {
                    Err(DriverError::refused(RefusalCode::LeaseRevoked, "reservation revoked during activation"))
                }
            };
        }
        let commit = self.lock_leases()?.activate_foreground(id);
        match commit {
            ForegroundCommit::Activated => {
                Ok(ForegroundResponse { foreground_id: lock.foreground_id, lease_id: lock.lease_id, active: true })
            }
            ForegroundCommit::Expired => {
                self.inner.finish_foreground(lock, "foreground_timeout".into());
                Err(DriverError::refused(RefusalCode::ForegroundBusy, "reservation expired during activation"))
            }
            ForegroundCommit::Revoked => {
                Err(DriverError::refused(RefusalCode::LeaseRevoked, "reservation revoked during activation"))
            }
        }
    }

    pub fn end_foreground(&self, req: &EndForegroundRequest) -> Result<EndForegroundResponse, DriverError> {
        self.inner.touch_activity();
        let released = {
            let mut guard = self.lock_leases()?;
            match req.foreground_id.as_deref() {
                // A stale end for an older reservation must never release the lease's newer one.
                Some(id) => {
                    let owned = guard
                        .foreground_lock()
                        .is_some_and(|lock| req.lease_id.is_empty() || lock.lease_id == req.lease_id);
                    if owned { guard.release_foreground_matching(id) } else { None }
                }
                None => guard.release_foreground(&req.lease_id),
            }
        };
        if let Some(lock) = released {
            let lease_id = lock.lease_id.clone();
            self.inner.finish_foreground(lock, req.reason.clone().unwrap_or_else(|| "released".to_string()));
            return Ok(EndForegroundResponse { ended: true, lease_id });
        }
        Ok(EndForegroundResponse { ended: false, lease_id: req.lease_id.clone() })
    }

    pub fn observe(&self, req: &ObserveRequest) -> Result<ObserveResponse, DriverError> {
        self.inner.touch_activity();
        let started = Instant::now();
        let (lease, snapshot_id, speculative_wid, fence) = {
            let mut guard = self.lock_leases()?;
            let lease = guard
                .validate_lease(&req.lease_id, req.generation, req.permission_fingerprint.as_deref())
                .map_err(violation_to_error)?
                .clone();
            let snap_id = guard.allocate_snapshot_id(&lease.lease_id, lease.generation);
            let spec_wid = req
                .window_id
                .or(lease.window_id)
                .or_else(|| guard.latest_snapshot(&lease.lease_id).map(|s| s.window_id));
            guard.renew_foreground_on_activity(&lease.lease_id);
            let fence = guard.arm_observe_fence(&lease.lease_id);
            (lease, snap_id, spec_wid, fence)
        };
        if self.inner.driver.session_security().0 {
            return Err(DriverError::refused(
                RefusalCode::ScreenLocked,
                "screen is locked; cannot observe desktop window",
            ));
        }
        self.verify_lease_app_identity(&lease.app)?;

        // RAII guard ensures native snapshot handles are released on ANY error OR panic unwind
        // (and strictly after any inner `leases` lock guard drops).
        struct UncommittedSnapshotGuard<'a> {
            driver: &'a dyn SurfaceDriver,
            snapshot_id: String,
            committed: bool,
        }
        impl Drop for UncommittedSnapshotGuard<'_> {
            fn drop(&mut self) {
                if !self.committed {
                    self.driver.release_snapshot(&self.snapshot_id);
                }
            }
        }
        let mut uncommitted_guard = UncommittedSnapshotGuard {
            driver: self.inner.driver.as_ref(),
            snapshot_id: snapshot_id.clone(),
            committed: false,
        };
        let (tree, screenshot) = self.observe_pinned(&lease, req, &snapshot_id, speculative_wid, &fence)?;
        let (scale_x, scale_y, image_dims) = match &screenshot {
            Some(img) => (img.scale_x, img.scale_y, Some((img.width, img.height))),
            None => self
                .inner
                .leases
                .lock()
                .ok()
                .and_then(|g| {
                    let prev = g.latest_calibrated_snapshot(&lease.lease_id, tree.window_id)?;
                    let (w, h) = (prev.image_width?, prev.image_height?);
                    if prev.scale_x.is_finite()
                        && prev.scale_x > 0.0
                        && prev.scale_y.is_finite()
                        && prev.scale_y > 0.0
                        && !prev.window_bounds.moved_beyond(&tree.bounds, WINDOW_MOVED_TOLERANCE_PT)
                    {
                        Some((prev.scale_x, prev.scale_y, Some((w, h))))
                    } else {
                        None
                    }
                })
                .unwrap_or((1.0, 1.0, None)),
        };
        let mut elements = summarize_elements(&tree);
        // On a same-window screenshot observe that returned no child AX elements (e.g. a root-only
        // or empty walk) while the window did not move, preserve the prior snapshot's retained AX
        // element refs/handles so `read() -> screenshot() -> click(ref)` still works. When this
        // walk returned real child elements, never merge prior elements or closed-page refs would
        // snowball indefinitely across navigations.
        let inherited_from_snap = if req.include_screenshot && tree.lacks_child_elements() {
            self.inner.leases.lock().ok().and_then(|g| {
                let prev = g.latest_snapshot_for_window(&lease.lease_id, tree.window_id)?;
                if prev.root_kind != RootKind::Window
                    || tree.root_kind != RootKind::Window
                    || prev.window_bounds.moved_beyond(&tree.bounds, WINDOW_MOVED_TOLERANCE_PT)
                {
                    return None;
                }
                let present: HashSet<u32> = elements.iter().map(|e| e.element_id).collect();
                let mut added = false;
                for (id, summary) in &prev.elements {
                    if !present.contains(id) {
                        elements.push(summary.clone());
                        added = true;
                    }
                }
                added.then(|| prev.snapshot_id.clone())
            })
        } else {
            None
        };
        if let Some(prev_snap_id) = inherited_from_snap {
            self.inner.driver.inherit_snapshot_handles(&prev_snap_id, &snapshot_id);
        }
        let (snapshot, evicted_snapshots) = {
            let mut guard = self.lock_leases()?;
            guard
                .record_snapshot(
                    &lease.lease_id,
                    snapshot_id.clone(),
                    tree.root_kind,
                    tree.window_id,
                    tree.bounds,
                    scale_x,
                    scale_y,
                    image_dims,
                    &elements,
                )
                .map_err(violation_to_error)?
        };
        uncommitted_guard.committed = true;
        for old_snap_id in evicted_snapshots {
            self.inner.driver.release_snapshot(&old_snap_id);
        }

        Ok(ObserveResponse {
            snapshot_id: snapshot.snapshot_id.clone(),
            lease_id: lease.lease_id,
            generation: lease.generation,
            window_id: tree.window_id,
            title: tree.title,
            bounds: tree.bounds,
            scale_x,
            scale_y,
            image_width: image_dims.map(|(w, _)| w),
            image_height: image_dims.map(|(_, h)| h),
            root_kind: tree.root_kind,
            elements,
            screenshot,
            elapsed_ms: elapsed_ms(started),
        })
    }

    /// Walk + capture with the AX window bounds pinned against the captured frame bounds, so a
    /// snapshot never mixes AX geometry from one window position with screenshot scales from another.
    fn observe_pinned(
        &self,
        lease: &LeaseRecord,
        req: &ObserveRequest,
        snapshot_id: &str,
        speculative_wid: Option<u64>,
        fence: &crate::driver::RevocationFence,
    ) -> Result<(AxTree, Option<CapturedImage>), DriverError> {
        let driver = &self.inner.driver;
        let pid = lease.app.pid;
        let walk = || {
            driver.observe_tree(&TreeRequest {
                pid,
                window_id: req.window_id.or(lease.window_id),
                whole: req.whole,
                snapshot_id,
                fence,
            })
        };
        if !req.include_screenshot {
            return Ok((walk()?, None));
        }
        let mut moved = String::new();
        for attempt in 0..2 {
            // The window is usually the one from last time: capture it while the walk runs.
            let (tree, img) = if let Some(guess) = speculative_wid.filter(|_| attempt == 0) {
                let (tree, img) = std::thread::scope(|s| {
                    let capture = s.spawn(|| driver.capture_window(pid, guess));
                    (walk(), capture.join())
                });
                let (tree, img) = (tree?, img.unwrap_or_else(|panic| std::panic::resume_unwind(panic)));
                let img = if tree.window_id == guess { img? } else { driver.capture_window(pid, tree.window_id)? };
                (tree, img)
            } else {
                let tree = walk()?;
                let img = driver.capture_window(pid, tree.window_id)?;
                (tree, img)
            };
            if !tree.bounds.moved_beyond(&img.captured_bounds, WINDOW_MOVED_TOLERANCE_PT) {
                return Ok((tree, Some(img)));
            }
            moved = format!(
                "window {} moved between AX walk ({:?}) and capture ({:?})",
                tree.window_id, tree.bounds, img.captured_bounds
            );
        }
        Err(DriverError::refused(RefusalCode::WindowMoved, moved))
    }

    /// Tell the driver about a new lease, and take it back if the lease was stopped meanwhile. Serialized with
    /// `reconcile_unleased_pid`, so a late goodbye to an older lease cannot clear this one's PID.
    fn announce(&self, lease: &LeaseRecord) {
        let _lifecycle = self.inner.pid_lifecycle.lock().unwrap_or_else(|err| err.into_inner());
        self.inner.driver.on_lease_started(&lease.lease_id, lease.app.pid);
        if !self.inner.leases.lock().is_ok_and(|g| g.get_lease(&lease.lease_id).is_some()) {
            self.inner.driver.on_lease_stopped(&lease.lease_id);
        }
    }

    /// True if the internal lease lock was poisoned by an unexpected panic.
    #[must_use]
    pub fn is_poisoned(&self) -> bool {
        self.inner.leases.is_poisoned()
    }

    fn verify_lease_app_identity(&self, app: &AppInfo) -> Result<(), DriverError> {
        self.inner.driver.verify_app_identity(app).map_err(|code| {
            DriverError::refused(
                code,
                format!("application {} (pid {}) exited or changed identity since lease started", app.app_id, app.pid),
            )
        })
    }

    fn lock_leases(&self) -> Result<MutexGuard<'_, LeaseManager>, DriverError> {
        self.inner.leases.lock().map_err(|_| DriverError::new("internal lease manager lock poisoned"))
    }
}
