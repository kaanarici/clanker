//! macOS background zero-focus-steal & foreground input dispatch with exact CGEvent fields
//! (`7=3` background-only, `41=self_pid`, `51/91/92=window_id`, paired `0`/`58` mouse event number),
//! mutation-scoped focus preservation, a fenced dispatch path, and a drop guard that always releases
//! a pressed mouse button.

#![allow(unsafe_code, reason = "isolated macOS CoreGraphics/AX input FFI")]

use std::ffi::c_void;
use std::ptr;
use std::sync::Mutex;
use std::sync::atomic::{AtomicI64, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use crate::driver::ActionContext;
use crate::policy::normalize_key_chord;
use crate::protocol::{ActionKind, DeliveryMode, HeldKey, MouseButton, Rect};
use crate::receipt::{ActionEffect, ReadbackEvidence, RefusalCode};

use super::ax::{check_live_point_target_hit, copy_ax_bool_or_int, copy_ax_string};
use super::ax_actions::{is_element_in_modal, perform_select_option, try_focus_element_background};
use super::cf_helpers::{frontmost_application_pid, optional_spis};
use super::fence::{check_fence, check_pointer_on_space};
use super::ffi::{
    CGEventCreateCopy, CGEventCreateMouseEvent, CGEventGetIntegerValueField, CGEventPostToPid, CGEventRef,
    CGEventSetFlags, CGEventSetIntegerValueField, CGEventSetLocation, CGEventSourceCreate, CGPoint,
    COMPUTAH_SYNTHETIC_EVENT_MAGIC, CfRef, K_CG_EVENT_FLAG_MASK_COMMAND, K_CG_EVENT_FLAG_MASK_SHIFT,
    K_CG_EVENT_LEFT_MOUSE_DOWN, K_CG_EVENT_LEFT_MOUSE_DRAGGED, K_CG_EVENT_LEFT_MOUSE_UP, K_CG_EVENT_MOUSE_ENTERED,
    K_CG_EVENT_MOUSE_MOVED, K_CG_EVENT_OTHER_MOUSE_DOWN, K_CG_EVENT_OTHER_MOUSE_UP, K_CG_EVENT_RIGHT_MOUSE_DOWN,
    K_CG_EVENT_RIGHT_MOUSE_UP, K_CG_EVENT_SOURCE_STATE_HID_SYSTEM, K_CG_EVENT_SOURCE_UNIX_PROCESS_ID,
    K_CG_EVENT_SOURCE_USER_DATA, K_CG_EVENT_WINDOW_ID, K_CG_MOUSE_BUTTON_CENTER, K_CG_MOUSE_BUTTON_LEFT,
    K_CG_MOUSE_BUTTON_RIGHT, K_CG_MOUSE_EVENT_BUTTON_NUMBER, K_CG_MOUSE_EVENT_CLICK_STATE, K_CG_MOUSE_EVENT_DELTA_X,
    K_CG_MOUSE_EVENT_DELTA_Y, K_CG_MOUSE_EVENT_NUMBER, K_CG_MOUSE_EVENT_PAIR_NUMBER, K_CG_MOUSE_EVENT_SUBTYPE,
    K_CG_MOUSE_EVENT_WINDOW_UNDER_POINTER, K_CG_MOUSE_EVENT_WINDOW_UNDER_POINTER_CAN_HANDLE, K_CG_MOUSE_SUBTYPE_TOUCH,
};
use super::focus::{BackgroundFocusScope, MakeKeyState};
use super::keyboard::{post_key_chord, post_unicode_text};
use super::objc_rt::{AutoreleasePool, ensure_appkit_loaded, objc_class, objc_msgSend, objc_sel};
use super::pointer::{perform_drag, post_scroll_event};
use super::verify::ensure_foreground_mouse_target;

static NEXT_MOUSE_EVENT_NUMBER: AtomicI64 = AtomicI64::new(1);

/// `kCGEventSourceStatePrivate` (`CGEventTypes.h`): isolates synthetic keyboard/mouse/scroll
/// events from the user's live physical HID modifier and button state.
const K_CG_EVENT_SOURCE_STATE_PRIVATE: i32 = -1;

/// Create a private `CGEventSourceRef` so synthetic events never inherit physical HID modifiers
/// held by the user in another app, falling back to `HID_SYSTEM` only if private creation fails.
pub(super) unsafe fn create_synthetic_event_source() -> Option<CfRef> {
    // SAFETY: `CGEventSourceCreate` returns a newly owned (+1) `CGEventSourceRef` or NULL.
    unsafe {
        CfRef::from_owned(CGEventSourceCreate(K_CG_EVENT_SOURCE_STATE_PRIVATE).cast_const())
            .or_else(|| CfRef::from_owned(CGEventSourceCreate(K_CG_EVENT_SOURCE_STATE_HID_SYSTEM).cast_const()))
    }
}

/// Monotonically allocate the next mouse event number shared by paired down/drag/up events.
#[must_use]
pub fn next_mouse_event_number() -> i64 {
    NEXT_MOUSE_EVENT_NUMBER.fetch_add(1, Ordering::Relaxed)
}

/// Snapshot of CGEvent integer fields constructed for a mouse event (used in live verification tests).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MouseEventFieldSnapshot {
    pub field_0_mouse_event_number: i64,
    pub field_7_subtype: i64,
    pub field_41_source_pid: i64,
    pub field_51_window_id: i64,
    pub field_58_event_number: i64,
    pub field_91_under_pointer: i64,
    pub field_92_can_handle: i64,
}

const FG_MOVE_SETTLE: Duration = Duration::from_millis(4);
const HOT_CORNER_MARGIN_PT: f64 = 5.0;

/// Pull a foreground pointer target 5 pt away from a display's exact corners so macOS Hot Corners
/// (Quick Note, Mission Control, Lock Screen, Display Sleep) are never triggered accidentally.
/// Points along non-corner edges stay untouched, and the adjusted point is only used when it remains inside `win_bounds`.
#[must_use]
fn inset_from_display_hot_corner(pt: (f64, f64), display: Rect, win_bounds: Rect) -> (f64, f64) {
    if display.width <= HOT_CORNER_MARGIN_PT * 2.0 || display.height <= HOT_CORNER_MARGIN_PT * 2.0 {
        return pt;
    }
    let min_x = display.x + HOT_CORNER_MARGIN_PT;
    let max_x = display.x + display.width - HOT_CORNER_MARGIN_PT;
    let min_y = display.y + HOT_CORNER_MARGIN_PT;
    let max_y = display.y + display.height - HOT_CORNER_MARGIN_PT;
    let cx = pt.0.clamp(min_x, max_x);
    let cy = pt.1.clamp(min_y, max_y);
    if (cx - pt.0).abs() > 0.0 && (cy - pt.1).abs() > 0.0 && win_bounds.contains(cx, cy) { (cx, cy) } else { pt }
}

