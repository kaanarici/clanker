//! macOS explicit opt-in HID foreground lock (strict `source_pid == self_pid` filter, Escape abort
//! from any non-self source keyed by `foreground_id` that trips the reservation's in-flight fences
//! on the tap thread, a bounded Escape-only key-up drain, retained `CFRunLoopRef` for zero UAF,
//! fail-closed tap/run-loop-source startup with a verified keyboard event mask) and target-scoped
//! human-activity yield.

#![allow(unsafe_code, reason = "isolated macOS Quartz HID event tap & cursor FFI")]

use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU16, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak, mpsc};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::driver::{DriverError, RevocationFence};
use crate::lease::now_epoch_ms;
use crate::platform::foreground_lease::CrossAgentForegroundLease;
use crate::platform::planner::should_yield_to_human;
use crate::protocol::Rect;
use crate::receipt::RefusalCode;

use super::capture::{find_window_by_id, topmost_window_at_point};
use super::cf_helpers::{frontmost_application_pid, monotonic_ms};
use super::ffi::{
    CFMachPortCreateRunLoopSource, CFMachPortInvalidate, CFRelease, CFRunLoopAddSource, CFRunLoopGetCurrent,
    CFRunLoopRemoveSource, CFRunLoopRunInMode, CFRunLoopStop, CGAssociateMouseAndMouseCursorPosition, CGEventCreate,
    CGEventGetIntegerValueField, CGEventGetLocation, CGEventGetType, CGEventPost, CGEventRef,
    CGEventSetIntegerValueField, CGEventSourceButtonState, CGEventSourceSecondsSinceLastEventType, CGEventTapCreate,
    CGEventTapEnable, CGPoint, CGWarpMouseCursorPosition, COMPUTAH_SYNTHETIC_EVENT_MAGIC, CfRef,
    K_CG_ANNOTATED_SESSION_EVENT_TAP, K_CG_ANY_INPUT_EVENT_TYPE, K_CG_EVENT_KEY_DOWN, K_CG_EVENT_KEY_UP,
    K_CG_EVENT_LEFT_MOUSE_DOWN, K_CG_EVENT_LEFT_MOUSE_UP, K_CG_EVENT_OTHER_MOUSE_DOWN, K_CG_EVENT_OTHER_MOUSE_UP,
    K_CG_EVENT_RIGHT_MOUSE_DOWN, K_CG_EVENT_RIGHT_MOUSE_UP, K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION,
    K_CG_EVENT_SOURCE_STATE_HID_SYSTEM, K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, K_CG_EVENT_SOURCE_USER_DATA,
    K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT, K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT, K_CG_EVENT_TAP_OPTION_DEFAULT,
    K_CG_EVENT_TAP_OPTION_LISTEN_ONLY, K_CG_EVENT_TARGET_UNIX_PROCESS_ID, K_CG_HEAD_INSERT_EVENT_TAP,
    K_CG_HID_EVENT_TAP, K_CG_KEYBOARD_EVENT_KEYCODE, K_CG_MOUSE_BUTTON_LEFT, K_CG_TAIL_APPEND_EVENT_TAP,
    computah_hid_event_tag, kCFRunLoopDefaultMode,
};
#[cfg(any(test, feature = "test-hooks"))]
use super::ffi::{CGEventCreateKeyboardEvent, CGEventSourceCreate};
use super::tap_list::{
    new_own_tap_ids_any, note_stopped_tap_ids, tap_ids_before, tap_setup_lock, wait_for_new_tap_keyboard_events,
    wait_for_own_tap_drain,
};

const ESCAPE_KEYCODE: i64 = 0x35;
const KEYBOARD_QUIET_SECS: f64 = 0.5;
/// Exact 24-type HID event mask covering mouse, keyboard, scroll, tablet, gesture, magnify, swipe, rotate, pressure.
const FOREGROUND_HID_EVENTS_MASK: u64 = 0x0000_0005_efdc_1cfe;
/// After Escape KEY_DOWN the tap stays up only to swallow the paired KEY_UP, for at most this long.
const ESCAPE_DRAIN_WINDOW: Duration = Duration::from_millis(250);

pub(super) type EscapeCallback = Arc<dyn Fn(String) + Send + Sync>;
/// Latched `foreground_id` whose lock saw Escape.
pub(super) type EscapeLatch = Arc<Mutex<Option<String>>>;

/// In-flight fences of `act`s dispatched under one reservation; Escape trips them on the tap thread.
#[derive(Default)]
struct EscapeFences {
    latched: bool,
    armed: Vec<Weak<AtomicBool>>,
}

impl EscapeFences {
    fn trip_all(&mut self) {
        self.latched = true;
        for flag in self.armed.drain(..).filter_map(|weak| weak.upgrade()) {
            flag.store(true, Ordering::Release);
        }
    }
}

/// Process-wide timestamp (epoch ms) of the most recent synthetic CGEvent posted by this helper
/// (including focus events, button-release drops, and keyboard posts) so `hid_interacted_since`
/// never mistakes our own synthetic events for human activity (`UserActive`).
static LAST_SELF_INPUT_EPOCH_MS: AtomicU64 = AtomicU64::new(0);

/// Record that this helper just posted a synthetic CGEvent.
pub(super) fn record_self_input() {
    LAST_SELF_INPUT_EPOCH_MS.store(now_epoch_ms(), Ordering::Release);
}

/// When this helper last typed a key as hardware input, which the hardware idle timers count like a person's.
static LAST_SELF_HID_KEY_EPOCH_MS: AtomicU64 = AtomicU64::new(0);

