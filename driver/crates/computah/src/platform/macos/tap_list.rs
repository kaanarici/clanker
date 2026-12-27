//! Public Quartz `CGGetEventTapList` read-back proving a just-created tap kept the keyboard event
//! bits it asked for (Quartz strips them silently without Input Monitoring) before it reports ready.

#![allow(unsafe_code, reason = "isolated macOS Quartz event-tap list FFI")]

use std::collections::HashSet;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use crate::platform::planner::{EventTapRow, new_event_tap_grants};

use super::ffi::{
    CFMachPortCreateRunLoopSource, CFMachPortInvalidate, CFMachPortRef, CFRelease, CFRunLoopAddSource,
    CFRunLoopRemoveSource, CFRunLoopRunInMode, CFRunLoopSourceRef, CFRunLoopStop, CGEventTapEnable,
    CGEventTapInformation, CGGetEventTapList, CfRef, K_CG_EVENT_KEY_DOWN, K_CG_EVENT_KEY_UP,
    K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT, K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT, K_CG_HID_EVENT_TAP,
    kCFRunLoopDefaultMode,
};

/// `kCFRunLoopRunHandledSource`
const K_CF_RUN_LOOP_RUN_HANDLED_SOURCE: i32 = 4;

/// Handle an OS tap-disabled event (`Timeout` / `UserInput`), re-enabling `port` when `keep_alive`
/// is true. Returns `true` when `event_type` was a tap-disabled notice and the callback should
/// return the event unchanged.
pub(super) fn reenable_tap_if_live(event_type: u32, keep_alive: bool, port: &AtomicUsize) -> bool {
    if event_type != K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT && event_type != K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT {
        return false;
    }
    if keep_alive {
        let raw = port.load(Ordering::Acquire);
        if raw != 0 {
            // SAFETY: `raw` is this tap's live CFMachPortRef while not stopping.
            unsafe { CGEventTapEnable(raw as *mut c_void, 1) };
        }
    }
    true
}

/// Drain any callbacks already queued on the current thread's `CFRunLoop` after disabling taps so
/// WindowServer never drops a person's key that arrived before disable took effect.
pub(super) fn drain_run_loop_sources() {
    for _ in 0..64 {
        // SAFETY: Non-blocking single-source drain on the current thread's own CFRunLoop.
        if unsafe { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, 1) } != K_CF_RUN_LOOP_RUN_HANDLED_SOURCE {
            break;
        }
    }
}

/// Wake a background `CFRunLoop` thread stored in `slot` by taking and stopping its retained handle.
pub(super) fn stop_run_loop(slot: &Mutex<Option<CfRef>>) {
    if let Some(rl) = slot.lock().ok().and_then(|mut g| g.take()) {
        // SAFETY: `rl` is CFRetain-owned; `CFRunLoopStop` only wakes `CFRunLoopRunInMode`.
        unsafe { CFRunLoopStop(rl.as_mut_ptr()) };
    }
}

/// RAII wrapper over a Quartz `CGEventTap` (`CFMachPortRef`) and its `CFRunLoopSourceRef`.
///
/// Guarantees that source creation failures never leak the mach port, and that teardown always
/// disables the tap, removes its run-loop source, records stopped tap IDs, invalidates the port,
/// clears the callback's atomic port slot, and releases both CF handles in the right order.
pub(super) struct OwnedEventTap {
    port: CFMachPortRef,
    source: CFRunLoopSourceRef,
    attached_rl: *mut c_void,
    stopped_tracking: Option<(u32, Vec<u32>)>,
}

impl OwnedEventTap {
    /// Wrap a newly created non-null `CFMachPortRef` by creating its `CFRunLoopSourceRef`.
    /// On null `port` or source creation failure, invalidates and releases `port` and returns `None`.
    pub(super) fn from_port(port: CFMachPortRef) -> Option<Self> {
        if port.is_null() {
            return None;
        }
        // SAFETY: `port` is a live owned CFMachPortRef.
        let source = unsafe { CFMachPortCreateRunLoopSource(ptr::null(), port, 0) };
        if source.is_null() {
            // SAFETY: Invalidates and releases `port` cleanly when source creation fails.
            unsafe {
                CFMachPortInvalidate(port);
                CFRelease(port.cast());
            }
            return None;
        }
        Some(Self { port, source, attached_rl: ptr::null_mut(), stopped_tracking: None })
    }