fn avoid_display_hot_corner(pt: (f64, f64), win_bounds: Rect, mode: DeliveryMode) -> (f64, f64) {
    if mode != DeliveryMode::Foreground {
        return pt;
    }
    match super::capture::display_bounds_for_point(pt) {
        Some(display) => inset_from_display_hot_corner(pt, display, win_bounds),
        None => pt,
    }
}

/// Hidden-window test & timing hook: builds the real foreground click `CGEvent` sequence
/// (`mouseMoved` -> settle -> `leftMouseDown` -> `leftMouseUp`) and measures `ensure_foreground_mouse_target`
/// / `PressedButton::release` latency without touching the user's real screen or cursor.
pub fn benchmark_foreground_click_release_for_test(
    pid: u32,
    window_id: u64,
    win_bounds: Rect,
    pt: (f64, f64),
    mut on_event: impl FnMut(CGEventRef),
) -> Result<Duration, ActionEffect> {
    let start = Instant::now();
    let ev_num = next_mouse_event_number();
    let mv = build_mouse_event(
        window_id,
        win_bounds,
        K_CG_EVENT_MOUSE_MOVED,
        K_CG_MOUSE_BUTTON_LEFT,
        pt,
        0,
        None,
        None,
        DeliveryMode::Foreground,
    )?;
    on_event(mv.as_mut_ptr());
    thread::sleep(FG_MOVE_SETTLE);
    let down = build_mouse_event(
        window_id,
        win_bounds,
        K_CG_EVENT_LEFT_MOUSE_DOWN,
        K_CG_MOUSE_BUTTON_LEFT,
        pt,
        1,
        Some(ev_num),
        None,
        DeliveryMode::Foreground,
    )?;
    on_event(down.as_mut_ptr());
    let target = MouseTarget { pid, window_id, win_bounds, mode: DeliveryMode::Foreground, flags: 0 };
    // Simulate foreground MOUSE_UP after MOUSE_DOWN shifted focus/opened a popup: runs the real
    // foreground `release` verification path without posting to the global HID tap.
    let res = verify_mouse_event_target(&target, K_CG_EVENT_LEFT_MOUSE_UP, pt);
    let up = build_mouse_event(
        window_id,
        win_bounds,
        K_CG_EVENT_LEFT_MOUSE_UP,
        K_CG_MOUSE_BUTTON_LEFT,
        pt,
        1,
        Some(ev_num),
        None,
        DeliveryMode::Foreground,
    )?;
    on_event(up.as_mut_ptr());
    let elapsed = start.elapsed();
    res?;
    Ok(elapsed)
}

fn verify_mouse_event_target(target: &MouseTarget, event_type: u32, pt: (f64, f64)) -> Result<(), ActionEffect> {
    if target.mode == DeliveryMode::Background {
        if optional_spis().cg_event_set_window_location.is_none() {
            return Err(ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                "background window-relative coordinate routing SPI unavailable; refusing silent focus steal",
            ));
        }
    } else if event_type == K_CG_EVENT_LEFT_MOUSE_DRAGGED {
        // `perform_drag` verifies both `from` and `to` with full z-order/frontmost checks before
        // `LEFT_MOUSE_DOWN`. Mid-drag steps check only that the leased app stayed frontmost so we
        // never stall 60+ ms per step or call `AXRaise`/`activate` inside an active drag session.
        let front_pid = frontmost_application_pid();
        if front_pid != Some(target.pid) {
            return Err(ActionEffect::refused(
                RefusalCode::CoveredTarget,
                format!(
                    "leased app pid {} lost frontmost mid-drag (frontmost={front_pid:?}); stopping drag",
                    target.pid
                ),
            ));
        }
    } else if !is_mouse_up(event_type) {
        // Once MOUSE_DOWN passed foreground verification and was delivered, its paired MOUSE_UP
        // must release immediately without re-running activation/z-order retries (e.g. if
        // MOUSE_DOWN opened a popup, switched focus, or dismissed a dialog).
        ensure_foreground_mouse_target(target.pid, target.window_id, pt)?;
    }
    Ok(())
}

/// Construct a real `CGEventRef` for testing field stamping without posting it to the OS.
#[must_use]
pub fn inspect_mouse_event_fields_for_test(
    window_id: u64,
    win_bounds: Rect,
    event_type: u32,
    button: u32,
    pt: (f64, f64),
    event_number: Option<i64>,
    mode: DeliveryMode,
) -> Option<MouseEventFieldSnapshot> {
    let ev = build_mouse_event(window_id, win_bounds, event_type, button, pt, 1, event_number, None, mode).ok()?;
    let field = |f: u32| {
        // SAFETY: `ev` is an owned live CGEventRef.
        unsafe { CGEventGetIntegerValueField(ev.as_mut_ptr(), f) }
    };
    Some(MouseEventFieldSnapshot {
        field_0_mouse_event_number: field(K_CG_MOUSE_EVENT_NUMBER),
        field_7_subtype: field(K_CG_MOUSE_EVENT_SUBTYPE),
        field_41_source_pid: field(K_CG_EVENT_SOURCE_UNIX_PROCESS_ID),
        field_51_window_id: field(K_CG_EVENT_WINDOW_ID),
        field_58_event_number: field(K_CG_MOUSE_EVENT_PAIR_NUMBER),
        field_91_under_pointer: field(K_CG_MOUSE_EVENT_WINDOW_UNDER_POINTER),
        field_92_can_handle: field(K_CG_MOUSE_EVENT_WINDOW_UNDER_POINTER_CAN_HANDLE),
    })
}

/// Enter the background focus guard when delivering in background mode.
pub(super) fn background_scope(
    mode: DeliveryMode,
    pid: u32,
    window_id: u64,
    key_focus: bool,
) -> Result<Option<BackgroundFocusScope>, ActionEffect> {
    if mode == DeliveryMode::Background {
        BackgroundFocusScope::enter(pid, window_id, key_focus).map(Some)
    } else {
        Ok(None)
    }
}

