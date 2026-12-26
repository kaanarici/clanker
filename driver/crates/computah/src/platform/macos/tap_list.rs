//! Public Quartz `CGGetEventTapList` read-back proving a just-created tap kept the keyboard event
//! bits it asked for (Quartz strips them silently without Input Monitoring) before it reports ready.

#![allow(unsafe_code, reason = "isolated macOS Quartz event-tap list FFI")]

use std::collections::HashSet;
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use crate::platform::planner::{EventTapRow, new_event_tap_grants};

use super::ffi::{
    CGEventTapInformation, CGGetEventTapList, K_CG_EVENT_KEY_DOWN, K_CG_EVENT_KEY_UP, K_CG_HID_EVENT_TAP,
};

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