    pub(super) fn port_addr(&self) -> usize {
        self.port as usize
    }

    pub(super) fn track_stopped_ids(&mut self, tap_point: u32, ids: Vec<u32>) {
        self.stopped_tracking = Some((tap_point, ids));
    }

    /// Attach to `rl` on the owning run-loop thread and enable event delivery.
    pub(super) unsafe fn attach_and_enable(&mut self, rl: *mut c_void) {
        // SAFETY: Caller guarantees `rl` is the current thread's live CFRunLoopRef and outlives `self`.
        unsafe {
            CFRunLoopAddSource(rl, self.source, kCFRunLoopDefaultMode);
            CGEventTapEnable(self.port, 1);
        }
        self.attached_rl = rl;
    }

    pub(super) fn disable(&self) {
        // SAFETY: `self.port` is live until `Drop`.
        unsafe { CGEventTapEnable(self.port, 0) };
    }

    /// Explicitly tear down the tap and clear `port_slot` right after `CFMachPortInvalidate`.
    pub(super) fn teardown(mut self, port_slot: Option<&AtomicUsize>) {
        self.teardown_inner(port_slot);
    }

    fn teardown_inner(&mut self, port_slot: Option<&AtomicUsize>) {
        if self.port.is_null() {
            return;
        }
        // SAFETY: `self.port` and `self.source` are owned CF handles created together in `from_port`.
        unsafe {
            CGEventTapEnable(self.port, 0);
            if !self.attached_rl.is_null() {
                CFRunLoopRemoveSource(self.attached_rl, self.source, kCFRunLoopDefaultMode);
                self.attached_rl = ptr::null_mut();
            }
            CFMachPortInvalidate(self.port);
            if let Some((tap_point, ids)) = self.stopped_tracking.take() {
                note_stopped_tap_ids(tap_point, &ids);
            }
            if let Some(slot) = port_slot {
                slot.store(0, Ordering::Release);
            }
            CFRelease(self.source.cast());
            CFRelease(self.port.cast());
        }
        self.source = ptr::null_mut();
        self.port = ptr::null_mut();
    }
}

impl Drop for OwnedEventTap {
    fn drop(&mut self) {
        self.teardown_inner(None);
    }
}

/// `kCGEventKeyDown | kCGEventKeyUp`: required for Escape abort and stray-keystroke redirection.
const KEYBOARD_EVENTS_MASK: u64 = (1u64 << K_CG_EVENT_KEY_DOWN) | (1u64 << K_CG_EVENT_KEY_UP);

/// Per-tap-point setup mutex serializing `(wait_for_own_tap_drain, tap_ids_before, CGEventTapCreate,
/// new_tap_keyboard_event_ids)` so concurrent background sessions never attribute each other's tap IDs.
pub(super) fn tap_setup_lock(tap_point: u32) -> &'static Mutex<()> {
    static HID_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    static SESSION_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    if tap_point == K_CG_HID_EVENT_TAP {
        HID_LOCK.get_or_init(|| Mutex::new(()))
    } else {
        SESSION_LOCK.get_or_init(|| Mutex::new(()))
    }
}

/// Tap IDs `(tap_point, event_tap_id)` recently invalidated by this process. Tracking exact stopped
/// IDs lets `wait_for_own_tap_drain` wait only for dying taps — never stalling 250 ms when another
/// active background focus session holds a healthy tap at the same tap point.
fn stopped_tap_ids() -> &'static Mutex<HashSet<(u32, u32)>> {
    static STOPPED: OnceLock<Mutex<HashSet<(u32, u32)>>> = OnceLock::new();
    STOPPED.get_or_init(|| Mutex::new(HashSet::new()))
}

pub(super) fn note_stopped_tap_ids(tap_point: u32, ids: &[u32]) {
    if ids.is_empty() {
        return;
    }
    if let Ok(mut set) = stopped_tap_ids().lock() {
        if set.len() > 64 {
            set.clear();
        }
        for &id in ids {
            set.insert((tap_point, id));
        }
    }
}