/// Dispatch an action aimed at points, or keys for the window, by `CGEventPostToPid` or explicit foreground HID.
pub(super) fn dispatch_action(
    ctx: &ActionContext<'_>,
    last_self_input: &Mutex<Option<Instant>>,
    make_key: &MakeKeyState,
) -> ActionEffect {
    if let Err(eff) = check_fence() {
        return eff;
    }
    let mode = ctx.delivery_mode;
    let pid = ctx.lease.app.pid;
    let window_id = ctx.snapshot.window_id;
    let win_bounds = ctx.snapshot.window_bounds;

    let inside = |pt: Option<(f64, f64)>| pt.and_then(|pt| win_bounds.contained_point(pt));

    match ctx.kind {
        ActionKind::ChooseOption { value, .. } => {
            let Some(pt) = ctx.resolved_point else {
                return ActionEffect::refused(RefusalCode::InvalidAction, "choosing an option needs a point");
            };
            let hit = match check_live_point_target_hit(pid, window_id, pt, mode) {
                Ok(hit) => hit,
                Err(eff) => return eff,
            };
            let mut at = hit.map(|(el, _)| el);
            for _ in 0..4 {
                let Some(el) = at else { break };
                if copy_ax_string(el.as_ptr(), "AXRole").as_deref() == Some("AXPopUpButton") {
                    return perform_select_option(el.as_ptr(), 0, value, mode, pid, window_id);
                }
                at = super::ax_filters::copy_ax_ui_element(el.as_ptr(), "AXParent");
            }
            ActionEffect::refused(
                RefusalCode::InvalidAction,
                "there is no dropdown at that point; click it and look at what opens",
            )
        }
        ActionKind::Click { button, click_count, held, .. } => {
            let Some(pt) = inside(ctx.resolved_point) else {
                return ActionEffect::refused(
                    RefusalCode::InvalidCoordinate,
                    "the click has no point inside the window",
                );
            };
            let pt = avoid_display_hot_corner(pt, win_bounds, mode);
            let flags = match held {
                Some(HeldKey::Cmd) => K_CG_EVENT_FLAG_MASK_COMMAND,
                Some(HeldKey::Shift) => K_CG_EVENT_FLAG_MASK_SHIFT,
                None => 0,
            };
            let target = MouseTarget { pid, window_id, win_bounds, mode, flags };
            perform_pointer_click(&target, pt, *button, *click_count, last_self_input, make_key)
        }
        ActionKind::Hover { .. } => {
            let Some(pt) = inside(ctx.resolved_point) else {
                return ActionEffect::refused(
                    RefusalCode::InvalidCoordinate,
                    "hover target has no resolvable in-window coordinates",
                );
            };
            let pt = avoid_display_hot_corner(pt, win_bounds, mode);
            let _scope = match background_scope(mode, pid, window_id, false) {
                Ok(scope) => scope,
                Err(eff) => return eff,
            };
            let target = MouseTarget { pid, window_id, win_bounds, mode, flags: 0 };
            if mode == DeliveryMode::Foreground {
                // Short in-window approach triggers NSTrackingArea.mouseEntered and NSToolTipManager dwell.
                let approach =
                    foreground_hover_approach(win_bounds, pt).map(|p| avoid_display_hot_corner(p, win_bounds, mode));
                let mut prev = approach[0];
                for (idx, step_pt) in approach.into_iter().enumerate() {
                    let delta = if idx == 0 {
                        None
                    } else {
                        Some(((step_pt.0 - prev.0).round() as i64, (step_pt.1 - prev.1).round() as i64))
                    };
                    if let Err(eff) = target.post_with_delta(
                        K_CG_EVENT_MOUSE_MOVED,
                        K_CG_MOUSE_BUTTON_LEFT,
                        step_pt,
                        0,
                        None,
                        delta,
                        last_self_input,
                    ) {
                        return eff;
                    }
                    prev = step_pt;
                    if idx + 1 < 3 {
                        thread::sleep(Duration::from_millis(10));
                    }
                }
            } else {
                // Prime background window tracking/hover state before mouse-moved so toolkits
                // (GTK3, AppKit NSTrackingArea, Qt) process pointer-enter/motion without moving
                // the hardware cursor.
                if let Err(eff) = post_background_mouse_entered(&target, pt, last_self_input) {
                    return eff;
                }
                if let Err(eff) =
                    target.post(K_CG_EVENT_MOUSE_MOVED, K_CG_MOUSE_BUTTON_LEFT, pt, 0, None, last_self_input)
                {
                    return eff;
                }
            }
            ActionEffect::unverifiable("hover event dispatched; cursor hover has no AX readback")
        }
        ActionKind::Scroll { direction, amount, .. } => {
            let Some(pt) = inside(ctx.resolved_point) else {
                return ActionEffect::refused(
                    RefusalCode::InvalidCoordinate,
                    "scroll target has no resolvable in-window screen bounds",
                );
            };
            let pt = avoid_display_hot_corner(pt, win_bounds, mode);
            let target = MouseTarget { pid, window_id, win_bounds, mode, flags: 0 };
            post_scroll_event(&target, pt, *direction, *amount, last_self_input)
        }
        // Always the verified keyboard path: never a read-modify-write of `AXValue`.
        ActionKind::TypeText { text, soft_line_breaks, .. } => post_unicode_text(
            pid,
            window_id,
            win_bounds,
            text,
            *soft_line_breaks,
            mode,
            last_self_input,
            make_key,
            None,
        ),
        ActionKind::PressKey { chord, key_code, .. } => {
            let Ok(normalized) = normalize_key_chord(chord) else {
                return ActionEffect::refused(RefusalCode::BlockedKeyChord, format!("invalid key chord \"{chord}\""));
            };
            post_key_chord(pid, window_id, win_bounds, &normalized, *key_code, mode, last_self_input, make_key)
        }
        ActionKind::Drag { .. } => {
            let (Some(from), Some(to)) = (inside(ctx.resolved_point), inside(ctx.secondary_point)) else {
                return ActionEffect::refused(
                    RefusalCode::InvalidCoordinate,
                    "drag requires valid in-window start and end coordinates",
                );
            };
            let _scope = if mode == DeliveryMode::Background && optional_spis().cg_event_set_window_location.is_some() {
                match background_scope(mode, pid, window_id, true) {
                    Ok(scope) => scope,
                    Err(eff) => return eff,
                }
            } else {
                None
            };
            let from = avoid_display_hot_corner(from, win_bounds, mode);
            let to = avoid_display_hot_corner(to, win_bounds, mode);
            let _z_guard = _scope.as_ref().and_then(BackgroundFocusScope::start_popup_z_order_guard);
            let via: Vec<_> = ctx.via.iter().map(|&stop| avoid_display_hot_corner(stop, win_bounds, mode)).collect();
            perform_drag(
                &MouseTarget { pid, window_id, win_bounds, mode, flags: 0 },
                from,
                &via,
                to,
                last_self_input,
                make_key,
            )
        }
    }
}

/// Pinned `(pid, window, bounds, mode)` every mouse event of one action is routed to.
pub(super) struct MouseTarget {
    pub(super) pid: u32,
    pub(super) window_id: u64,
    pub(super) win_bounds: Rect,
    pub(super) mode: DeliveryMode,
    /// Modifier flags every event carries: what the action asked to hold, never what the person holds.
    pub(super) flags: u64,
}

