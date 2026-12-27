//! Event-driven per-PID `AXObserver` settle engine for macOS.

#![allow(unsafe_code, reason = "isolated macOS Accessibility AXObserver & CFRunLoop FFI")]

use std::collections::HashMap;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use super::cf_helpers::{cf_string, cf_string_to_rust, monotonic_ms};
use super::fence::check_fence;
use super::ffi::{
    AXObserverAddNotification, AXObserverCreate, AXObserverGetRunLoopSource, AXObserverRef,
    AXObserverRemoveNotification, AXUIElementCopyAttributeValue, AXUIElementCreateApplication, AXUIElementRef,
    AXUIElementSetMessagingTimeout, CFRunLoopAddSource, CFRunLoopGetCurrent, CFRunLoopRemoveSource, CFRunLoopRunInMode,
    CFStringRef, CfRef, K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_INVALID_UI_ELEMENT, K_AX_ERROR_SUCCESS,
    kCFRunLoopDefaultMode,
};
use super::tap_list::stop_run_loop;

const AX_NOTIFICATIONS: &[&str] = &[
    "AXWindowCreated",
    "AXFocusedWindowChanged",
    "AXFocusedUIElementChanged",
    "AXValueChanged",
    "AXSelectedChildrenChanged",
    "AXSelectedChildrenMoved",
    "AXSelectedRowsChanged",
    "AXSelectedCellsChanged",
    "AXRowCountChanged",
    "AXSelectedTextChanged",
    "AXLayoutChanged",
    "AXMoved",
    "AXResized",
    "AXTitleChanged",
    "AXUIElementDestroyed",
    "AXMenuOpened",
    "AXMenuClosed",
];

const SHARING_PILL_NAME: &str = "WindowSharingSessionButton";
const STARTUP_WAIT: Duration = Duration::from_millis(250);
const POLL_SLICE_MS: u64 = 20;
const RECENT_INPUT_WINDOW_MS: u64 = 2_000;
const INITIAL_CHANGE_WAIT_MS: u64 = 200;
const QUIET_NORMAL_MS: u64 = 150;
const QUIET_NAV_MS: u64 = 300;
const MAX_SETTLE_NORMAL_MS: u64 = 1_000;
const MAX_SETTLE_NAV_MS: u64 = 1_500;

#[derive(Default)]
struct ObserverState {
    changed_at_ms: AtomicU64,
    invalidated_at_ms: AtomicU64,
    input_began_at_ms: AtomicU64,
    input_ended_at_ms: AtomicU64,
    input_was_nav: AtomicBool,
    pending_settle: AtomicBool,
    menu_open: AtomicBool,
    attach_failed: AtomicBool,
}

impl ObserverState {
    fn record_notification(&self, name: &str, now_ms: u64) {
        self.changed_at_ms.store(now_ms, Ordering::Release);
        match name {
            "AXMenuOpened" => {
                self.menu_open.store(true, Ordering::Release);
                self.invalidated_at_ms.store(now_ms, Ordering::Release);
            }
            "AXMenuClosed" => {
                self.menu_open.store(false, Ordering::Release);
                self.invalidated_at_ms.store(now_ms, Ordering::Release);
            }
            "AXWindowCreated"
            | "AXFocusedWindowChanged"
            | "AXLayoutChanged"
            | "AXRowCountChanged"
            | "AXUIElementDestroyed" => {
                self.invalidated_at_ms.store(now_ms, Ordering::Release);
            }
            _ => {}
        }
    }