/// Wait briefly for any just-stopped tap owned by this process at `tap_point` to disappear from
/// `CGGetEventTapList` so WindowServer cannot recycle its `event_tap_id` into `before`.
pub(super) fn wait_for_own_tap_drain(tap_point: u32, budget: Duration) {
    let tracked: Vec<u32> = stopped_tap_ids()
        .lock()
        .ok()
        .map(|set| set.iter().filter_map(|&(pt, id)| (pt == tap_point).then_some(id)).collect())
        .unwrap_or_default();
    if tracked.is_empty() {
        return;
    }
    let self_pid = i32::try_from(std::process::id()).unwrap_or(-1);
    let deadline = Instant::now() + budget;
    loop {
        if let Some(rows) = event_tap_rows() {
            let live_ids: HashSet<u32> = rows
                .into_iter()
                .filter_map(|(id, point, owner, tapped, _)| {
                    (owner == self_pid && point == tap_point && tapped == 0).then_some(id)
                })
                .collect();
            if let Ok(mut set) = stopped_tap_ids().lock() {
                set.retain(|&(pt, id)| pt != tap_point || live_ids.contains(&id));
            }
            if !tracked.iter().any(|id| live_ids.contains(id)) {
                return;
            }
        }
        if Instant::now() >= deadline {
            return;
        }
        thread::sleep(Duration::from_millis(5));
    }
}

/// Every installed event tap, or `None` when Quartz refuses the query.
pub fn event_tap_rows() -> Option<Vec<EventTapRow>> {
    let mut count: u32 = 0;
    // SAFETY: A null list with capacity 0 only reports the current tap count.
    if unsafe { CGGetEventTapList(0, ptr::null_mut(), &raw mut count) } != 0 {
        return None;
    }
    let cap = count.saturating_add(8);
    let mut list = vec![CGEventTapInformation::default(); usize::try_from(cap).ok()?];
    let mut filled: u32 = 0;
    // SAFETY: `list` holds `cap` writable `CGEventTapInformation` entries.
    if unsafe { CGGetEventTapList(cap, list.as_mut_ptr(), &raw mut filled) } != 0 {
        return None;
    }
    list.truncate(usize::try_from(filled.min(cap)).ok()?);
    Some(
        list.iter()
            .map(|t| (t.event_tap_id, t.tap_point, t.tapping_process, t.process_being_tapped, t.events_of_interest))
            .collect(),
    )
}

/// IDs of every tap installed before ours, or `None` when Quartz refuses the query (fail closed).
pub(super) fn tap_ids_before() -> Option<Vec<u32>> {
    event_tap_rows().map(|rows| rows.into_iter().map(|row| row.0).collect())
}

/// Returns any tap ID(s) newly created by this process at `tap_point` regardless of keyboard bits,
/// so failed tap startups still record the invalidated tap ID for drain tracking.
pub(super) fn new_own_tap_ids_any(before: &[u32], tap_point: u32) -> Vec<u32> {
    let self_pid = i32::try_from(std::process::id()).unwrap_or(-1);
    event_tap_rows()
        .map(|rows| {
            rows.into_iter()
                .filter_map(|(id, point, owner, tapped, _)| {
                    (owner == self_pid && point == tap_point && tapped == 0 && !before.contains(&id)).then_some(id)
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Returns the newly created tap ID(s) when the tap this process just created at `tap_point`
/// still receives key down/up events, or `None` if absent/stripped.
pub(super) fn new_tap_keyboard_event_ids(before: &[u32], tap_point: u32) -> Option<Vec<u32>> {
    let self_pid = i32::try_from(std::process::id()).unwrap_or(-1);
    let rows = event_tap_rows()?;
    if !new_event_tap_grants(before, &rows, self_pid, tap_point, KEYBOARD_EVENTS_MASK) {
        return None;
    }
    Some(
        rows.into_iter()
            .filter_map(|(id, point, owner, tapped, _)| {
                (owner == self_pid && point == tap_point && tapped == 0 && !before.contains(&id)).then_some(id)
            })
            .collect(),
    )
}

/// Poll `CGGetEventTapList` briefly until the just-created tap at `tap_point` appears with
/// keyboard event bits intact, returning its `event_tap_id`(s) so teardown can track drain.
pub(super) fn wait_for_new_tap_keyboard_events(
    before: &[u32],
    tap_point: u32,
    attempts: usize,
    poll_interval: Duration,
) -> Option<Vec<u32>> {
    for attempt in 0..attempts.max(1) {
        if attempt > 0 {
            thread::sleep(poll_interval);
        }
        if let Some(ids) = new_tap_keyboard_event_ids(before, tap_point) {
            return Some(ids);
        }
    }
    None
}