impl MouseTarget {
    /// Post one mouse event. Every event except a button release passes the revocation fence first.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn post(
        &self,
        event_type: u32,
        button: u32,
        pt: (f64, f64),
        click_state: i64,
        event_number: Option<i64>,
        last_self_input: &Mutex<Option<Instant>>,
    ) -> Result<(), ActionEffect> {
        self.post_with_delta(event_type, button, pt, click_state, event_number, None, last_self_input)
    }

    /// Post one mouse event with explicit `(delta_x, delta_y)` pixel deltas (`fields 4, 5`).
    #[allow(clippy::too_many_arguments)]
    pub(super) fn post_with_delta(
        &self,
        event_type: u32,
        button: u32,
        pt: (f64, f64),
        click_state: i64,
        event_number: Option<i64>,
        delta: Option<(i64, i64)>,
        last_self_input: &Mutex<Option<Instant>>,
    ) -> Result<(), ActionEffect> {
        check_pointer_on_space()?;
        if !is_mouse_up(event_type) {
            check_fence()?;
        }
        verify_mouse_event_target(self, event_type, pt)?;
        let ev = build_mouse_event(
            self.window_id,
            self.win_bounds,
            event_type,
            button,
            pt,
            click_state,
            event_number,
            delta,
            self.mode,
        )?;
        // SAFETY: `ev` is an owned live CGEventRef.
        unsafe { CGEventSetFlags(ev.as_mut_ptr(), self.flags) };
        #[cfg(test)]
        tests::run_after_preflight();
        // Activation/verification above can take tens of ms: re-check right before the post.
        if !is_mouse_up(event_type) {
            check_fence()?;
        }
        self.post_raw(&ev)?;
        if let Ok(mut guard) = last_self_input.lock() {
            *guard = Some(Instant::now());
        }
        Ok(())
    }

    /// Post an already-built event without target verification (used for button-release cleanup).
    pub(super) fn post_raw(&self, ev: &CfRef) -> Result<(), ActionEffect> {
        check_pointer_on_space()?;
        let Ok(pid_i32) = i32::try_from(self.pid) else {
            return Err(ActionEffect::refused(RefusalCode::InvalidAction, "invalid target pid"));
        };
        #[cfg(test)]
        let deliver = tests::record_native_post(ev);
        #[cfg(not(test))]
        let deliver = true;
        if deliver {
            super::foreground::record_self_input();
            // SAFETY: `ev` is an owned live CGEventRef ready for dispatch.
            unsafe {
                if self.mode == DeliveryMode::Background {
                    CGEventPostToPid(pid_i32, ev.as_mut_ptr());
                } else {
                    super::foreground::post_hid(ev);
                }
            }
        }
        Ok(())
    }
}

fn is_mouse_up(event_type: u32) -> bool {
    matches!(event_type, K_CG_EVENT_LEFT_MOUSE_UP | K_CG_EVENT_RIGHT_MOUSE_UP | K_CG_EVENT_OTHER_MOUSE_UP)
}

/// Sends the matching button release on drop unless disarmed, so a pressed button is never left
/// stuck by an error path, a revoked fence, or a failed final mouse-up.
pub(super) struct PressedButton<'a> {
    target: &'a MouseTarget,
    up_type: u32,
    button: u32,
    event_number: i64,
    pub(super) at: (f64, f64),
    armed: bool,
}

impl<'a> PressedButton<'a> {
    pub(super) fn new(target: &'a MouseTarget, up_type: u32, button: u32, event_number: i64, at: (f64, f64)) -> Self {
        Self { target, up_type, button, event_number, at, armed: true }
    }

    /// Post the verified mouse-up; disarms only once the release was actually delivered.
    pub(super) fn release(
        &mut self,
        click_state: i64,
        last_self_input: &Mutex<Option<Instant>>,
    ) -> Result<(), ActionEffect> {
        // After revocation never re-verify/activate the target; `Drop` sends the raw release instead.
        check_fence()?;
        let res =
            self.target.post(self.up_type, self.button, self.at, click_state, Some(self.event_number), last_self_input);
        self.armed = res.is_err();
        res
    }
}

impl Drop for PressedButton<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let t = self.target;
        if let Ok(ev) = build_mouse_event(
            t.window_id,
            t.win_bounds,
            self.up_type,
            self.button,
            self.at,
            1,
            Some(self.event_number),
            None,
            t.mode,
        ) {
            drop(t.post_raw(&ev));
        }
    }
}

/// Helper used by `make_key` to send a single background left-click with a paired event number.
pub(super) fn post_single_background_click(
    pid: u32,
    window_id: u64,
    win_bounds: Rect,
    pt: (f64, f64),
    button: MouseButton,
    click_count: u8,
    last_self_input: &Mutex<Option<Instant>>,
) -> Result<(), ActionEffect> {
    let target = MouseTarget { pid, window_id, win_bounds, mode: DeliveryMode::Background, flags: 0 };
    target.post(K_CG_EVENT_MOUSE_MOVED, K_CG_MOUSE_BUTTON_LEFT, pt, 0, None, last_self_input)?;
    thread::sleep(Duration::from_millis(12));
    click_sequence(&target, pt, button, click_count, last_self_input)
}

fn mouse_button_codes(button: MouseButton) -> (u32, u32, u32) {
    match button {
        MouseButton::Left => (K_CG_EVENT_LEFT_MOUSE_DOWN, K_CG_EVENT_LEFT_MOUSE_UP, K_CG_MOUSE_BUTTON_LEFT),
        MouseButton::Right => (K_CG_EVENT_RIGHT_MOUSE_DOWN, K_CG_EVENT_RIGHT_MOUSE_UP, K_CG_MOUSE_BUTTON_RIGHT),
        MouseButton::Middle => (K_CG_EVENT_OTHER_MOUSE_DOWN, K_CG_EVENT_OTHER_MOUSE_UP, K_CG_MOUSE_BUTTON_CENTER),
    }
}

/// `click_count` paired down/up presses; every press is released even if the fence trips mid-click.
fn click_sequence(
    target: &MouseTarget,
    pt: (f64, f64),
    button: MouseButton,
    click_count: u8,
    last_self_input: &Mutex<Option<Instant>>,
) -> Result<(), ActionEffect> {
    let (down_type, up_type, cg_btn) = mouse_button_codes(button);
    for idx in 1..=click_count.max(1) {
        let ev_num = next_mouse_event_number();
        if let Err(eff) = target.post(down_type, cg_btn, pt, i64::from(idx), Some(ev_num), last_self_input) {
            return if idx == 1 {
                Err(eff)
            } else {
                Err(ActionEffect::partial(u32::from(idx - 1), "remaining clicks were not sent"))
            };
        }
        let mut pressed = PressedButton::new(target, up_type, cg_btn, ev_num, pt);
        if target.mode == DeliveryMode::Background || button != MouseButton::Left || click_count != 1 {
            thread::sleep(Duration::from_millis(10));
        }
        if target.mode == DeliveryMode::Background {
            super::focus_tap::wait_for_press(target.pid, ev_num);
        }
        if pressed.release(i64::from(idx), last_self_input).is_err() {
            return Err(ActionEffect::unverifiable("click interrupted after mouse-down; verify before retrying"));
        }
    }
    Ok(())
}