pub(super) fn record_self_hid_key() {
    LAST_SELF_HID_KEY_EPOCH_MS.store(now_epoch_ms(), Ordering::Release);
}

/// Per-reservation HID delivery tracker: isolates each foreground reservation's event tag and
/// in-flight counter so late deliveries from an earlier reservation can never underflow a new one.
struct ActiveHidDelivery {
    event_tag: i64,
    in_flight: Arc<AtomicI64>,
}

static HID_GENERATION: AtomicU16 = AtomicU16::new(1);

fn active_hid_delivery() -> &'static Mutex<Option<ActiveHidDelivery>> {
    static ACTIVE: OnceLock<Mutex<Option<ActiveHidDelivery>>> = OnceLock::new();
    ACTIVE.get_or_init(|| Mutex::new(None))
}

fn dec_in_flight(counter: &AtomicI64) {
    let _ = counter.fetch_update(Ordering::AcqRel, Ordering::Acquire, |v| (v > 0).then_some(v - 1)).ok();
}

/// Another program's event tap can hold our input this long between two events, or swallow one for good.
const DELIVERY_PATIENCE: Duration = Duration::from_millis(300);
const DELIVERY_LIMIT: Duration = Duration::from_secs(5);
const DELIVERED_EVENTS_MASK: u64 = 1 << K_CG_EVENT_KEY_DOWN
    | 1 << K_CG_EVENT_KEY_UP
    | 1 << K_CG_EVENT_LEFT_MOUSE_DOWN
    | 1 << K_CG_EVENT_LEFT_MOUSE_UP
    | 1 << K_CG_EVENT_RIGHT_MOUSE_DOWN
    | 1 << K_CG_EVENT_RIGHT_MOUSE_UP
    | 1 << K_CG_EVENT_OTHER_MOUSE_DOWN
    | 1 << K_CG_EVENT_OTHER_MOUSE_UP;

/// Posts `event` as hardware input. It reaches whichever app is in front when it is delivered, not when it is posted.
pub(super) fn post_hid(event: &CfRef) {
    let (event_tag, in_flight) = active_hid_delivery()
        .lock()
        .ok()
        .and_then(|g| g.as_ref().map(|d| (d.event_tag, Arc::clone(&d.in_flight))))
        .unwrap_or_else(|| (computah_hid_event_tag(0), Arc::new(AtomicI64::new(0))));
    // SAFETY: `event` is an owned live CGEventRef.
    unsafe {
        CGEventSetIntegerValueField(event.as_mut_ptr(), K_CG_EVENT_SOURCE_USER_DATA, event_tag);
        let ev_type = CGEventGetType(event.as_mut_ptr());
        if ev_type < 64 && (DELIVERED_EVENTS_MASK & (1u64 << ev_type)) != 0 {
            in_flight.fetch_add(1, Ordering::AcqRel);
        }
        CGEventPost(K_CG_HID_EVENT_TAP, event.as_mut_ptr());
    }
}

/// Listens behind every other program's tap, where an event goes on to its app.
extern "C" fn delivered_tap_cb(
    _: *mut c_void,
    event_type: u32,
    event: CGEventRef,
    user_info: *mut c_void,
) -> CGEventRef {
    if user_info.is_null() {
        return event;
    }
    // SAFETY: `user_info` points to heap-pinned `TapContext` alive until tap invalidation.
    let ctx = unsafe { &*(user_info.cast::<TapContext>()) };
    if event_type == K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT || event_type == K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT {
        if !ctx.stop_flag.load(Ordering::Acquire) {
            let port = ctx.delivered_tap_port.load(Ordering::Acquire);
            if port != 0 {
                // SAFETY: `port` is this tap's live CFMachPortRef while not stopping.
                unsafe { CGEventTapEnable(port as *mut c_void, 1) };
            }
        }
        return event;
    }
    if !event.is_null()
        // SAFETY: Quartz passes a live event, or null when it disables the tap.
        && unsafe {
            CGEventGetIntegerValueField(event, K_CG_EVENT_SOURCE_UNIX_PROCESS_ID) == i64::from(std::process::id())
                && CGEventGetIntegerValueField(event, K_CG_EVENT_SOURCE_USER_DATA) == ctx.event_tag
        }
    {
        dec_in_flight(&ctx.in_flight);
        // The idle timers count a key from here, so this is when we last typed.
        if event_type == K_CG_EVENT_KEY_DOWN || event_type == K_CG_EVENT_KEY_UP {
            record_self_hid_key();
        }
    }
    event
}

/// Waits until nothing of ours is on its way, for as long as it keeps moving. False if some never arrived.
fn wait_for_delivery(
    patience: Duration,
    limit: Duration,
    stopped: impl Fn() -> bool,
    in_flight: impl Fn() -> i64,
) -> bool {
    let limit = Instant::now() + limit;
    let (mut left, mut moved) = (in_flight(), Instant::now());
    while left > 0 {
        if stopped() {
            return false;
        }
        if moved.elapsed() >= patience || Instant::now() >= limit {
            return in_flight() <= 0;
        }
        thread::sleep(Duration::from_millis(1));
        let now = in_flight();
        if now != left {
            (left, moved) = (now, Instant::now());
        }
    }
    true
}

/// The newest key anywhere is one we typed. Taking the foreground to type it already required a quiet keyboard, and
/// the tap held everyone else's keys back until then, so nobody is typing.
fn last_key_is_ours(newest_key_idle_secs: f64, since_own_key_secs: Option<f64>) -> bool {
    since_own_key_secs.is_some_and(|since_own| newest_key_idle_secs + 0.02 >= since_own)
}