    fn snapshot(&self) -> SettleSnapshot {
        SettleSnapshot {
            pending_settle: self.pending_settle.load(Ordering::Acquire),
            input_began_at_ms: self.input_began_at_ms.load(Ordering::Acquire),
            input_ended_at_ms: self.input_ended_at_ms.load(Ordering::Acquire),
            input_was_nav: self.input_was_nav.load(Ordering::Acquire),
            changed_at_ms: self.changed_at_ms.load(Ordering::Acquire),
            invalidated_at_ms: self.invalidated_at_ms.load(Ordering::Acquire),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct SettleSnapshot {
    pending_settle: bool,
    input_began_at_ms: u64,
    input_ended_at_ms: u64,
    input_was_nav: bool,
    changed_at_ms: u64,
    invalidated_at_ms: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SettleStep {
    Done,
    Wait(Duration),
}

fn evaluate_settle(snap: SettleSnapshot, now_ms: u64) -> SettleStep {
    if !snap.pending_settle || snap.input_began_at_ms == 0 {
        return SettleStep::Done;
    }
    let ref_ms = snap.input_ended_at_ms.max(snap.input_began_at_ms);
    let since_input = now_ms.saturating_sub(ref_ms);
    let cap_ms = if snap.input_was_nav { MAX_SETTLE_NAV_MS } else { MAX_SETTLE_NORMAL_MS };
    if since_input > RECENT_INPUT_WINDOW_MS || since_input >= cap_ms {
        return SettleStep::Done;
    }
    if snap.changed_at_ms < snap.input_began_at_ms {
        if since_input >= INITIAL_CHANGE_WAIT_MS {
            return SettleStep::Done;
        }
        let rem = INITIAL_CHANGE_WAIT_MS.saturating_sub(since_input).min(cap_ms - since_input);
        return SettleStep::Wait(Duration::from_millis(rem.clamp(1, POLL_SLICE_MS)));
    }
    let quiet_ms = if snap.input_was_nav || snap.invalidated_at_ms >= snap.input_began_at_ms {
        QUIET_NAV_MS
    } else {
        QUIET_NORMAL_MS
    };
    let quiet_for = now_ms.saturating_sub(snap.changed_at_ms);
    if quiet_for >= quiet_ms {
        return SettleStep::Done;
    }
    let rem = quiet_ms.saturating_sub(quiet_for).min(cap_ms - since_input);
    SettleStep::Wait(Duration::from_millis(rem.clamp(1, POLL_SLICE_MS)))
}

fn is_sharing_pill_element(element: AXUIElementRef) -> bool {
    if element.is_null() {
        return false;
    }
    let Some(attr) = cf_string("AXIdentifier") else {
        return false;
    };
    let mut raw: *const c_void = ptr::null();
    // SAFETY: Bounded 5 ms single-attribute read on a live AXUIElementRef.
    let err = unsafe {
        let _ = AXUIElementSetMessagingTimeout(element, 0.005);
        AXUIElementCopyAttributeValue(element, attr.as_ptr(), &raw mut raw)
    };
    if err != K_AX_ERROR_SUCCESS {
        return false;
    }
    CfRef::from_owned(raw).and_then(|v| cf_string_to_rust(v.as_ptr())).as_deref() == Some(SHARING_PILL_NAME)
}

struct ObserverCallbackCtx {
    state: Arc<ObserverState>,
    stop_flag: Arc<AtomicBool>,
}

extern "C" fn ax_observer_callback(
    _observer: AXObserverRef,
    element: AXUIElementRef,
    notification: CFStringRef,
    refcon: *mut c_void,
) {
    if refcon.is_null() {
        return;
    }
    // SAFETY: `refcon` points to heap-pinned `ObserverCallbackCtx` live until observer removal.
    let ctx = unsafe { &*(refcon.cast::<ObserverCallbackCtx>()) };
    if ctx.stop_flag.load(Ordering::Acquire) {
        return;
    }
    let Some(name) = cf_string_to_rust(notification) else {
        return;
    };
    if matches!(
        name.as_str(),
        "AXWindowCreated" | "AXFocusedWindowChanged" | "AXLayoutChanged" | "AXMoved" | "AXResized" | "AXTitleChanged"
    ) && is_sharing_pill_element(element)
    {
        return;
    }
    ctx.state.record_notification(&name, monotonic_ms());
}

struct AxObserverHandle {
    state: Arc<ObserverState>,
    stop_flag: Arc<AtomicBool>,
    run_loop: Arc<Mutex<Option<CfRef>>>,
    ready: Arc<(Mutex<bool>, Condvar)>,
    thread: Option<thread::JoinHandle<()>>,
}

impl AxObserverHandle {
    fn start(pid: u32) -> Self {
        let state = Arc::new(ObserverState::default());
        let stop_flag = Arc::new(AtomicBool::new(false));
        let run_loop: Arc<Mutex<Option<CfRef>>> = Arc::new(Mutex::new(None));
        let ready = Arc::new((Mutex::new(false), Condvar::new()));
        let Ok(pid_i32) = i32::try_from(pid) else {
            state.attach_failed.store(true, Ordering::Release);
            if let Ok(mut g) = ready.0.lock() {
                *g = true;
            }
            return Self { state, stop_flag, run_loop, ready, thread: None };
        };
        let (state_bg, stop_bg, rl_bg, ready_bg) =
            (Arc::clone(&state), Arc::clone(&stop_flag), Arc::clone(&run_loop), Arc::clone(&ready));

        let spawned = thread::Builder::new().name(format!("computah-ax-obs-{pid}")).spawn(move || {
            let signal_ready = || {
                if let Ok(mut g) = ready_bg.0.lock() {
                    *g = true;
                    ready_bg.1.notify_all();
                }
            };
            let mut raw_obs: AXObserverRef = ptr::null_mut();
            // SAFETY: Creates an owned (+1) AXObserver for `pid_i32`.
            let observer = (unsafe { AXObserverCreate(pid_i32, ax_observer_callback, &raw mut raw_obs) }
                == K_AX_ERROR_SUCCESS)
                .then(|| CfRef::from_owned(raw_obs.cast_const()))
                .flatten();
            // SAFETY: Creates an owned (+1) application AXUIElementRef for `pid_i32`.
            let app_el = CfRef::from_owned(unsafe { AXUIElementCreateApplication(pid_i32) });
            let (Some(observer), Some(app_el)) = (observer, app_el) else {
                state_bg.attach_failed.store(true, Ordering::Release);
                signal_ready();
                return;
            };
            // Bound subscription IPC so a hung/beachballing app cannot stall teardown or startup.
            // SAFETY: `app_el` is a live owned AXUIElementRef.
            unsafe {
                let _ = AXUIElementSetMessagingTimeout(app_el.as_ptr(), 0.25);
            }
            let ctx = Box::new(ObserverCallbackCtx { state: Arc::clone(&state_bg), stop_flag: Arc::clone(&stop_bg) });
            let ctx_ptr: *mut ObserverCallbackCtx = (&raw const *ctx).cast_mut();
            let mut subscribed: Vec<CfRef> = Vec::with_capacity(AX_NOTIFICATIONS.len());
            let mut aborted = false;
            let mut consecutive_timeouts: u8 = 0;
            for &notif in AX_NOTIFICATIONS {
                if stop_bg.load(Ordering::Acquire) {
                    break;
                }
                if let Some(cf_notif) = cf_string(notif) {
                    let started = Instant::now();
                    // SAFETY: `observer`, `app_el`, `cf_notif`, and pinned `ctx_ptr` are live.
                    let err = unsafe {
                        AXObserverAddNotification(
                            observer.as_mut_ptr(),
                            app_el.as_ptr(),
                            cf_notif.as_ptr(),
                            ctx_ptr.cast(),
                        )
                    };
                    if err == K_AX_ERROR_SUCCESS {
                        consecutive_timeouts = 0;
                        subscribed.push(cf_notif);
                    } else if err == K_AX_ERROR_INVALID_UI_ELEMENT {
                        aborted = true;
                        break;
                    } else if super::ax::waited_out_timeout(err, started.elapsed(), 0.25) {
                        consecutive_timeouts = consecutive_timeouts.saturating_add(1);
                        if consecutive_timeouts >= 2 {
                            aborted = true;
                            break;
                        }
                    } else {
                        consecutive_timeouts = 0;
                    }
                }
            }
            // SAFETY: Borrowed run-loop source owned by `observer`.
            let source = (!aborted && !subscribed.is_empty() && !stop_bg.load(Ordering::Acquire))
                .then(|| unsafe { AXObserverGetRunLoopSource(observer.as_mut_ptr()) })
                .filter(|s| !s.is_null());
            if let Some(source) = source {
                // SAFETY: Registers and later removes `source` on this thread's own CFRunLoop.
                unsafe {
                    let rl = CFRunLoopGetCurrent();
                    if let (Some(retained), Ok(mut g)) = (CfRef::retain_borrowed(rl.cast_const()), rl_bg.lock()) {
                        *g = Some(retained);
                    }
                    CFRunLoopAddSource(rl, source, kCFRunLoopDefaultMode);
                    signal_ready();
                    while !stop_bg.load(Ordering::Acquire) {
                        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, 0);
                    }
                    CFRunLoopRemoveSource(rl, source, kCFRunLoopDefaultMode);
                    if let Ok(mut g) = rl_bg.lock() {
                        *g = None;
                    }
                }
            } else {
                state_bg.attach_failed.store(true, Ordering::Release);
                signal_ready();
            }
            // Cap teardown timeout on hung apps so `AxObserverHandle::stop` join cannot stall the control plane.
            // SAFETY: `app_el` is a live AXUIElementRef.
            unsafe {
                let _ = AXUIElementSetMessagingTimeout(app_el.as_ptr(), 0.02);
            }
            for cf_notif in &subscribed {
                // SAFETY: Removes registered notifications before dropping `observer` and `ctx`.
                let rc =
                    unsafe { AXObserverRemoveNotification(observer.as_mut_ptr(), app_el.as_ptr(), cf_notif.as_ptr()) };
                if matches!(rc, K_AX_ERROR_CANNOT_COMPLETE | K_AX_ERROR_INVALID_UI_ELEMENT) {
                    break;
                }
            }
            drop(observer);
            drop(app_el);
            drop(ctx);
        });

        let thread = match spawned {
            Ok(h) => Some(h),
            Err(_) => {
                state.attach_failed.store(true, Ordering::Release);
                if let Ok(mut g) = ready.0.lock() {
                    *g = true;
                }
                None
            }
        };
        Self { state, stop_flag, run_loop, ready, thread }
    }

    fn wait_ready(&self) {
        if let Ok(guard) = self.ready.0.lock()
            && !*guard
        {
            drop(self.ready.1.wait_timeout_while(guard, STARTUP_WAIT, |done| !*done));
        }
    }

    fn stop(&mut self) {
        self.stop_flag.store(true, Ordering::Release);
        stop_run_loop(&self.run_loop);
        if let Some(handle) = self.thread.take()
            && handle.thread().id() != thread::current().id()
        {
            drop(handle.join());
        }
    }
}

impl Drop for AxObserverHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

#[derive(Default)]
struct ObserverTable {
    handles: HashMap<u32, AxObserverHandle>,
    stop_epoch: u64,
    pid_stop_epochs: HashMap<u32, u64>,
}

#[derive(Default)]
pub(super) struct AxObserverRegistry {
    table: Mutex<ObserverTable>,
}

impl AxObserverRegistry {
    fn state_for_pid(&self, pid: u32, wait_for_attach: bool) -> (Arc<ObserverState>, Arc<AtomicBool>) {
        let (start_global_epoch, start_pid_epoch) = {
            let Ok(table) = self.table.lock() else {
                let stop_flag = Arc::new(AtomicBool::new(true));
                let state = Arc::new(ObserverState::default());
                state.attach_failed.store(true, Ordering::Release);
                return (state, stop_flag);
            };
            if let Some(existing) = table.handles.get(&pid) {
                let pair = (Arc::clone(&existing.state), Arc::clone(&existing.stop_flag));
                let ready = Arc::clone(&existing.ready);
                drop(table);
                if wait_for_attach
                    && let Ok(guard) = ready.0.lock()
                    && !*guard
                {
                    drop(ready.1.wait_timeout_while(guard, STARTUP_WAIT, |done| !*done));
                }
                return pair;
            }
            (table.stop_epoch, table.pid_stop_epochs.get(&pid).copied().unwrap_or(0))
        };
        // Start outside `table` lock so observer thread startup never blocks action dispatch.
        let handle = AxObserverHandle::start(pid);
        if wait_for_attach {
            handle.wait_ready();
        }
        let pair = (Arc::clone(&handle.state), Arc::clone(&handle.stop_flag));
        let displaced = self.table.lock().ok().and_then(|mut table| {
            let pid_epoch = table.pid_stop_epochs.get(&pid).copied().unwrap_or(0);
            if table.stop_epoch != start_global_epoch || pid_epoch != start_pid_epoch {
                // `stop_pid` or `stop_all` raced with startup: never insert an orphaned observer.
                return Some((handle, None));
            }
            if let Some(existing) = table.handles.get(&pid) {
                return Some((handle, Some((Arc::clone(&existing.state), Arc::clone(&existing.stop_flag)))));
            }
            table.handles.insert(pid, handle);
            None
        });
        if let Some((unused, existing_pair)) = displaced {
            drop(unused);
            if let Some(p) = existing_pair {
                return p;
            }
        }
        pair
    }

    pub(super) fn note_input(&self, pid: u32, was_navigation: bool) {
        let (state, _) = self.state_for_pid(pid, true);
        let now = monotonic_ms();
        state.input_was_nav.store(was_navigation, Ordering::Release);
        state.input_began_at_ms.store(now, Ordering::Release);
        state.input_ended_at_ms.store(now, Ordering::Release);
        state.pending_settle.store(true, Ordering::Release);
    }

    pub(super) fn note_input_finished(&self, pid: u32, delivered: bool) {
        let state = self.table.lock().ok().and_then(|t| t.handles.get(&pid).map(|h| Arc::clone(&h.state)));
        if let Some(state) = state {
            if delivered {
                state.input_ended_at_ms.store(monotonic_ms(), Ordering::Release);
            } else {
                state.pending_settle.store(false, Ordering::Release);
            }
        }
    }

    pub(super) fn is_menu_open(&self, pid: u32) -> bool {
        self.table
            .lock()
            .ok()
            .and_then(|t| t.handles.get(&pid).map(|h| h.state.menu_open.load(Ordering::Acquire)))
            .unwrap_or(false)
    }

    pub(super) fn settle_after_input(&self, pid: u32) {
        let existing = self.table.lock().ok().and_then(|t| {
            t.handles.get(&pid).and_then(|h| {
                (h.state.pending_settle.load(Ordering::Acquire)
                    && h.state.input_began_at_ms.load(Ordering::Acquire) != 0)
                    .then(|| (Arc::clone(&h.state), Arc::clone(&h.stop_flag), Arc::clone(&h.ready)))
            })
        });
        let Some((state, stop_flag, ready)) = existing else {
            return;
        };
        if let Ok(guard) = ready.0.lock()
            && !*guard
        {
            drop(ready.1.wait_timeout_while(guard, STARTUP_WAIT, |done| !*done));
        }
        if state.attach_failed.load(Ordering::Acquire) {
            state.pending_settle.store(false, Ordering::Release);
            return;
        }
        loop {
            if stop_flag.load(Ordering::Acquire) || check_fence().is_err() {
                break;
            }
            if state.attach_failed.load(Ordering::Acquire) {
                state.pending_settle.store(false, Ordering::Release);
                break;
            }
            let snap = state.snapshot();
            match evaluate_settle(snap, monotonic_ms()) {
                SettleStep::Done => {
                    if state.input_began_at_ms.load(Ordering::Acquire) == snap.input_began_at_ms {
                        state.pending_settle.store(false, Ordering::Release);
                    }
                    break;
                }
                SettleStep::Wait(dur) => thread::sleep(dur),
            }
        }
    }

    pub(super) fn stop_pid(&self, pid: u32) {
        let removed = self.table.lock().ok().and_then(|mut t| {
            let entry = t.pid_stop_epochs.entry(pid).or_insert(0);
            *entry = entry.wrapping_add(1);
            t.handles.remove(&pid)
        });
        drop(removed);
    }

    pub(super) fn stop_all(&self) {
        let handles: Vec<AxObserverHandle> = self
            .table
            .lock()
            .ok()
            .map(|mut t| {
                t.stop_epoch = t.stop_epoch.wrapping_add(1);
                t.handles.drain().map(|(_, h)| h).collect()
            })
            .unwrap_or_default();
        drop(handles);
    }
}

impl Drop for AxObserverRegistry {
    fn drop(&mut self) {
        self.stop_all();
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::{
        INITIAL_CHANGE_WAIT_MS, MAX_SETTLE_NAV_MS, MAX_SETTLE_NORMAL_MS, ObserverState, POLL_SLICE_MS, QUIET_NAV_MS,
        QUIET_NORMAL_MS, SettleSnapshot, SettleStep, evaluate_settle,
    };

    #[test]
    fn settle_waits_for_initial_change_quiet_windows_caps_and_long_inputs() {
        let base = SettleSnapshot {
            pending_settle: true,
            input_began_at_ms: 1_000,
            input_ended_at_ms: 1_000,
            input_was_nav: false,
            changed_at_ms: 500,
            invalidated_at_ms: 0,
        };
        assert_eq!(evaluate_settle(base, 1_000), SettleStep::Wait(Duration::from_millis(POLL_SLICE_MS)));
        assert_eq!(evaluate_settle(base, 1_000 + INITIAL_CHANGE_WAIT_MS), SettleStep::Done);

        // Quiet windows: 150 ms normal vs 300 ms nav/structural.
        let changed = SettleSnapshot { changed_at_ms: 1_050, ..base };
        assert_eq!(evaluate_settle(changed, 1_050 + QUIET_NORMAL_MS), SettleStep::Done);
        assert_eq!(
            evaluate_settle(SettleSnapshot { input_was_nav: true, ..changed }, 1_050 + QUIET_NORMAL_MS),
            SettleStep::Wait(Duration::from_millis(POLL_SLICE_MS))
        );
        assert_eq!(
            evaluate_settle(SettleSnapshot { invalidated_at_ms: 1_050, ..changed }, 1_050 + QUIET_NAV_MS),
            SettleStep::Done
        );

        // Long input (>2 s typing) still settles relative to input_ended_at_ms.
        let long_type =
            SettleSnapshot { input_began_at_ms: 1_000, input_ended_at_ms: 4_500, changed_at_ms: 4_520, ..base };
        assert_eq!(evaluate_settle(long_type, 4_550), SettleStep::Wait(Duration::from_millis(POLL_SLICE_MS)));
        assert_eq!(evaluate_settle(long_type, 4_520 + QUIET_NORMAL_MS), SettleStep::Done);

        // Caps at 1.0 s normal / 1.5 s nav; non-pending is 0 ms.
        assert_eq!(
            evaluate_settle(
                SettleSnapshot { changed_at_ms: 1_000 + MAX_SETTLE_NORMAL_MS - 5, ..base },
                1_000 + MAX_SETTLE_NORMAL_MS
            ),
            SettleStep::Done
        );
        assert_eq!(
            evaluate_settle(
                SettleSnapshot { input_was_nav: true, changed_at_ms: 1_000 + MAX_SETTLE_NAV_MS - 5, ..base },
                1_000 + MAX_SETTLE_NAV_MS
            ),
            SettleStep::Done
        );
        assert_eq!(evaluate_settle(SettleSnapshot { pending_settle: false, ..changed }, 1_060), SettleStep::Done);

        let st = ObserverState::default();
        st.record_notification("AXMenuOpened", 10);
        assert!(st.menu_open.load(std::sync::atomic::Ordering::Acquire));
        st.record_notification("AXMenuClosed", 20);
        assert!(!st.menu_open.load(std::sync::atomic::Ordering::Acquire));
    }
}