fn perform_pointer_click(
    target: &MouseTarget,
    pt: (f64, f64),
    button: MouseButton,
    click_count: u8,
    last_self_input: &Mutex<Option<Instant>>,
    make_key: &MakeKeyState,
) -> ActionEffect {
    if let Err(eff) = check_pointer_on_space() {
        return eff;
    }
    let verified_hit = match check_live_point_target_hit(target.pid, target.window_id, pt, target.mode) {
        Ok(hit) => hit,
        Err(eff) => return eff,
    };
    // A modal loop can drop a process-directed click even when another app is frontmost.
    // Ask for a checked foreground dispatch before posting anything, never
    // replay a click just because its screenshot looked unchanged.
    if target.mode == DeliveryMode::Background
        && crate::policy::attended()
        && (verified_hit.as_ref().is_some_and(|(hit, role)| {
            matches!(role.as_str(), "AXButton" | "AXPopUpButton" | "AXCheckBox" | "AXRadioButton" | "AXMenuButton")
                && is_element_in_modal(hit.as_ptr())
        }) || super::verify::focused_parent_owns_sheet(target.pid, target.window_id))
    {
        return ActionEffect::refused(RefusalCode::BackgroundUnavailable, "modal control needs a foreground click");
    }
    let hit_text_before_focused =
        if target.mode == DeliveryMode::Background && button == MouseButton::Left && click_count == 1 {
            verified_hit
                .as_ref()
                .filter(|(_, role)| crate::policy::is_text_input_role(role))
                .map(|(el, _)| copy_ax_bool_or_int(el.as_ptr(), "AXFocused").unwrap_or(false))
        } else {
            None
        };
    let _scope = match background_scope(target.mode, target.pid, target.window_id, true) {
        Ok(scope) => scope,
        Err(eff) => return eff,
    };
    let _z_guard = _scope.as_ref().and_then(BackgroundFocusScope::start_popup_z_order_guard);
    if target.mode == DeliveryMode::Background
        && let Err(eff) =
            make_key.make_key_window(target.pid, target.window_id, target.win_bounds, true, |act_pt, btn, count| {
                post_single_background_click(
                    target.pid,
                    target.window_id,
                    target.win_bounds,
                    act_pt,
                    btn,
                    count,
                    last_self_input,
                )
            })
    {
        return eff;
    }

    // Prime pointer before press (12 ms settle). In background mode, post a synthetic
    // window-targeted `mouseEntered` before `mouseMoved` so toolkits that gate motion/hover
    // tracking on window entry (e.g. GTK3 GtkTreeView expanders, NSTrackingArea) receive
    // prelight/motion events without moving the user's hardware cursor.
    if target.mode == DeliveryMode::Background
        && let Err(eff) = post_background_mouse_entered(target, pt, last_self_input)
    {
        return eff;
    }
    if let Err(eff) = target.post(K_CG_EVENT_MOUSE_MOVED, K_CG_MOUSE_BUTTON_LEFT, pt, 0, None, last_self_input) {
        return eff;
    }
    let move_settle = if target.mode == DeliveryMode::Foreground { FG_MOVE_SETTLE } else { Duration::from_millis(8) };
    thread::sleep(move_settle);
    if let Err(eff) = click_sequence(target, pt, button, click_count, last_self_input) {
        return eff;
    }

    if let (Some(false), Some((hit_el, hit_role))) = (hit_text_before_focused, verified_hit.as_ref()) {
        let after_focused = copy_ax_bool_or_int(hit_el.as_ptr(), "AXFocused").unwrap_or(false);
        if after_focused || try_focus_element_background(hit_el.as_ptr()) {
            return ActionEffect::confirmed(ReadbackEvidence::FocusChanged {
                element_id: None,
                observed_role: Some(hit_role.clone()),
                observed_label: copy_ax_string(hit_el.as_ptr(), "AXTitle"),
            });
        }
    }
    if target.mode == DeliveryMode::Background
        && verified_hit.is_none_or(|(_, role)| matches!(role.as_str(), "AXWindow" | "AXApplication"))
    {
        return ActionEffect::unverifiable(
            "Click sent, no control verified. Some apps use the real pointer. Check the screenshot before typing; use foreground() only if allowed.",
        );
    }
    ActionEffect::unverifiable("pointer click sent; observe again to verify the result")
}

/// Compute a 3-point in-window foreground hover approach into `pt` so `NSTrackingArea.mouseEntered`
/// and `NSToolTipManager` dwell start cleanly without ever leaving `win_bounds`.
fn foreground_hover_approach(win_bounds: Rect, pt: (f64, f64)) -> [(f64, f64); 3] {
    let min_x = win_bounds.x + 1.0;
    let max_x = (win_bounds.x + win_bounds.width - 1.0).max(min_x);
    let min_y = win_bounds.y + 1.0;
    let max_y = (win_bounds.y + win_bounds.height - 1.0).max(min_y);
    let sign = if pt.0 - 12.0 >= min_x { -1.0 } else { 1.0 };
    let p0 = ((pt.0 + sign * 12.0).clamp(min_x, max_x), pt.1.clamp(min_y, max_y));
    let p1 = ((pt.0 + sign * 4.0).clamp(min_x, max_x), pt.1.clamp(min_y, max_y));
    [p0, p1, pt]
}

/// Build a background window-targeted `NSEventTypeMouseEntered` (`type = 8`) event stamped with
/// `field 41 = self_pid`, `fields 51/91/92 = window_id`, and `CGEventSetWindowLocation`.
fn build_background_mouse_entered_event(window_id: u64, win_bounds: Rect, pt: (f64, f64)) -> Option<CfRef> {
    let _pool = AutoreleasePool::new();
    if !ensure_appkit_loaded() {
        return None;
    }
    let local_x = pt.0 - win_bounds.x;
    let local_y = (win_bounds.height - (pt.1 - win_bounds.y)).max(0.0);
    let win_num = isize::try_from(window_id).unwrap_or(0);
    let ev_num = isize::try_from(next_mouse_event_number()).unwrap_or(0);
    // SAFETY: Invokes documented AppKit `+[NSEvent enterExitEventWithType:...]` and copies its
    // `CGEvent` into an owned `CfRef` inside an active autorelease pool.
    unsafe {
        let timestamp = objc_class("NSProcessInfo")
            .and_then(|cls| {
                let sel_info = objc_sel("processInfo")?;
                let sel_uptime = objc_sel("systemUptime")?;
                let send_id: extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
                    std::mem::transmute(objc_msgSend as *const c_void);
                let send_f64: extern "C" fn(*mut c_void, *mut c_void) -> f64 =
                    std::mem::transmute(objc_msgSend as *const c_void);
                let info = send_id(cls, sel_info);
                (!info.is_null()).then(|| send_f64(info, sel_uptime))
            })
            .unwrap_or(0.0);
        let cls_nsevent = objc_class("NSEvent")?;
        let sel_enter = objc_sel(
            "enterExitEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:trackingNumber:userData:",
        )?;
        let sel_cg_event = objc_sel("CGEvent")?;
        let send_enter: extern "C" fn(
            *mut c_void,
            *mut c_void,
            usize,
            CGPoint,
            usize,
            f64,
            isize,
            *mut c_void,
            isize,
            isize,
            *mut c_void,
        ) -> *mut c_void = std::mem::transmute(objc_msgSend as *const c_void);
        let ns_ev = send_enter(
            cls_nsevent,
            sel_enter,
            usize::try_from(K_CG_EVENT_MOUSE_ENTERED).ok()?,
            CGPoint { x: local_x, y: local_y },
            0,
            timestamp,
            win_num,
            ptr::null_mut(),
            ev_num,
            0,
            ptr::null_mut(),
        );
        if ns_ev.is_null() {
            return None;
        }
        let send_cg: extern "C" fn(*mut c_void, *mut c_void) -> CGEventRef =
            std::mem::transmute(objc_msgSend as *const c_void);
        let raw_cg = send_cg(ns_ev, sel_cg_event);
        if raw_cg.is_null() {
            return None;
        }
        let ev = CfRef::from_owned(CGEventCreateCopy(raw_cg).cast_const())?;
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, i64::from(std::process::id()));
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_USER_DATA, COMPUTAH_SYNTHETIC_EVENT_MAGIC);
        CGEventSetLocation(ev.as_mut_ptr(), CGPoint { x: pt.0, y: pt.1 });
        stamp_background_routing(&ev, window_id, win_bounds, pt);
        Some(ev)
    }
}