/// Active HID foreground lock passing ONLY self-tagged events. Escape from any non-self source
/// revokes immediately, then the tap drains just the paired Escape KEY_UP before tearing down.
pub(super) struct ForegroundGuard {
    saved_cursor: Arc<Mutex<Option<CGPoint>>>,
    stop_flag: Arc<AtomicBool>,
    run_loop: Arc<Mutex<Option<CfRef>>>,
    fences: Arc<Mutex<EscapeFences>>,
    last_non_self_hid_ms: Arc<AtomicU64>,
    event_tag: i64,
    in_flight: Arc<AtomicI64>,
    thread: Option<JoinHandle<()>>,
    cross_agent: Option<CrossAgentForegroundLease>,
}

struct TapContext {
    self_pid: i64,
    event_tag: i64,
    in_flight: Arc<AtomicI64>,
    foreground_id: String,
    escaped: EscapeLatch,
    fences: Arc<Mutex<EscapeFences>>,
    stop_flag: Arc<AtomicBool>,
    tap_port: AtomicUsize,
    delivered_tap_port: AtomicUsize,
    /// Milliseconds (since `drain_epoch`) at which Escape KEY_DOWN arrived; `0` = not draining.
    escape_down_at_ms: AtomicU64,
    escape_up_seen: AtomicBool,
    /// Epoch ms of the most recent non-self HID event observed by this foreground tap (`0` = none).
    last_non_self_hid_ms: Arc<AtomicU64>,
    on_escape: Option<EscapeCallback>,
}

impl TapContext {
    fn draining(&self) -> bool {
        let down_at = self.escape_down_at_ms.load(Ordering::Acquire);
        down_at != 0
            && !self.escape_up_seen.load(Ordering::Acquire)
            && monotonic_ms().saturating_sub(down_at) < ESCAPE_DRAIN_WINDOW.as_millis() as u64
    }
}

extern "C" fn foreground_hid_tap_cb(
    _proxy: *mut c_void,
    event_type: u32,
    event: CGEventRef,
    user_info: *mut c_void,
) -> CGEventRef {
    if user_info.is_null() {
        return event;
    }
    // SAFETY: `user_info` points to heap-pinned `TapContext` alive until tap invalidation.
    let ctx = unsafe { &*(user_info.cast::<TapContext>()) };

    if event_type == K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT || event_type == K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT {
        if !ctx.stop_flag.load(Ordering::Acquire) || ctx.draining() {
            let port = ctx.tap_port.load(Ordering::Acquire);
            if port != 0 {
                // SAFETY: `port` is this tap's live CFMachPortRef while not stopping.
                unsafe { CGEventTapEnable(port as *mut c_void, 1) };
            }
        }
        return event;
    }

    if event.is_null() {
        return event;
    }
    // SAFETY: `event` is a non-null Quartz CGEventRef.
    let (source_pid, user_data, target_pid) = unsafe {
        (
            CGEventGetIntegerValueField(event, K_CG_EVENT_SOURCE_UNIX_PROCESS_ID),
            CGEventGetIntegerValueField(event, K_CG_EVENT_SOURCE_USER_DATA),
            CGEventGetIntegerValueField(event, K_CG_EVENT_TARGET_UNIX_PROCESS_ID),
        )
    };
    // Allow our own process's stamped events, and pass through targeted background events from
    // sibling `computah` agents without mistaking them for human input or Escape.
    if source_pid == ctx.self_pid || (user_data == COMPUTAH_SYNTHETIC_EVENT_MAGIC && target_pid != 0) {
        return event;
    }
    ctx.last_non_self_hid_ms.store(now_epoch_ms(), Ordering::Release);
    let is_escape = (event_type == K_CG_EVENT_KEY_DOWN || event_type == K_CG_EVENT_KEY_UP)
        // SAFETY: `event` is a keyboard CGEventRef.
        && unsafe { CGEventGetIntegerValueField(event, K_CG_KEYBOARD_EVENT_KEYCODE) } == ESCAPE_KEYCODE;

    // Escape already revoked control: only the paired Escape KEY_UP is still swallowed.
    if ctx.escape_down_at_ms.load(Ordering::Acquire) != 0 {
        if is_escape && event_type == K_CG_EVENT_KEY_UP && ctx.draining() {
            ctx.escape_up_seen.store(true, Ordering::Release);
            return ptr::null_mut();
        }
        return event;
    }

    // Escape from ANY non-self source (hardware, Screen Sharing, accessibility tools) aborts:
    // trip this reservation's in-flight fences right here, then queue the lease cleanup.
    if is_escape && event_type == K_CG_EVENT_KEY_DOWN {
        if let Ok(mut fences) = ctx.fences.lock() {
            fences.trip_all();
        }
        ctx.escape_down_at_ms.store(monotonic_ms(), Ordering::Release);
        if let Ok(mut latch) = ctx.escaped.lock() {
            *latch = Some(ctx.foreground_id.clone());
        }
        ctx.stop_flag.store(true, Ordering::Release);
        if let Some(cb) = ctx.on_escape.clone() {
            let fg_id = ctx.foreground_id.clone();
            // Release the reservation off the tap thread so the tap never stalls.
            drop(thread::Builder::new().name("computah-escape".to_string()).spawn(move || cb(fg_id)));
        }
        return ptr::null_mut();
    }
    ptr::null_mut()
}

/// Result of driving a synthetic `CGEvent` directly through `foreground_hid_tap_cb` in tests.
#[cfg(any(test, feature = "test-hooks"))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HidTapTestOutcome {
    pub passed_through: bool,
    pub escape_triggered: bool,
    pub draining: bool,
    pub stop_triggered: bool,
    /// The in-flight fence armed under this reservation was tripped synchronously by the tap.
    pub fence_tripped: bool,
}