fn post_background_mouse_entered(
    target: &MouseTarget,
    pt: (f64, f64),
    last_self_input: &Mutex<Option<Instant>>,
) -> Result<(), ActionEffect> {
    check_fence()?;
    if let Some(ev) = build_background_mouse_entered_event(target.window_id, target.win_bounds, pt) {
        check_fence()?;
        target.post_raw(&ev)?;
        if let Ok(mut guard) = last_self_input.lock() {
            *guard = Some(Instant::now());
        }
    }
    Ok(())
}

/// Build a background mouse `CGEventRef` via `+[NSEvent mouseEventWithType:location:modifierFlags:
/// timestamp:windowNumber:context:eventNumber:clickCount:pressure:]` so AppKit/Electron internal
/// Mach and window fields are populated identically to real AppKit mouse events.
#[allow(clippy::too_many_arguments)]
fn build_background_mouse_event_via_nsevent(
    window_id: u64,
    win_bounds: Rect,
    event_type: u32,
    pt: (f64, f64),
    click_state: i64,
    event_number: Option<i64>,
) -> Option<CfRef> {
    let _pool = AutoreleasePool::new();
    if !ensure_appkit_loaded() {
        return None;
    }
    let local_x = pt.0 - win_bounds.x;
    let local_y = (win_bounds.height - (pt.1 - win_bounds.y)).max(0.0);
    let pressure = if matches!(
        event_type,
        K_CG_EVENT_LEFT_MOUSE_DOWN
            | K_CG_EVENT_RIGHT_MOUSE_DOWN
            | K_CG_EVENT_OTHER_MOUSE_DOWN
            | K_CG_EVENT_LEFT_MOUSE_DRAGGED
    ) {
        1.0_f32
    } else {
        0.0_f32
    };
    let win_num = isize::try_from(window_id).unwrap_or(0);
    let ev_num = isize::try_from(event_number.unwrap_or(0)).unwrap_or(0);
    let clicks = isize::try_from(click_state).unwrap_or(0);
    // SAFETY: Invokes documented AppKit `+[NSEvent mouseEventWithType:...]` and copies its `CGEvent`
    // into an owned `CfRef` inside an active autorelease pool.
    unsafe {
        let timestamp = objc_class("NSProcessInfo")
            .and_then(|cls| {
                let sel_info = objc_sel("processInfo")?;
                let sel_uptime = objc_sel("systemUptime")?;
                let send_id: extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
                    std::mem::transmute(objc_msgSend as *const c_void);
                let send_f64: extern "C" fn(*mut c_void, *mut c_void) -> f64 =
                    std::mem::transmute(objc_msgSend as *const c_void);
                let info = send_id(cls, sel_info);
                (!info.is_null()).then(|| send_f64(info, sel_uptime))
            })
            .unwrap_or(0.0);
        let cls_nsevent = objc_class("NSEvent")?;
        let sel_mouse = objc_sel(
            "mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:",
        )?;
        let sel_cg_event = objc_sel("CGEvent")?;
        let send_mouse: extern "C" fn(
            *mut c_void,
            *mut c_void,
            usize,
            CGPoint,
            usize,
            f64,
            isize,
            *mut c_void,
            isize,
            isize,
            f32,
        ) -> *mut c_void = std::mem::transmute(objc_msgSend as *const c_void);
        let ns_ev = send_mouse(
            cls_nsevent,
            sel_mouse,
            usize::try_from(event_type).ok()?,
            CGPoint { x: local_x, y: local_y },
            0_usize,
            timestamp,
            win_num,
            ptr::null_mut(),
            ev_num,
            clicks,
            pressure,
        );
        if ns_ev.is_null() {
            return None;
        }
        let send_cg: extern "C" fn(*mut c_void, *mut c_void) -> CGEventRef =
            std::mem::transmute(objc_msgSend as *const c_void);
        let raw_cg = send_cg(ns_ev, sel_cg_event);
        if raw_cg.is_null() {
            return None;
        }
        CfRef::from_owned(CGEventCreateCopy(raw_cg).cast_const())
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn build_mouse_event(
    window_id: u64,
    win_bounds: Rect,
    event_type: u32,
    button: u32,
    pt: (f64, f64),
    click_state: i64,
    event_number: Option<i64>,
    delta: Option<(i64, i64)>,
    mode: DeliveryMode,
) -> Result<CfRef, ActionEffect> {
    // SAFETY: Creates background mouse events via `NSEvent.mouseEvent(...)?.cgEvent` (falling back
    // to `CGEventCreateMouseEvent`) and foreground events via `CGEventCreateMouseEvent`, then
    // stamps exact background or foreground fields.
    unsafe {
        let loc = CGPoint { x: pt.0, y: pt.1 };
        let ev = if mode == DeliveryMode::Background {
            build_background_mouse_event_via_nsevent(window_id, win_bounds, event_type, pt, click_state, event_number)
        } else {
            None
        };
        let ev = match ev {
            Some(ev) => ev,
            None => {
                let src = create_synthetic_event_source().ok_or_else(|| {
                    ActionEffect::refused(RefusalCode::PermissionDenied, "CGEventSourceCreate failed")
                })?;
                CfRef::from_owned(CGEventCreateMouseEvent(src.as_mut_ptr(), event_type, loc, button).cast_const())
                    .ok_or_else(|| {
                        ActionEffect::refused(RefusalCode::InvalidAction, "CGEventCreateMouseEvent failed")
                    })?
            }
        };

        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, i64::from(std::process::id()));
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_USER_DATA, COMPUTAH_SYNTHETIC_EVENT_MAGIC);
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_CLICK_STATE, click_state);
        if let Some((dx, dy)) = delta {
            CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_DELTA_X, dx);
            CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_DELTA_Y, dy);
        }
        if let Some(ev_num) = event_number {
            CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_NUMBER, ev_num);
            CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_PAIR_NUMBER, ev_num);
        }
        if button == K_CG_MOUSE_BUTTON_CENTER {
            CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_BUTTON_NUMBER, 2);
        }
        // Modifier keys the person is holding must not turn a click into a shift-click.
        CGEventSetFlags(ev.as_mut_ptr(), 0);
        CGEventSetLocation(ev.as_mut_ptr(), loc);

        if mode == DeliveryMode::Background {
            stamp_background_routing(&ev, window_id, win_bounds, pt);
            CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_SUBTYPE, K_CG_MOUSE_SUBTYPE_TOUCH);
        }
        Ok(ev)
    }
}

/// Stamp fields `51/91/92 = window_id` and the window-relative location for background routing.
pub(super) fn stamp_background_routing(ev: &CfRef, window_id: u64, win_bounds: Rect, pt: (f64, f64)) {
    let wid_i64 = i64::try_from(window_id).unwrap_or(0);
    // SAFETY: `ev` is a live owned CGEventRef.
    unsafe {
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_WINDOW_ID, wid_i64);
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_WINDOW_UNDER_POINTER, wid_i64);
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_MOUSE_EVENT_WINDOW_UNDER_POINTER_CAN_HANDLE, wid_i64);
        if let Some(set_win_loc) = optional_spis().cg_event_set_window_location {
            set_win_loc(ev.as_mut_ptr(), CGPoint { x: pt.0 - win_bounds.x, y: pt.1 - win_bounds.y });
        }
    }
}

#[cfg(test)]
pub(super) use tests::take_native_post_locations;

#[cfg(test)]
mod tests {
    use std::cell::{Cell, RefCell};
    use std::sync::Mutex;

    use super::super::fence::FenceScope;
    use super::super::ffi::{CGEventGetLocation, CfRef};
    use super::super::verify::ensure_foreground_mouse_target;
    use super::{K_CG_EVENT_LEFT_MOUSE_UP, K_CG_EVENT_MOUSE_MOVED, K_CG_MOUSE_BUTTON_LEFT, MouseTarget, PressedButton};
    use crate::driver::RevocationFence;
    use crate::protocol::{DeliveryMode, Rect};
    use crate::receipt::RefusalCode;

    /// A pid no process can hold: nothing here ever reaches a real app.
    const NO_SUCH_PID: u32 = 0x7fff_fff0;
    const BOUNDS: Rect = Rect { x: 0.0, y: 0.0, width: 400.0, height: 300.0 };

    thread_local! {
        static AFTER_PREFLIGHT: RefCell<Option<Box<dyn Fn()>>> = const { RefCell::new(None) };
        static NATIVE_POSTS: Cell<usize> = const { Cell::new(0) };
        static NATIVE_POST_LOCATIONS: RefCell<Vec<(f64, f64)>> = const { RefCell::new(Vec::new()) };
    }

    pub(super) fn run_after_preflight() {
        AFTER_PREFLIGHT.with(|hook| {
            if let Some(f) = hook.borrow().as_ref() {
                f();
            }
        });
    }

    /// Unit tests record native posts instead of delivering them.
    pub(super) fn record_native_post(event: &CfRef) -> bool {
        NATIVE_POSTS.with(|n| n.set(n.get() + 1));
        // SAFETY: The borrowed CGEvent is live through the call.
        let point = unsafe { CGEventGetLocation(event.as_mut_ptr()) };
        NATIVE_POST_LOCATIONS.with(|trace| trace.borrow_mut().push((point.x, point.y)));
        false
    }

    pub(in crate::platform::macos) fn take_native_post_locations() -> Vec<(f64, f64)> {
        NATIVE_POST_LOCATIONS.with(|trace| std::mem::take(&mut *trace.borrow_mut()))
    }

    fn posts() -> usize {
        NATIVE_POSTS.with(Cell::get)
    }

    fn target(mode: DeliveryMode) -> MouseTarget {
        MouseTarget { pid: NO_SUCH_PID, window_id: 1, win_bounds: BOUNDS, mode, flags: 0 }
    }

    #[test]
    fn off_space_scope_refuses_every_pointer_post_and_click() {
        use super::super::fence::OffSpaceScope;
        use super::super::focus::MakeKeyState;
        use super::{K_CG_EVENT_LEFT_MOUSE_DOWN, perform_pointer_click};
        use crate::protocol::MouseButton;

        let before = posts();
        let last = Mutex::new(None);
        {
            let _off = OffSpaceScope::install();
            for event in [K_CG_EVENT_MOUSE_MOVED, K_CG_EVENT_LEFT_MOUSE_DOWN, K_CG_EVENT_LEFT_MOUSE_UP] {
                let res =
                    target(DeliveryMode::Background).post(event, K_CG_MOUSE_BUTTON_LEFT, (10.0, 10.0), 1, None, &last);
                assert_eq!(res.err().and_then(|e| e.refusal_code()), Some(RefusalCode::OffSpace), "event {event}");
            }
            let click = perform_pointer_click(
                &target(DeliveryMode::Background),
                (10.0, 10.0),
                MouseButton::Left,
                1,
                &last,
                &MakeKeyState::new(),
            );
            assert_eq!(click.refusal_code(), Some(RefusalCode::OffSpace));
        }
        assert_eq!(posts(), before, "nothing reached the window server");
        assert!(super::super::fence::check_pointer_on_space().is_ok(), "the scope ends with the action");
    }

    #[test]
    fn fence_tripped_during_preflight_blocks_the_native_post() {
        let fence = RevocationFence::new();
        let _scope = FenceScope::install(&fence);
        let tripper = fence.clone();
        AFTER_PREFLIGHT.with(|hook| *hook.borrow_mut() = Some(Box::new(move || tripper.revoke())));
        let before = posts();
        let last = Mutex::new(None);
        let res = target(DeliveryMode::Background).post(
            K_CG_EVENT_MOUSE_MOVED,
            K_CG_MOUSE_BUTTON_LEFT,
            (10.0, 10.0),
            0,
            None,
            &last,
        );
        AFTER_PREFLIGHT.with(|hook| *hook.borrow_mut() = None);
        assert_eq!(res.err().and_then(|e| e.refusal_code()), Some(RefusalCode::LeaseRevoked));
        assert_eq!(posts(), before, "a fence tripped after preflight must stop the post");
    }

    #[test]
    fn revoked_fence_refuses_foreground_activation_before_any_ax_mutation() {
        let fence = RevocationFence::new();
        let _scope = FenceScope::install(&fence);
        fence.revoke();
        let before = posts();
        // Not frontmost, so the only way forward is activation (`AXFrontmost` / `AXRaise`).
        let res = ensure_foreground_mouse_target(NO_SUCH_PID, 1, (10.0, 10.0));
        assert_eq!(res.err().and_then(|e| e.refusal_code()), Some(RefusalCode::LeaseRevoked));
        let last = Mutex::new(None);
        let res = target(DeliveryMode::Foreground).post(
            K_CG_EVENT_MOUSE_MOVED,
            K_CG_MOUSE_BUTTON_LEFT,
            (10.0, 10.0),
            0,
            None,
            &last,
        );
        assert_eq!(res.err().and_then(|e| e.refusal_code()), Some(RefusalCode::LeaseRevoked));
        assert_eq!(posts(), before);
    }