/// Drive real CoreGraphics keyboard events directly through `foreground_hid_tap_cb` to verify
/// Escape revocation (latched by `foreground_id`, fence tripped on the tap thread), the
/// Escape-only key-up drain, and strict `source_pid == self_pid` filtering.
#[cfg(any(test, feature = "test-hooks"))]
#[must_use]
pub fn test_hid_tap_sequence(self_pid: i64, events: &[(u32, u16, i64)]) -> Option<Vec<HidTapTestOutcome>> {
    let fence = RevocationFence::for_foreground("fg-test");
    let mut fences = EscapeFences::default();
    fences.armed.push(fence.downgrade());
    let ctx = Box::new(TapContext {
        self_pid,
        event_tag: computah_hid_event_tag(0),
        in_flight: Arc::new(AtomicI64::new(0)),
        foreground_id: "fg-test".to_string(),
        escaped: Arc::default(),
        fences: Arc::new(Mutex::new(fences)),
        stop_flag: Arc::new(AtomicBool::new(false)),
        tap_port: AtomicUsize::new(0),
        delivered_tap_port: AtomicUsize::new(0),
        escape_down_at_ms: AtomicU64::new(0),
        escape_up_seen: AtomicBool::new(false),
        last_non_self_hid_ms: Arc::new(AtomicU64::new(0)),
        on_escape: None,
    });
    let ctx_ptr: *mut TapContext = (&raw const *ctx).cast_mut();
    // SAFETY: Allocates real Quartz keyboard CGEvents and invokes `foreground_hid_tap_cb` directly
    // without posting them to the OS.
    let src = CfRef::from_owned(unsafe { CGEventSourceCreate(K_CG_EVENT_SOURCE_STATE_HID_SYSTEM).cast_const() })?;
    let mut results = Vec::with_capacity(events.len());
    for &(event_type, keycode, source_pid) in events {
        let is_down = u8::from(event_type == K_CG_EVENT_KEY_DOWN);
        // SAFETY: `src` is a live CGEventSourceRef.
        let ev =
            CfRef::from_owned(unsafe { CGEventCreateKeyboardEvent(src.as_mut_ptr(), keycode, is_down).cast_const() })?;
        // SAFETY: Stamps field 41 (`source_pid`) onto the freshly created event.
        unsafe {
            CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, source_pid);
        }
        let ret = foreground_hid_tap_cb(ptr::null_mut(), event_type, ev.as_mut_ptr(), ctx_ptr.cast());
        results.push(HidTapTestOutcome {
            passed_through: !ret.is_null(),
            escape_triggered: ctx.escaped.lock().ok().is_some_and(|g| g.as_deref() == Some("fg-test")),
            draining: ctx.draining(),
            stop_triggered: ctx.stop_flag.load(Ordering::Acquire),
            fence_tripped: fence.is_revoked(),
        });
    }
    drop(ctx);
    Some(results)
}

#[cfg(test)]
fn keyboard_handover(down_secs: f64, up_secs: f64) -> Result<(), DriverError> {
    keyboard_handover_with_self(down_secs, up_secs, down_secs, up_secs, None)
}

fn keyboard_handover_with_self(
    combined_down: f64,
    combined_up: f64,
    hid_down: f64,
    hid_up: f64,
    since_self_secs: Option<f64>,
) -> Result<(), DriverError> {
    if combined_down >= KEYBOARD_QUIET_SECS && combined_up >= KEYBOARD_QUIET_SECS {
        return Ok(());
    }
    // If physical HID keyboard is quiet and the combined-session timer matches our own recent
    // synthetic keystroke (within 200 ms kernel delivery tolerance), do not block on our own input.
    if hid_down >= KEYBOARD_QUIET_SECS
        && hid_up >= KEYBOARD_QUIET_SECS
        && let Some(since_self) = since_self_secs
        && since_self <= KEYBOARD_QUIET_SECS + 0.25
        && combined_down + 0.20 >= since_self
        && combined_up + 0.20 >= since_self
    {
        return Ok(());
    }
    Err(DriverError::refused(RefusalCode::UserActive, "wait for typing to stop before taking foreground control"))
}

fn hid_idle_secs(event_type: u32) -> f64 {
    // SAFETY: Pure read of Quartz hardware HID idle time since the specified event type.
    unsafe { CGEventSourceSecondsSinceLastEventType(K_CG_EVENT_SOURCE_STATE_HID_SYSTEM, event_type) }
}

pub(super) fn require_quiet_keyboard() -> Result<(), DriverError> {
    let since = |stamp: &AtomicU64| {
        let posted = stamp.load(Ordering::Acquire);
        (posted > 0).then(|| now_epoch_ms().saturating_sub(posted) as f64 / 1000.0)
    };
    let session = [session_idle_secs(K_CG_EVENT_KEY_DOWN), session_idle_secs(K_CG_EVENT_KEY_UP)];
    let hid = [hid_idle_secs(K_CG_EVENT_KEY_DOWN), hid_idle_secs(K_CG_EVENT_KEY_UP)];
    let newest = session.into_iter().chain(hid).fold(f64::INFINITY, f64::min);
    if last_key_is_ours(newest, since(&LAST_SELF_HID_KEY_EPOCH_MS)) {
        return Ok(());
    }
    keyboard_handover_with_self(session[0], session[1], hid[0], hid[1], since(&LAST_SELF_INPUT_EPOCH_MS))
}

impl ForegroundGuard {
    pub(super) fn engage(
        foreground_id: &str,
        escaped: EscapeLatch,
        on_escape: Option<EscapeCallback>,
        cross_agent: CrossAgentForegroundLease,
    ) -> Result<Self, DriverError> {
        let saved_cursor = Arc::new(Mutex::new(current_cursor_location_point()));
        let stop_flag = Arc::new(AtomicBool::new(false));
        let run_loop: Arc<Mutex<Option<CfRef>>> = Arc::new(Mutex::new(None));
        let fences: Arc<Mutex<EscapeFences>> = Arc::default();
        let last_non_self_hid_ms = Arc::new(AtomicU64::new(0));
        let in_flight = Arc::new(AtomicI64::new(0));
        let generation = HID_GENERATION
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |g| Some(if g == u16::MAX { 1 } else { g + 1 }))
            .unwrap_or(1);
        let event_tag = computah_hid_event_tag(generation);
        let (sender, ready) = mpsc::channel();
        let signal = move |result| drop(sender.send(result));

        let fences_clone = Arc::clone(&fences);
        let non_self_hid_clone = Arc::clone(&last_non_self_hid_ms);
        let in_flight_clone = Arc::clone(&in_flight);
        let foreground_id = foreground_id.to_string();
        let stop_clone = Arc::clone(&stop_flag);
        let rl_clone = Arc::clone(&run_loop);
        let cursor_clone = Arc::clone(&saved_cursor);
        let self_pid = i64::from(std::process::id());
        let denied = |msg: &str| DriverError::refused(RefusalCode::PermissionDenied, msg);