    #[test]
    fn mouse_events_never_carry_the_keys_a_person_is_holding() -> Result<(), String> {
        use super::super::ffi::{CGEventRef, K_CG_EVENT_LEFT_MOUSE_DOWN};
        use super::build_mouse_event;

        #[link(name = "CoreGraphics", kind = "framework")]
        unsafe extern "C" {
            fn CGEventGetFlags(event: CGEventRef) -> u64;
        }

        for mode in [DeliveryMode::Background, DeliveryMode::Foreground] {
            let ev = build_mouse_event(
                1,
                BOUNDS,
                K_CG_EVENT_LEFT_MOUSE_DOWN,
                K_CG_MOUSE_BUTTON_LEFT,
                (20.0, 30.0),
                1,
                Some(1),
                None,
                mode,
            )
            .map_err(|e| format!("{e:?}"))?;
            // SAFETY: `ev` is a live owned CGEventRef.
            assert_eq!(unsafe { CGEventGetFlags(ev.as_mut_ptr()) }, 0, "{mode:?}");
        }
        Ok(())
    }

    #[test]
    fn pressed_button_is_still_released_after_the_fence_trips() {
        let fence = RevocationFence::new();
        let _scope = FenceScope::install(&fence);
        let t = target(DeliveryMode::Background);
        let before = posts();
        let mut pressed = PressedButton::new(&t, K_CG_EVENT_LEFT_MOUSE_UP, K_CG_MOUSE_BUTTON_LEFT, 7, (5.0, 5.0));
        fence.revoke();
        let res = pressed.release(1, &Mutex::new(None));
        assert_eq!(res.err().and_then(|e| e.refusal_code()), Some(RefusalCode::LeaseRevoked));
        drop(pressed);
        assert_eq!(posts(), before + 1, "the raw mouse-up for an issued press is never fenced");
    }

    #[test]
    fn foreground_drag_step_fails_fast_without_activation_stall_when_not_frontmost() {
        let t = target(DeliveryMode::Foreground);
        // Warm AppKit once before measuring steady-state mid-drag frontmost check latency.
        std::hint::black_box(super::frontmost_application_pid());
        let start = std::time::Instant::now();
        let res = super::verify_mouse_event_target(&t, super::K_CG_EVENT_LEFT_MOUSE_DRAGGED, (20.0, 20.0));
        let elapsed = start.elapsed();
        assert_eq!(res.err().and_then(|e| e.refusal_code()), Some(RefusalCode::CoveredTarget));
        assert!(
            elapsed < std::time::Duration::from_millis(50),
            "mid-drag check must not enter activation/AXRaise retry loop; took {}ms",
            elapsed.as_millis()
        );
    }

    #[test]
    fn foreground_mouse_up_does_not_reverify_or_stall() {
        let fence = RevocationFence::new();
        let _scope = FenceScope::install(&fence);
        // Simulate a foreground MOUSE_DOWN that opened a popup or shifted frontmost before MOUSE_UP.
        let t = target(DeliveryMode::Foreground);
        let last = Mutex::new(None);
        let mut pressed = PressedButton::new(&t, K_CG_EVENT_LEFT_MOUSE_UP, K_CG_MOUSE_BUTTON_LEFT, 9, (20.0, 20.0));
        // Warm CoreGraphics event source once before measuring steady-state release latency.
        drop(super::build_mouse_event(
            1,
            BOUNDS,
            K_CG_EVENT_LEFT_MOUSE_UP,
            K_CG_MOUSE_BUTTON_LEFT,
            (20.0, 20.0),
            1,
            Some(8),
            None,
            DeliveryMode::Foreground,
        ));
        let start = std::time::Instant::now();
        let res = pressed.release(1, &last);
        let elapsed = start.elapsed();
        assert!(
            res.is_ok(),
            "foreground MOUSE_UP after an already-verified MOUSE_DOWN must release without CoveredTarget stall: {res:?} ({}ms)",
            elapsed.as_millis()
        );
        assert!(
            elapsed < std::time::Duration::from_millis(25),
            "foreground MOUSE_UP must not enter activation retry loop; took {}ms",
            elapsed.as_millis()
        );
    }

    #[test]
    fn background_mouse_entered_event_stamps_self_pid_window_routing_and_location() -> Result<(), String> {
        use super::super::ffi::{CGEventGetIntegerValueField, K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, K_CG_EVENT_WINDOW_ID};
        use super::build_background_mouse_entered_event;

        let wid = 4242_u64;
        let pt = (24.0, 36.0);
        let ev = build_background_mouse_entered_event(wid, BOUNDS, pt)
            .ok_or_else(|| "mouseEntered CGEvent should build".to_string())?;
        // SAFETY: `ev` is an owned live CGEventRef.
        unsafe {
            assert_eq!(
                CGEventGetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_UNIX_PROCESS_ID),
                i64::from(std::process::id())
            );
            assert_eq!(CGEventGetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_WINDOW_ID), wid as i64);
            let loc = CGEventGetLocation(ev.as_mut_ptr());
            assert!((loc.x - pt.0).abs() < 0.01 && (loc.y - pt.1).abs() < 0.01);
        }
        Ok(())
    }

    #[test]
    fn display_hot_corner_margin_insets_all_four_corners_and_preserves_edges() {
        use super::inset_from_display_hot_corner;

        let display = Rect { x: 0.0, y: 0.0, width: 1440.0, height: 900.0 };
        let full_win = display;

        // All 4 display corners pull 5 pt inward.
        assert_eq!(inset_from_display_hot_corner((1.0, 2.0), display, full_win), (5.0, 5.0));
        assert_eq!(inset_from_display_hot_corner((1439.0, 1.0), display, full_win), (1435.0, 5.0));
        assert_eq!(inset_from_display_hot_corner((0.0, 899.0), display, full_win), (5.0, 895.0));
        assert_eq!(inset_from_display_hot_corner((1438.0, 898.0), display, full_win), (1435.0, 895.0));

        // Points along display edges (not in a corner) stay exact.
        assert_eq!(inset_from_display_hot_corner((720.0, 1.0), display, full_win), (720.0, 1.0));
        assert_eq!(inset_from_display_hot_corner((1.0, 450.0), display, full_win), (1.0, 450.0));
        assert_eq!(inset_from_display_hot_corner((1439.0, 450.0), display, full_win), (1439.0, 450.0));
        assert_eq!(inset_from_display_hot_corner((720.0, 899.0), display, full_win), (720.0, 899.0));

        // Negative-origin secondary display insets cleanly.
        let left_display = Rect { x: -1920.0, y: 0.0, width: 1920.0, height: 1080.0 };
        assert_eq!(inset_from_display_hot_corner((-1918.0, 2.0), left_display, left_display), (-1915.0, 5.0));

        // Never push a point outside win_bounds.
        let tiny_corner_win = Rect { x: 0.0, y: 0.0, width: 4.0, height: 4.0 };
        assert_eq!(inset_from_display_hot_corner((2.0, 2.0), display, tiny_corner_win), (2.0, 2.0));
    }
}