        let handle = thread::Builder::new()
            .name("computah-hid-tap".to_string())
            .spawn(move || {
                let tap_ctx = Box::new(TapContext {
                    self_pid,
                    event_tag,
                    in_flight: in_flight_clone,
                    foreground_id,
                    escaped,
                    fences: fences_clone,
                    stop_flag: Arc::clone(&stop_clone),
                    tap_port: AtomicUsize::new(0),
                    delivered_tap_port: AtomicUsize::new(0),
                    escape_down_at_ms: AtomicU64::new(0),
                    escape_up_seen: AtomicBool::new(false),
                    last_non_self_hid_ms: non_self_hid_clone,
                    on_escape,
                });
                let ctx_ptr: *mut TapContext = (&raw const *tap_ctx).cast_mut();
                let setup_guard = tap_setup_lock(K_CG_HID_EVENT_TAP).lock().unwrap_or_else(|e| e.into_inner());
                wait_for_own_tap_drain(K_CG_HID_EVENT_TAP, Duration::from_millis(80));
                let Some(taps_before) = tap_ids_before() else {
                    drop(setup_guard);
                    return signal(Err(denied("CGGetEventTapList failed before creating HID event tap")));
                };
                if let Err(err) = require_quiet_keyboard() {
                    drop(setup_guard);
                    return signal(Err(err));
                }
                // SAFETY: `ctx_ptr` stays pinned until after `CFMachPortInvalidate` below.
                let tap = unsafe {
                    CGEventTapCreate(
                        K_CG_HID_EVENT_TAP,
                        K_CG_HEAD_INSERT_EVENT_TAP,
                        K_CG_EVENT_TAP_OPTION_DEFAULT,
                        FOREGROUND_HID_EVENTS_MASK,
                        foreground_hid_tap_cb,
                        ctx_ptr.cast(),
                    )
                };
                if tap.is_null() {
                    drop(setup_guard);
                    return signal(Err(denied("failed to create HID event tap (grant Input Monitoring permission)")));
                }
                // Quartz strips keyboard bits it will not deliver: without them Escape cannot abort.
                let own_tap_ids =
                    wait_for_new_tap_keyboard_events(&taps_before, K_CG_HID_EVENT_TAP, 12, Duration::from_millis(10));
                let keys_granted = own_tap_ids.is_some();
                let src = if keys_granted {
                    // SAFETY: `tap` is a live owned CFMachPortRef.
                    unsafe { CFMachPortCreateRunLoopSource(ptr::null(), tap, 0) }
                } else {
                    ptr::null_mut()
                };
                if src.is_null() {
                    let dying_ids =
                        own_tap_ids.unwrap_or_else(|| new_own_tap_ids_any(&taps_before, K_CG_HID_EVENT_TAP));
                    note_stopped_tap_ids(K_CG_HID_EVENT_TAP, &dying_ids);
                    // SAFETY: Invalidates and releases the tap we own before reporting failure.
                    unsafe {
                        CFMachPortInvalidate(tap);
                        CFRelease(tap.cast());
                    }
                    drop(setup_guard);
                    return signal(Err(denied(if keys_granted {
                        "failed to create HID event tap run-loop source"
                    } else {
                        "HID event tap was granted without key down/up events; Escape could not abort (grant \
                         Input Monitoring)"
                    })));
                }
                drop(setup_guard);
                tap_ctx.tap_port.store(tap as usize, Ordering::Release);
                // Without this one, letting go waits `DELIVERY_PATIENCE` and hopes.
                // Serialize session-tap creation/teardown with `focus_tap::MutationTap` so tap IDs
                // and drain tracking at `K_CG_ANNOTATED_SESSION_EVENT_TAP` never cross-contaminate.
                let session_setup_guard = tap_setup_lock(K_CG_ANNOTATED_SESSION_EVENT_TAP)
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                wait_for_own_tap_drain(K_CG_ANNOTATED_SESSION_EVENT_TAP, Duration::from_millis(80));
                let session_taps_before = tap_ids_before();
                // SAFETY: `ctx_ptr` stays pinned until after `delivered` is invalidated below.
                let (delivered, delivered_src) = unsafe {
                    let tap = CGEventTapCreate(
                        K_CG_ANNOTATED_SESSION_EVENT_TAP,
                        K_CG_TAIL_APPEND_EVENT_TAP,
                        K_CG_EVENT_TAP_OPTION_LISTEN_ONLY,
                        DELIVERED_EVENTS_MASK,
                        delivered_tap_cb,
                        ctx_ptr.cast(),
                    );
                    let src = if tap.is_null() {
                        ptr::null_mut()
                    } else {
                        CFMachPortCreateRunLoopSource(ptr::null(), tap, 0)
                    };
                    (tap, src)
                };
                let delivered_tap_ids = if delivered.is_null() {
                    Vec::new()
                } else if let Some(before) = session_taps_before.as_deref() {
                    // Poll briefly so WindowServer publishes the new session tap before releasing
                    // `SESSION_LOCK`; otherwise a concurrent `MutationTap` could misattribute it.
                    let mut ids = Vec::new();
                    for attempt in 0..12 {
                        ids = new_own_tap_ids_any(before, K_CG_ANNOTATED_SESSION_EVENT_TAP);
                        if !ids.is_empty() || attempt == 11 {
                            break;
                        }
                        thread::sleep(Duration::from_millis(10));
                    }
                    ids
                } else {
                    Vec::new()
                };
                drop(session_setup_guard);
                if !delivered.is_null() {
                    tap_ctx.delivered_tap_port.store(delivered as usize, Ordering::Release);
                }

                // SAFETY: `tap`/`src` are live; the run loop is retained with `CfRef` before sharing
                // across threads and released only after removal/invalidation.
                unsafe {
                    let rl = CFRunLoopGetCurrent();
                    if let Some(retained_rl) = CfRef::retain_borrowed(rl.cast_const())
                        && let Ok(mut guard) = rl_clone.lock()
                    {
                        *guard = Some(retained_rl);
                    }
                    CFRunLoopAddSource(rl, src, kCFRunLoopDefaultMode);
                    CGEventTapEnable(tap, 1);
                    if !delivered_src.is_null() {
                        CFRunLoopAddSource(rl, delivered_src, kCFRunLoopDefaultMode);
                        CGEventTapEnable(delivered, 1);
                    }
                    signal(Ok(()));
                    while !stop_clone.load(Ordering::Acquire) || tap_ctx.draining() {
                        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, 0);
                    }
                    CGEventTapEnable(tap, 0);
                    CFRunLoopRemoveSource(rl, src, kCFRunLoopDefaultMode);
                    if let Some(ids) = &own_tap_ids {
                        note_stopped_tap_ids(K_CG_HID_EVENT_TAP, ids);
                    }
                    CFMachPortInvalidate(tap);
                    if !delivered.is_null() {
                        CGEventTapEnable(delivered, 0);
                        if !delivered_src.is_null() {
                            CFRunLoopRemoveSource(rl, delivered_src, kCFRunLoopDefaultMode);
                        }
                        note_stopped_tap_ids(K_CG_ANNOTATED_SESSION_EVENT_TAP, &delivered_tap_ids);
                        CFMachPortInvalidate(delivered);
                        tap_ctx.delivered_tap_port.store(0, Ordering::Release);
                        CFRelease(delivered.cast());
                    }
                    if !delivered_src.is_null() {
                        CFRelease(delivered_src.cast());
                    }
                    if let Ok(mut guard) = rl_clone.lock() {
                        *guard = None;
                    }
                    tap_ctx.tap_port.store(0, Ordering::Release);
                    CFRelease(src.cast());
                    CFRelease(tap.cast());
                }
                if tap_ctx.escape_down_at_ms.load(Ordering::Acquire) != 0 {
                    restore_saved_cursor(&cursor_clone);
                }
                drop(tap_ctx);
            })
            .map_err(|err| DriverError::new(format!("failed to spawn HID tap thread: {err}")))?;

        let startup =
            ready.recv_timeout(Duration::from_secs(2)).unwrap_or_else(|_| Err(denied("HID tap startup timed out")));

        if let Err(err) = startup {
            stop_flag.store(true, Ordering::Release);
            if let Some(rl) = run_loop.lock().ok().and_then(|mut guard| guard.take()) {
                // SAFETY: `rl` is a CFRetain-owned CFRunLoopRef; stopping it wakes a stuck tap thread before join.
                unsafe { CFRunLoopStop(rl.as_mut_ptr()) };
            }
            drop(handle.join());
            return Err(err);
        }

        Ok(Self {
            saved_cursor,
            stop_flag,
            run_loop,
            fences,
            last_non_self_hid_ms,
            event_tag,
            in_flight,
            thread: Some(handle),
            cross_agent: Some(cross_agent),
        })
    }

    /// Install this guard as the active process-wide HID delivery tracker. Must be called only
    /// by the winning reservation under `MacOsDriver::foreground` lock so a retired starter cannot
    /// clobber a newer active guard's tag/counter.
    pub(super) fn activate_hid_delivery(&self) {
        if let Ok(mut active) = active_hid_delivery().lock() {
            *active = Some(ActiveHidDelivery { event_tag: self.event_tag, in_flight: Arc::clone(&self.in_flight) });
        }
    }

    #[must_use]
    pub(super) fn last_non_self_hid_ms(&self) -> u64 {
        self.last_non_self_hid_ms.load(Ordering::Acquire)
    }

    /// Arm `fence` so Escape on this lock trips it from the tap thread (at once if already latched).
    pub(super) fn attach_fence(&self, fence: &RevocationFence) {
        match self.fences.lock() {
            Ok(mut fences) if !fences.latched => {
                fences.armed.retain(|weak| weak.strong_count() > 0);
                fences.armed.push(fence.downgrade());
            }
            _ => fence.revoke(),
        }
    }

    pub(super) fn release(&mut self) {
        // Keys still on their way would go to the next app that comes to the front.
        let stopped = || self.stop_flag.load(Ordering::Acquire);
        wait_for_delivery(DELIVERY_PATIENCE, DELIVERY_LIMIT, stopped, || self.in_flight.load(Ordering::Acquire));
        if let Ok(mut active) = active_hid_delivery().lock()
            && active.as_ref().is_some_and(|cur| Arc::ptr_eq(&cur.in_flight, &self.in_flight))
        {
            *active = None;
        }
        self.stop_flag.store(true, Ordering::Release);
        let retained_rl = self.run_loop.lock().ok().and_then(|mut guard| guard.take());
        if let Some(rl) = retained_rl {
            // SAFETY: `rl` is a CFRetain-owned CFRunLoopRef; stopping it cannot UAF.
            unsafe { CFRunLoopStop(rl.as_mut_ptr()) };
        }
        if let Some(handle) = self.thread.take()
            && handle.thread().id() != thread::current().id()
        {
            drop(handle.join());
        }
        restore_saved_cursor(&self.saved_cursor);
        self.cross_agent = None;
    }
}

impl Drop for ForegroundGuard {
    fn drop(&mut self) {
        self.release();
    }
}

fn restore_saved_cursor(saved: &Mutex<Option<CGPoint>>) {
    let pt = saved.lock().ok().and_then(|mut guard| guard.take());
    if let Some(pt) = pt {
        // SAFETY: Restores the user's pre-foreground cursor location and mouse association.
        unsafe {
            let _ = CGWarpMouseCursorPosition(pt);
            let _ = CGAssociateMouseAndMouseCursorPosition(1);
        }
    }
}

/// Target-scoped human-activity yield check.
///
/// When `fg_non_self_hid_ms` is `Some(ts)` (an active `ForegroundGuard` HID tap is filtering
/// `source_pid == self_pid`), yields ONLY when the tap actually saw a non-self HID event after
/// `since_epoch_ms` — eliminating false `UserActive` from synthetic events or clock jitter.
/// In background mode, yields only when human HID input targets the leased app/window.
#[must_use]
pub(super) fn human_interacted_with_target(
    pid: u32,
    window_id: u64,
    since_epoch_ms: u64,
    fg_non_self_hid_ms: Option<u64>,
) -> bool {
    if let Some(non_self_ms) = fg_non_self_hid_ms {
        return non_self_ms > since_epoch_ms;
    }
    let hid_active = hid_interacted_since(since_epoch_ms);
    if !hid_active {
        return false;
    }
    let front_pid = frontmost_application_pid();
    let cursor = current_cursor_location_point().map(|p| (p.x, p.y));
    let leased_bounds: Option<Rect> = find_window_by_id(pid, window_id).ok().flatten().map(|w| w.bounds);
    let top_is_leased = cursor
        .and_then(|(x, y)| topmost_window_at_point(x, y))
        .is_some_and(|(top_pid, top_wid)| top_pid == pid && top_wid == window_id);

    should_yield_to_human(false, pid, front_pid, leased_bounds, cursor, top_is_leased, hid_active)
}

fn classify_hid_activity(elapsed_secs: f64, idle_secs: f64, since_self_secs: Option<f64>, button_held: bool) -> bool {
    if elapsed_secs <= 0.02 {
        return false;
    }
    if button_held {
        return true;
    }
    if !idle_secs.is_finite() || idle_secs < 0.0 || idle_secs >= elapsed_secs {
        return false;
    }
    // If our own helper posted a synthetic CGEvent at `since_self` ago, and the OS session idle
    // timer is at or older than `since_self` (within 200 ms VM/kernel delivery tolerance), the
    // observed session activity came from our own synthetic post rather than a human.
    if let Some(since_self) = since_self_secs
        && since_self <= elapsed_secs + 0.25
        && idle_secs + 0.20 >= since_self
    {
        return false;
    }
    true
}

/// The system can go on counting our own press as held, for instance while a web menu it opened is up.
/// A person who pressed before our latest input was already noticed then.
fn pressed_by_us(down_idle_secs: f64, since_self_secs: Option<f64>) -> bool {
    since_self_secs.is_some_and(|since_self| down_idle_secs + 0.20 >= since_self)
}

pub(super) fn session_idle_secs(event_type: u32) -> f64 {
    // SAFETY: Pure read of Quartz combined session idle time since the specified event type.
    unsafe { CGEventSourceSecondsSinceLastEventType(K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION, event_type) }
}

pub(super) fn hid_interacted_since(since_epoch_ms: u64) -> bool {
    let now_ms = now_epoch_ms();
    let elapsed_secs = now_ms.saturating_sub(since_epoch_ms) as f64 / 1000.0;
    if elapsed_secs <= 0.02 {
        return false;
    }
    let idle_secs = session_idle_secs(K_CG_ANY_INPUT_EVENT_TYPE);
    let posted = LAST_SELF_INPUT_EPOCH_MS.load(Ordering::Acquire);
    let since_self = (posted > 0).then(|| now_ms.saturating_sub(posted) as f64 / 1000.0);
    // SAFETY: Pure read of left mouse button state.
    let button_held =
        unsafe { CGEventSourceButtonState(K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION, K_CG_MOUSE_BUTTON_LEFT) != 0 };
    let held_by_person = button_held && !pressed_by_us(session_idle_secs(K_CG_EVENT_LEFT_MOUSE_DOWN), since_self);
    classify_hid_activity(elapsed_secs, idle_secs, since_self, held_by_person)
}

fn current_cursor_location_point() -> Option<CGPoint> {
    // SAFETY: `CGEventCreate(NULL)` snapshots current cursor coordinates.
    let ev = CfRef::from_owned(unsafe { CGEventCreate(ptr::null_mut()).cast_const() })?;
    // SAFETY: `ev` is a live CGEventRef.
    Some(unsafe { CGEventGetLocation(ev.as_mut_ptr()) })
}

#[cfg(test)]
mod tests {
    use super::{RefusalCode, classify_hid_activity, keyboard_handover, keyboard_handover_with_self};

    #[test]
    fn recent_press_or_release_blocks_foreground_until_quiet() {
        for (down, up) in [(0.12, 1.0), (1.0, 0.12)] {
            assert_eq!(keyboard_handover(down, up).err().and_then(|err| err.refusal), Some(RefusalCode::UserActive));
        }
        assert!(keyboard_handover(0.6, 0.5).is_ok());
        // Our own recent synthetic keystroke with quiet physical HID must NOT trigger false UserActive.
        assert!(keyboard_handover_with_self(0.10, 0.10, 2.0, 2.0, Some(0.12)).is_ok());
        // Physical HID typing still refuses even when synthetic input was recent.
        assert_eq!(
            keyboard_handover_with_self(0.10, 0.10, 0.10, 0.10, Some(0.12)).err().and_then(|e| e.refusal),
            Some(RefusalCode::UserActive)
        );
        // Remote/Screen-Sharing typing (unexplained by our own synthetic timestamp) still refuses.
        assert_eq!(
            keyboard_handover_with_self(0.05, 0.05, 2.0, 2.0, Some(0.45)).err().and_then(|e| e.refusal),
            Some(RefusalCode::UserActive)
        );
    }

    #[test]
    fn letting_go_waits_while_our_keys_keep_arriving_but_not_for_one_that_never_does() {
        use super::wait_for_delivery;
        use std::time::{Duration, Instant};
        let (patience, limit) = (Duration::from_millis(60), Duration::from_secs(5));
        // Six keys, one every 15 ms: longer than the patience in all, never between two.
        let started = Instant::now();
        let arriving = || 6 - i64::try_from(started.elapsed().as_millis() / 15).unwrap_or(6);
        assert!(wait_for_delivery(patience, limit, || false, arriving));
        assert!(started.elapsed() >= Duration::from_millis(75));
        assert!(!wait_for_delivery(patience, limit, || false, || 1), "swallowed by another program");
        assert!(!wait_for_delivery(limit, limit, || true, || 1), "Escape ends the wait");
    }

    #[test]
    fn our_own_hardware_typing_is_not_a_person_but_a_key_after_it_is() {
        assert!(super::last_key_is_ours(0.110, Some(0.108)));
        assert!(!super::last_key_is_ours(0.050, Some(0.108)));
        assert!(!super::last_key_is_ours(0.050, None));
    }

    #[test]
    fn synthetic_event_jitter_does_not_trigger_false_user_active_but_real_human_input_does() {
        // Synthetic post happened 0.12s ago; OS reports idle_secs=0.05s (70ms skew) -> NOT human!
        assert!(!classify_hid_activity(0.50, 0.05, Some(0.12), false));
        // Synthetic post happened 0.10s ago; OS reports idle_secs=0.19s (90ms skew) -> NOT human!
        assert!(!classify_hid_activity(0.50, 0.19, Some(0.10), false));
        // A button that went down with our own click is ours; one that went down since is a person's.
        assert!(super::pressed_by_us(1.50, Some(1.52)));
        assert!(!super::pressed_by_us(0.30, Some(1.52)));
        assert!(!super::pressed_by_us(0.30, None));
        // No synthetic post since observe, human acted 0.10s ago (elapsed 0.50s) -> human!
        assert!(classify_hid_activity(0.50, 0.10, None, false));
        // Synthetic post happened 0.45s ago, human acted 0.05s ago (400ms AFTER self) -> human!
        assert!(classify_hid_activity(0.60, 0.05, Some(0.45), false));
        // Held mouse button always reports active human input.
        assert!(classify_hid_activity(0.50, 5.0, Some(0.10), true));
        // No activity since observe.
        assert!(!classify_hid_activity(0.50, 1.2, None, false));
    }

    #[test]
    fn hid_in_flight_decrement_never_underflows_and_tags_distinguish_generations() {
        use super::super::ffi::{computah_hid_event_tag, is_computah_hid_event_tag};
        use super::dec_in_flight;
        use std::sync::atomic::{AtomicI64, Ordering};

        let counter = AtomicI64::new(0);
        dec_in_flight(&counter);
        assert_eq!(counter.load(Ordering::Acquire), 0);
        counter.fetch_add(2, Ordering::AcqRel);
        dec_in_flight(&counter);
        assert_eq!(counter.load(Ordering::Acquire), 1);
        dec_in_flight(&counter);
        dec_in_flight(&counter);
        assert_eq!(counter.load(Ordering::Acquire), 0);

        let tag1 = computah_hid_event_tag(1);
        let tag2 = computah_hid_event_tag(2);
        assert_ne!(tag1, tag2);
        assert!(is_computah_hid_event_tag(tag1));
        assert!(is_computah_hid_event_tag(tag2));
        assert!(!is_computah_hid_event_tag(0));
    }
}
