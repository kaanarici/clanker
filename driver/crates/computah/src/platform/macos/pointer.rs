//! macOS pixel-unit scroll wheel and window-targeted drag with a guaranteed button release.

#![allow(unsafe_code, reason = "isolated macOS CoreGraphics scroll-wheel FFI")]

use std::thread;
use std::time::{Duration, Instant};

use crate::platform::planner::{WindowOverlayRecord, drag_duration_secs, smootherstep};
use crate::protocol::{DeliveryMode, Rect, ScrollDirection};
use crate::receipt::{ActionEffect, ReadbackEvidence, RefusalCode};

use super::ax::{check_live_point_target, check_live_point_target_hit, copy_ax_string, read_element_bounds};
use super::ax_filters::{ax_element_pid_checked, copy_ax_parent};
use super::capture::{query_above_window_records, query_above_window_records_for_pid};
use super::cf_helpers::{cf_string, optional_spis};
use super::fence::check_fence;
use super::ffi::{
    AXUIElementGetAttributeValueCount, CGEventCreateScrollWheelEvent2, CGEventSetFlags, CGEventSetIntegerValueField,
    CGEventSetLocation, CGPoint, COMPUTAH_SYNTHETIC_EVENT_MAGIC, CfRef, K_AX_ERROR_INVALID_UI_ELEMENT,
    K_AX_ERROR_SUCCESS, K_CG_EVENT_LEFT_MOUSE_DOWN, K_CG_EVENT_LEFT_MOUSE_DRAGGED, K_CG_EVENT_LEFT_MOUSE_UP,
    K_CG_EVENT_MOUSE_MOVED, K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, K_CG_EVENT_SOURCE_USER_DATA, K_CG_MOUSE_BUTTON_LEFT,
    K_CG_SCROLL_EVENT_UNIT_PIXEL,
};
use super::focus::MakeKeyState;
use super::input::{
    MouseTarget, PressedButton, background_scope, create_synthetic_event_source, next_mouse_event_number,
    post_single_background_click, stamp_background_routing,
};
use super::verify::{ensure_foreground_mouse_target, is_foreground_mouse_target_clear};

const DRAG_POST_PRESS_SETTLE: Duration = Duration::from_millis(40);
const DRAG_BREAKOUT_SETTLE: Duration = Duration::from_millis(35);
const DRAG_PRE_RELEASE_PAUSE: Duration = Duration::from_millis(45);
const DRAG_NATIVE_CONFIRM_PAUSE: Duration = Duration::from_millis(30);
const DRAG_POST_RELEASE_BG_SETTLE_MAX: Duration = Duration::from_millis(300);
const DRAG_POST_RELEASE_BG_TICK: Duration = Duration::from_millis(10);
const DRAG_READBACK_SETTLE_MAX: Duration = Duration::from_millis(280);
const DRAG_READBACK_POLL: Duration = Duration::from_millis(15);
const DRAG_MOVE_CONFIRM_MIN_PT: f64 = 4.0;
const DRAG_HYSTERESIS_BREAKOUT_PT: f64 = 6.0;
const DRAG_IMAGE_LAYER: i32 = 500;
const DRAG_SURFACE_STEPS: u32 = 12;
const DRAG_TRACE_STEP_PT: f64 = 12.0;
const DRAG_PAST_PT: f64 = 6.0;
const DRAG_SURFACE_STEP: Duration = Duration::from_millis(9);
const DRAG_OVERSHOOT_DWELL: Duration = Duration::from_millis(20);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct DragMotionReport {
    saw_native_drag: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct DragReadback {
    pub(super) mode: DeliveryMode,
    pub(super) interrupted: Option<String>,
    pub(super) session_still_active: bool,
    pub(super) saw_native_drag: bool,
    pub(super) had_element_before: bool,
    /// The drag was inside a web page or a drawing area: shapes, sliders and maps move, not the element itself.
    pub(super) on_surface: bool,
    pub(super) element_removed: bool,
    /// It is somewhere else, or holds another value.
    pub(super) element_moved: bool,
}

/// Classify a completed or interrupted drag strictly: an unconfirmed drag never returns
/// `Unverifiable { delivery_uncertain: false }`, so the host app never treats it as success.
#[must_use]
pub(super) fn classify_drag_outcome(rb: DragReadback) -> ActionEffect {
    if let Some(why) = rb.interrupted {
        return ActionEffect::Unverifiable {
            reason: format!("drag interrupted after mouse-down ({why}); verify the app before retrying"),
            delivery_uncertain: true,
        };
    }
    if rb.session_still_active {
        return ActionEffect::Unverifiable {
            reason: "native drag session remained active at release; verify the app before retrying".to_string(),
            delivery_uncertain: true,
        };
    }
    if rb.element_removed {
        return ActionEffect::confirmed(ReadbackEvidence::TreeMutated {
            changed_nodes: 0,
            added_nodes: 0,
            removed_nodes: 1,
        });
    }
    if rb.element_moved {
        return ActionEffect::confirmed(ReadbackEvidence::TreeMutated {
            changed_nodes: 1,
            added_nodes: 0,
            removed_nodes: 0,
        });
    }
    if rb.on_surface && !rb.saw_native_drag {
        // It was delivered. Calling it refused made the host drag again, over the shape it had just drawn.
        return ActionEffect::unverifiable("drag sent; observe again to see what it did");
    }
    if rb.had_element_before {
        if rb.mode == DeliveryMode::Background && !rb.saw_native_drag {
            return ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                "background drag did not start a drag session or move the source element; retry in foreground",
            );
        }
        return ActionEffect::suspected_noop(
            "drag completed but the source element did not move or change; the drop may have been rejected",
        );
    }
    ActionEffect::Unverifiable {
        reason: "drag events posted, but the driver could not confirm the drop; re-read the app before retrying"
            .to_string(),
        delivery_uncertain: true,
    }
}

fn ax_children_count(el: &CfRef) -> Option<isize> {
    let attr = cf_string("AXChildren")?;
    let mut count: isize = 0;
    // SAFETY: `el` and `attr` are live CF objects; `count` is writable stack memory.
    let rc = unsafe { AXUIElementGetAttributeValueCount(el.as_ptr(), attr.as_ptr(), &mut count) };
    (rc == K_AX_ERROR_SUCCESS).then_some(count)
}

/// Locate the nearest enclosing list/table/outline container (up to 4 parent hops) and its
/// `AXChildren` count. Some AppKit views (notably Finder's icon view) keep a removed item's
/// detached `AXImage` handle alive with stale bounds, while its parent `AXList` drops the child
/// count immediately after a drop lands.
fn enclosing_container_child_count(el: &CfRef) -> Option<(CfRef, isize)> {
    let deadline = Instant::now() + Duration::from_millis(60);
    let mut cur = el.clone();
    for _ in 0..4 {
        let Ok(Some(parent)) = copy_ax_parent(cur.as_ptr(), deadline) else {
            break;
        };
        let role = copy_ax_string(parent.as_ptr(), "AXRole");
        if matches!(role.as_deref(), Some("AXList" | "AXOutline" | "AXTable" | "AXGrid")) {
            let count = ax_children_count(&parent)?;
            return Some((parent, count));
        }
        if matches!(role.as_deref(), Some("AXWindow" | "AXScrollArea" | "AXApplication")) {
            break;
        }
        cur = parent;
    }
    None
}

fn target_has_drag_image(target: &MouseTarget) -> bool {
    u32::try_from(target.window_id).ok().is_some_and(|wid| {
        query_above_window_records_for_pid(wid, target.pid).iter().any(|w| w.layer == DRAG_IMAGE_LAYER)
    })
}

/// True when another app's layer-0 window above `target.window_id` covers `point`. Native
/// drag-and-drop resolves the drop by screen position, so such a window would receive the drop.
fn drop_point_covered_by_other_app(target: &MouseTarget, point: (f64, f64)) -> bool {
    u32::try_from(target.window_id)
        .ok()
        .is_some_and(|wid| covers_point_from_other_app(&query_above_window_records(wid), target.pid, point))
}

#[must_use]
fn covers_point_from_other_app(above: &[WindowOverlayRecord], target_pid: u32, point: (f64, f64)) -> bool {
    above.iter().any(|w| w.owner_pid != target_pid && w.layer == 0 && w.bounds.contains(point.0, point.1))
}

const SCROLL_MAX_PX_PER_TICK: i32 = 240;
const SCROLL_MAX_TICKS: usize = 16;
const SCROLL_TICK_SETTLE: Duration = Duration::from_millis(2);

/// Pixel delta for one scroll request: `amount` steps of a sixth of the window extent along the
/// scroll axis (clamped to `24..=180 px` per step), so scrolls cover meaningful page distance quickly.
#[must_use]
pub(super) fn scroll_pixel_delta(direction: ScrollDirection, amount: f64, window_w: f64, window_h: f64) -> (i32, i32) {
    let vertical = matches!(direction, ScrollDirection::Up | ScrollDirection::Down);
    let extent = if vertical { window_h } else { window_w };
    let step = (extent / 6.0).clamp(24.0, 180.0);
    let px = (amount.clamp(0.1, 50.0) * step).round() as i32;
    match direction {
        ScrollDirection::Up => (px, 0),
        ScrollDirection::Down => (-px, 0),
        ScrollDirection::Left => (0, px),
        ScrollDirection::Right => (0, -px),
    }
}

/// Split a large pixel scroll delta into bounded ticks (`<= 240 px`, `<= 16` ticks) so toolkits
/// that clamp or drop huge single-event wheel deltas (LibreOffice VCL, GTK3, Qt) scroll reliably.
#[must_use]
pub(super) fn scroll_pixel_chunks(w1: i32, w2: i32) -> Vec<(i32, i32)> {
    let mag = w1.abs().max(w2.abs());
    if mag <= SCROLL_MAX_PX_PER_TICK {
        return vec![(w1, w2)];
    }
    let ticks = ((mag + SCROLL_MAX_PX_PER_TICK - 1) / SCROLL_MAX_PX_PER_TICK).clamp(1, SCROLL_MAX_TICKS as i32);
    let mut out = Vec::with_capacity(ticks as usize);
    let mut rem1 = w1;
    let mut rem2 = w2;
    for i in 0..ticks {
        let left = ticks - i;
        let step1 = rem1 / left;
        let step2 = rem2 / left;
        out.push((step1, step2));
        rem1 -= step1;
        rem2 -= step2;
    }
    out
}

fn build_scroll_event(pt: (f64, f64), w1: i32, w2: i32) -> Result<CfRef, ActionEffect> {
    // SAFETY: Allocates a pixel-unit scroll wheel CGEvent from an isolated synthetic source and
    // unconditionally stamps zero modifier flags so physical keys cannot turn scroll into zoom.
    unsafe {
        let src = create_synthetic_event_source()
            .ok_or_else(|| ActionEffect::refused(RefusalCode::PermissionDenied, "CGEventSourceCreate failed"))?;
        let ev = CfRef::from_owned(
            CGEventCreateScrollWheelEvent2(src.as_mut_ptr(), K_CG_SCROLL_EVENT_UNIT_PIXEL, 2, w1, w2, 0).cast_const(),
        )
        .ok_or_else(|| ActionEffect::refused(RefusalCode::InvalidAction, "CGEventCreateScrollWheelEvent2 failed"))?;
        CGEventSetFlags(ev.as_mut_ptr(), 0);
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, i64::from(std::process::id()));
        CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_USER_DATA, COMPUTAH_SYNTHETIC_EVENT_MAGIC);
        CGEventSetLocation(ev.as_mut_ptr(), CGPoint { x: pt.0, y: pt.1 });
        Ok(ev)
    }
}

fn finish_scroll_interruption(sent: usize, total: usize, stopped: ActionEffect) -> ActionEffect {
    if sent == 0 {
        return stopped;
    }
    let why = match stopped {
        ActionEffect::Refused { reason, .. } => reason,
        other => format!("{other:?}"),
    };
    ActionEffect::partial(
        u32::try_from(sent).unwrap_or(u32::MAX),
        format!("delivered {sent} of {total} scroll chunks before stopping: {why}"),
    )
}

pub(super) fn post_scroll_event(
    target: &MouseTarget,
    pt: (f64, f64),
    direction: ScrollDirection,
    amount: f64,
) -> ActionEffect {
    if target.mode == DeliveryMode::Background && optional_spis().cg_event_set_window_location.is_none() {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "background scroll routing SPI unavailable; refusing silent focus steal",
        );
    }
    if let Err(eff) = check_live_point_target(target.pid, target.window_id, pt, target.mode) {
        return eff;
    }
    let _scope = match background_scope(target.mode, target.pid, target.window_id, false) {
        Ok(scope) => scope,
        Err(eff) => return eff,
    };

    // Prime pointer to scroll point + 4 ms settle so background scroll views target the point accurately.
    // In Foreground mode, `target.post` also verifies and raises the target via `ensure_foreground_mouse_target`.
    if let Err(eff) = target.post(K_CG_EVENT_MOUSE_MOVED, K_CG_MOUSE_BUTTON_LEFT, pt, 0, None) {
        return eff;
    }
    thread::sleep(Duration::from_millis(4));

    let (w1, w2) = scroll_pixel_delta(direction, amount, target.win_bounds.width, target.win_bounds.height);
    let chunks = scroll_pixel_chunks(w1, w2);
    let total = chunks.len();
    for (idx, (cw1, cw2)) in chunks.iter().copied().enumerate() {
        let ev = match build_scroll_event(pt, cw1, cw2) {
            Ok(ev) => ev,
            Err(eff) => return finish_scroll_interruption(idx, total, eff),
        };
        if target.mode == DeliveryMode::Background {
            stamp_background_routing(&ev, target.window_id, target.win_bounds, pt);
        } else if idx > 0 && super::cf_helpers::frontmost_application_pid() != Some(target.pid) {
            return finish_scroll_interruption(
                idx,
                total,
                ActionEffect::refused(
                    RefusalCode::CoveredTarget,
                    format!("leased app pid {} lost frontmost mid-scroll; stopping scroll", target.pid),
                ),
            );
        }
        if let Err(eff) = check_fence() {
            return finish_scroll_interruption(idx, total, eff);
        }
        if let Err(eff) = target.post_raw(&ev) {
            return finish_scroll_interruption(idx, total, eff);
        }
        if idx + 1 < total {
            thread::sleep(SCROLL_TICK_SETTLE);
        }
    }
    ActionEffect::unverifiable("scroll wheel event delivered")
}

/// Background drag breaks out near the source (so AppKit/Finder initiates a native drag session)
/// then targets the destination directly. Foreground drag follows a smooth path. A revoked fence
/// stops the steps; only the button release is still sent.
pub(super) fn perform_drag(
    target: &MouseTarget,
    from: (f64, f64),
    via: &[(f64, f64)],
    to: (f64, f64),
    make_key: &MakeKeyState,
) -> ActionEffect {
    if target.mode == DeliveryMode::Background && optional_spis().cg_event_set_window_location.is_none() {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "background drag requires CGEventSetWindowLocation SPI",
        );
    }
    let from_hit = match check_live_point_target_hit(target.pid, target.window_id, from, target.mode) {
        Ok(hit) => hit,
        Err(eff) => return eff,
    };
    if let Err(eff) = check_live_point_target(target.pid, target.window_id, to, target.mode) {
        return eff;
    }
    for &wp in via {
        if let Err(eff) = check_live_point_target(target.pid, target.window_id, wp, target.mode) {
            return eff;
        }
    }
    let watch_native_drag = target.mode == DeliveryMode::Background;
    if watch_native_drag && drop_point_covered_by_other_app(target, to) {
        return ActionEffect::refused(
            RefusalCode::CoveredTarget,
            "drop point is covered by another window; native drag-and-drop resolves drops on screen — use \
             foreground() or move the window",
        );
    }
    if watch_native_drag && target_has_drag_image(target) {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "the target already has an active native drag",
        );
    }
    if !watch_native_drag {
        if let Err(eff) = ensure_foreground_mouse_target(target.pid, target.window_id, from) {
            return eff;
        }
        for &wp in via {
            if let Err(eff) = ensure_foreground_mouse_target(target.pid, target.window_id, wp) {
                return eff;
            }
        }
        if let Err(eff) = ensure_foreground_mouse_target(target.pid, target.window_id, to) {
            return eff;
        }
    }

    let draws =
        !via.is_empty() || from_hit.as_ref().is_some_and(|(_, role)| matches!(role.as_str(), "AXCanvas" | "AXImage"));
    let mut overshoot = None;
    if !draws
        && let Some(past) = just_past(from, to, target.win_bounds)
            .map(|p| super::input::avoid_display_hot_corner(p, target.win_bounds, target.mode))
            .filter(|&p| (p.0 - to.0).hypot(p.1 - to.1) >= 1.0)
    {
        if let Err(eff) = check_fence() {
            return eff;
        }
        match check_live_point_target(target.pid, target.window_id, past, target.mode) {
            Ok(()) => {
                let clear = if watch_native_drag {
                    !drop_point_covered_by_other_app(target, past)
                } else {
                    is_foreground_mouse_target_clear(target.pid, target.window_id, past)
                };
                if clear {
                    overshoot = Some(past);
                }
            }
            Err(eff) if eff.refusal_code() == Some(RefusalCode::LeaseRevoked) => return eff,
            Err(_) => {}
        }
    }

    let tracked_el = from_hit
        .as_ref()
        .filter(|(_, role)| !matches!(role.as_str(), "AXWindow" | "AXApplication" | "AXWebArea" | "AXScrollArea"))
        .map(|(el, _)| el);
    let on_surface = from_hit.as_ref().is_some_and(|(el, role)| {
        matches!(role.as_str(), "AXWebArea" | "AXCanvas" | "AXLayoutArea" | "AXSlider" | "AXValueIndicator")
            || super::ax_actions::web_area(el.as_ptr()).ok().flatten().is_some()
    });
    let before_bounds = tracked_el.and_then(|el| read_element_bounds(el.as_ptr()));
    let before_title = tracked_el.and_then(|el| copy_ax_string(el.as_ptr(), "AXTitle"));
    let before_val = tracked_el.and_then(|el| copy_ax_string(el.as_ptr(), "AXValue"));
    let before_container = tracked_el.and_then(enclosing_container_child_count);
    let had_element_before =
        before_bounds.is_some() || before_title.is_some() || before_val.is_some() || before_container.is_some();

    let scope = match background_scope(target.mode, target.pid, target.window_id, true) {
        Ok(scope) => scope,
        Err(eff) => return eff,
    };
    if watch_native_drag
        && let Err(eff) =
            make_key.make_key_window(target.pid, target.window_id, target.win_bounds, true, |act_pt, btn, count| {
                post_single_background_click(target.pid, target.window_id, target.win_bounds, act_pt, btn, count)
            })
    {
        return eff;
    }
    let left = K_CG_MOUSE_BUTTON_LEFT;
    if let Err(eff) = target.post(K_CG_EVENT_MOUSE_MOVED, left, from, 0, None) {
        return eff;
    }
    thread::sleep(Duration::from_millis(12));

    let ev_num = next_mouse_event_number();
    if let Err(eff) = target.post(K_CG_EVENT_LEFT_MOUSE_DOWN, left, from, 1, Some(ev_num)) {
        return eff;
    }
    let mut pressed = PressedButton::new(target, K_CG_EVENT_LEFT_MOUSE_UP, left, ev_num, from);
    if target.mode == DeliveryMode::Background {
        super::focus_tap::wait_for_press(target.pid, ev_num);
    }
    thread::sleep(DRAG_POST_PRESS_SETTLE);
    let mut motion_err = trace_through(target, &mut pressed, via, ev_num).err().map(|e| format!("{e:?}"));

    let mut saw_native_drag = false;
    if motion_err.is_none() {
        let motion = if watch_native_drag {
            background_drag_motion(target, &mut pressed, overshoot, to, ev_num, on_surface)
        } else {
            foreground_drag_motion(target, &mut pressed, overshoot, to, ev_num)
        };
        match motion {
            Ok(m) => saw_native_drag |= m.saw_native_drag,
            Err(e) => motion_err = Some(format!("{e:?}")),
        }
    }

    saw_native_drag |= target_has_drag_image(target);
    // A revoked or failed motion still releases the button, without reactivating the window.
    let release_err = pressed.release(1).err().map(|e| format!("{e:?}"));
    if let Some(interrupted) = motion_err.or(release_err) {
        return classify_drag_outcome(DragReadback {
            mode: target.mode,
            interrupted: Some(interrupted),
            session_still_active: false,
            saw_native_drag,
            had_element_before,
            on_surface,
            element_removed: false,
            element_moved: false,
        });
    }
    if watch_native_drag || saw_native_drag {
        // Keep the focus guard alive after mouse-up until AppKit's drag-session teardown is done:
        // the drag image is gone and WindowServer has handed key focus back to the user's app.
        let deadline = Instant::now() + DRAG_POST_RELEASE_BG_SETTLE_MAX;
        while check_fence().is_ok() && Instant::now() < deadline {
            thread::sleep(DRAG_POST_RELEASE_BG_TICK);
            let user_focus_pending = scope.as_ref().is_some_and(super::focus::BackgroundFocusScope::user_focus_pending);
            if !user_focus_pending && !target_has_drag_image(target) {
                break;
            }
        }
    }
    let session_still_active = target_has_drag_image(target);
    let mut element_removed = false;
    let mut element_moved = false;

    if !session_still_active
        && had_element_before
        && let Some(el) = tracked_el
    {
        let deadline = Instant::now() + DRAG_READBACK_SETTLE_MAX;
        loop {
            if let Some((ref container, before_count)) = before_container
                && let Some(after_count) = ax_children_count(container)
                && after_count != before_count
            {
                if after_count < before_count {
                    element_removed = true;
                } else {
                    element_moved = true;
                }
                break;
            }
            if ax_element_pid_checked(el.as_ptr()) == Err(K_AX_ERROR_INVALID_UI_ELEMENT) {
                element_removed = true;
                break;
            }
            if let Some(b0) = before_bounds {
                match read_element_bounds(el.as_ptr()) {
                    None => {
                        element_removed = true;
                        break;
                    }
                    Some(b1) => {
                        let c0 = b0.center();
                        let c1 = b1.center();
                        if (c1.0 - c0.0).hypot(c1.1 - c0.1) >= DRAG_MOVE_CONFIRM_MIN_PT {
                            element_moved = true;
                            break;
                        }
                    }
                }
            }
            if before_title.is_some() && copy_ax_string(el.as_ptr(), "AXTitle") != before_title {
                element_removed = true;
                break;
            }
            if before_val.is_some() {
                let after_val = copy_ax_string(el.as_ptr(), "AXValue");
                if after_val != before_val {
                    if after_val.is_some() {
                        element_moved = true;
                    } else {
                        element_removed = true;
                    }
                    break;
                }
            }
            if Instant::now() >= deadline || check_fence().is_err() {
                break;
            }
            thread::sleep(DRAG_READBACK_POLL);
        }
    }

    classify_drag_outcome(DragReadback {
        mode: target.mode,
        interrupted: None,
        session_still_active,
        saw_native_drag,
        had_element_before,
        on_surface,
        element_removed,
        element_moved,
    })
}

fn move_drag(
    target: &MouseTarget,
    pressed: &mut PressedButton<'_>,
    point: (f64, f64),
    event_number: i64,
) -> Result<(), ActionEffect> {
    let delta = ((point.0 - pressed.at.0).round() as i64, (point.1 - pressed.at.1).round() as i64);
    target.post_with_delta(
        K_CG_EVENT_LEFT_MOUSE_DRAGGED,
        K_CG_MOUSE_BUTTON_LEFT,
        point,
        0,
        Some(event_number),
        Some(delta),
    )?;
    pressed.at = point;
    Ok(())
}

#[cfg(not(test))]
fn drag_sleep(dur: Duration) {
    thread::sleep(dur);
}

#[cfg(test)]
fn drag_sleep(_dur: Duration) {}

/// Follows a drawn line at a hand's pace: close points, so a curve stays a curve in apps that read the pointer once a frame.
fn trace_through(
    target: &MouseTarget,
    pressed: &mut PressedButton<'_>,
    via: &[(f64, f64)],
    event_number: i64,
) -> Result<(), ActionEffect> {
    for &stop in via {
        let from = pressed.at;
        let steps = ((stop.0 - from.0).hypot(stop.1 - from.1) / DRAG_TRACE_STEP_PT).ceil().clamp(1.0, 60.0);
        for i in 1..=steps as u32 {
            let s = f64::from(i) / steps;
            let point = (from.0 + (stop.0 - from.0) * s, from.1 + (stop.1 - from.1) * s);
            move_drag(target, pressed, point, event_number)?;
            drag_sleep(DRAG_SURFACE_STEP);
        }
    }
    Ok(())
}

/// Lists that make room for what is dragged count it only once it is past the middle of its place. A hand goes a
/// little too far and comes back; stopping dead on the middle would drop it where it was.
fn just_past(from: (f64, f64), to: (f64, f64), bounds: Rect) -> Option<(f64, f64)> {
    let (dx, dy) = (to.0 - from.0, to.1 - from.1);
    let far = dx.hypot(dy);
    (far >= DRAG_PAST_PT * 4.0)
        .then_some((to.0 + dx / far * DRAG_PAST_PT, to.1 + dy / far * DRAG_PAST_PT))
        .and_then(|past| bounds.contained_point(past))
}

fn finish_drag_motion(
    target: &MouseTarget,
    pressed: &mut PressedButton<'_>,
    destination: (f64, f64),
    event_number: i64,
    mut saw_native_drag: bool,
) -> Result<DragMotionReport, ActionEffect> {
    drag_sleep(DRAG_PRE_RELEASE_PAUSE);
    let active_after_move = target_has_drag_image(target);
    saw_native_drag |= active_after_move;
    if active_after_move {
        // Send one confirmation drag at `destination` while the native session is active so the
        // drop target highlights cleanly before `LEFT_MOUSE_UP` finishes the drop.
        move_drag(target, pressed, destination, event_number)?;
        drag_sleep(DRAG_NATIVE_CONFIRM_PAUSE);
    }
    Ok(DragMotionReport { saw_native_drag })
}

fn drag_breakout(
    target: &MouseTarget,
    pressed: &mut PressedButton<'_>,
    destination: (f64, f64),
    event_number: i64,
) -> Result<(f64, bool), ActionEffect> {
    let from = pressed.at;
    let (dx, dy) = (destination.0 - from.0, destination.1 - from.1);
    let dist = dx.hypot(dy);
    let mut saw_native_drag = false;
    // AppKit views (including Finder) require a small breakout drag near `from` to initiate
    // `NSDraggingSession`; staying within `DRAG_HYSTERESIS_BREAKOUT_PT` keeps breakout on the source item.
    if dist >= DRAG_HYSTERESIS_BREAKOUT_PT + 2.0 {
        let ratio = DRAG_HYSTERESIS_BREAKOUT_PT / dist;
        move_drag(target, pressed, (from.0 + dx * ratio, from.1 + dy * ratio), event_number)?;
        drag_sleep(DRAG_BREAKOUT_SETTLE);
        saw_native_drag |= target_has_drag_image(target);
    }
    Ok((dist, saw_native_drag))
}

fn background_drag_motion(
    target: &MouseTarget,
    pressed: &mut PressedButton<'_>,
    overshoot: Option<(f64, f64)>,
    destination: (f64, f64),
    event_number: i64,
    on_surface: bool,
) -> Result<DragMotionReport, ActionEffect> {
    let primary = overshoot.unwrap_or(destination);
    let (_, saw_native_drag) = drag_breakout(target, pressed, primary, event_number)?;
    if on_surface && !saw_native_drag {
        // Pens and sliders follow the way there, and pages often read the pointer only once a frame.
        let start = pressed.at;
        for i in 1..DRAG_SURFACE_STEPS {
            let s = smootherstep(f64::from(i) / f64::from(DRAG_SURFACE_STEPS));
            let point = (start.0 + (primary.0 - start.0) * s, start.1 + (primary.1 - start.1) * s);
            move_drag(target, pressed, point, event_number)?;
            drag_sleep(DRAG_SURFACE_STEP);
        }
    }
    move_drag(target, pressed, primary, event_number)?;
    if overshoot.is_some() {
        drag_sleep(DRAG_OVERSHOOT_DWELL);
        move_drag(target, pressed, destination, event_number)?;
    }
    finish_drag_motion(target, pressed, destination, event_number, saw_native_drag)
}

fn foreground_drag_motion(
    target: &MouseTarget,
    pressed: &mut PressedButton<'_>,
    overshoot: Option<(f64, f64)>,
    destination: (f64, f64),
    event_number: i64,
) -> Result<DragMotionReport, ActionEffect> {
    let primary = overshoot.unwrap_or(destination);
    let (dist, saw_native_drag) = drag_breakout(target, pressed, primary, event_number)?;
    let duration_secs = drag_duration_secs(dist);
    let steps = ((duration_secs * 120.0).round() as usize).clamp(6, 24);
    let step_delay = Duration::from_secs_f64((duration_secs / steps as f64).min(0.012));
    let start = pressed.at;
    for i in 1..=steps {
        let s = smootherstep(i as f64 / steps as f64);
        let point = (start.0 + (primary.0 - start.0) * s, start.1 + (primary.1 - start.1) * s);
        move_drag(target, pressed, point, event_number)?;
        drag_sleep(step_delay);
    }
    if overshoot.is_some() {
        drag_sleep(DRAG_OVERSHOOT_DWELL);
        move_drag(target, pressed, destination, event_number)?;
        drag_sleep(step_delay);
    }
    finish_drag_motion(target, pressed, destination, event_number, saw_native_drag)
}

#[cfg(test)]
mod tests {
    use super::super::fence::FenceScope;
    use super::super::input::take_native_post_locations;

    use super::{
        K_CG_EVENT_LEFT_MOUSE_UP, K_CG_MOUSE_BUTTON_LEFT, MouseTarget, PressedButton, background_drag_motion,
        just_past, trace_through,
    };
    use crate::driver::RevocationFence;
    use crate::protocol::{DeliveryMode, Rect};

    #[test]
    fn scroll_events_explicitly_stamp_zero_modifier_flags() -> Result<(), String> {
        use super::super::ffi::CGEventGetFlags;
        use super::build_scroll_event;

        let ev = build_scroll_event((50.0, 60.0), -24, 0).map_err(|e| format!("{e:?}"))?;
        // SAFETY: `ev` is a live owned CGEventRef.
        assert_eq!(unsafe { CGEventGetFlags(ev.as_mut_ptr()) }, 0);
        Ok(())
    }

    #[test]
    fn a_drag_goes_a_touch_too_far_inside_the_window_and_only_when_it_goes_somewhere() {
        let window = Rect { x: 0.0, y: 0.0, width: 400.0, height: 300.0 };
        assert_eq!(just_past((200.0, 50.0), (100.0, 50.0), window), Some((94.0, 50.0)));
        assert_eq!(just_past((200.0, 50.0), (198.0, 50.0), window), None, "a nudge stays a nudge");
        assert_eq!(just_past((200.0, 50.0), (2.0, 50.0), window), None, "never out of the window");
    }

    #[test]
    fn a_curve_passes_through_every_point_in_small_steps() {
        let fence = RevocationFence::new();
        let _scope = FenceScope::install(&fence);
        let target = MouseTarget {
            pid: 0x7fff_fff0,
            window_id: 0,
            win_bounds: Rect { x: 0.0, y: 0.0, width: 400.0, height: 300.0 },
            mode: DeliveryMode::Background,
            flags: 0,
        };
        let mut pressed =
            PressedButton::new(&target, K_CG_EVENT_LEFT_MOUSE_UP, K_CG_MOUSE_BUTTON_LEFT, 1, (50.0, 50.0));
        let stops = [(80.0, 50.0), (80.0, 90.0)];
        take_native_post_locations();
        assert!(trace_through(&target, &mut pressed, &stops, 1).is_ok());
        let posted = take_native_post_locations();
        assert!(stops.iter().all(|stop| posted.contains(stop)), "{posted:?}");
        let mut at = (50.0, 50.0);
        for point in posted {
            assert!((point.0 - at.0).hypot(point.1 - at.1) <= super::DRAG_TRACE_STEP_PT, "{at:?} to {point:?}");
            at = point;
        }
    }

    #[test]
    fn background_drag_breaks_out_near_source_then_targets_destination_directly() {
        let fence = RevocationFence::new();
        let _scope = FenceScope::install(&fence);
        let target = MouseTarget {
            pid: 0x7fff_fff0,
            window_id: 0,
            win_bounds: Rect { x: 100.0, y: 40.0, width: 400.0, height: 300.0 },
            mode: DeliveryMode::Background,
            flags: 0,
        };
        drop(take_native_post_locations());
        let from = (115.0, 55.0);
        let mut pressed = PressedButton::new(&target, K_CG_EVENT_LEFT_MOUSE_UP, K_CG_MOUSE_BUTTON_LEFT, 7, from);
        let endpoint = (280.0, 172.0);
        let res = background_drag_motion(&target, &mut pressed, None, endpoint, 7, false);
        assert!(res.is_ok(), "background_drag_motion failed: {res:?}");
        let locs = take_native_post_locations();
        assert_eq!(locs.len(), 2, "expected breakout move near source then direct move to destination, got {locs:?}");
        let breakout_dist = (locs[0].0 - from.0).hypot(locs[0].1 - from.1);
        assert!(
            (breakout_dist - super::DRAG_HYSTERESIS_BREAKOUT_PT).abs() < 0.5,
            "first drag move must stay within breakout hysteresis near source (got {breakout_dist:.2} pt)"
        );
        assert_eq!(locs[1], endpoint, "second drag move must jump directly to destination");
        fence.revoke();
        drop(pressed);
        assert_eq!(take_native_post_locations(), vec![endpoint]);
    }

    #[test]
    fn unconfirmed_or_failed_drag_is_never_reported_as_accepted_success() {
        use super::{DragReadback, classify_drag_outcome};
        use crate::receipt::{ActionEffect, RefusalCode};

        let is_app_accepted = |eff: &ActionEffect| {
            matches!(eff, ActionEffect::Confirmed { .. } | ActionEffect::Unverifiable { delivery_uncertain: false, .. })
        };

        let base = DragReadback {
            mode: DeliveryMode::Background,
            interrupted: None,
            session_still_active: false,
            saw_native_drag: false,
            had_element_before: false,
            on_surface: false,
            element_removed: false,
            element_moved: false,
        };

        // No element readback -> delivery_uncertain: true (never accepted as success).
        let unconfirmed = classify_drag_outcome(base.clone());
        assert!(!is_app_accepted(&unconfirmed), "unconfirmed drag must not be accepted: {unconfirmed:?}");
        assert!(matches!(unconfirmed, ActionEffect::Unverifiable { delivery_uncertain: true, .. }));

        // Interrupted after mouse-down -> delivery_uncertain: true.
        let interrupted =
            classify_drag_outcome(DragReadback { interrupted: Some("covered_target".into()), ..base.clone() });
        assert!(!is_app_accepted(&interrupted));
        assert!(matches!(interrupted, ActionEffect::Unverifiable { delivery_uncertain: true, .. }));

        // Active drag session at release -> delivery_uncertain: true.
        let stuck = classify_drag_outcome(DragReadback { session_still_active: true, ..base.clone() });
        assert!(!is_app_accepted(&stuck));
        assert!(matches!(stuck, ActionEffect::Unverifiable { delivery_uncertain: true, .. }));

        // Background element drag that neither started a native drag nor changed the element -> BackgroundUnavailable.
        let bg_noop = classify_drag_outcome(DragReadback { had_element_before: true, ..base.clone() });
        assert_eq!(bg_noop.refusal_code(), Some(RefusalCode::BackgroundUnavailable));

        // On a canvas or in a page nothing "moves", and a second drag would undo the first: never refused.
        for mode in [DeliveryMode::Background, DeliveryMode::Foreground] {
            let drawn = classify_drag_outcome(DragReadback {
                mode,
                had_element_before: true,
                on_surface: true,
                ..base.clone()
            });
            assert!(drawn.refusal_code().is_none(), "{drawn:?}");
        }

        // Native drag ran but source element stayed put (rejected drop / bounce-back) -> SuspectedNoop.
        let bounced =
            classify_drag_outcome(DragReadback { had_element_before: true, saw_native_drag: true, ..base.clone() });
        assert!(matches!(bounced, ActionEffect::SuspectedNoop { .. }));
        assert!(!is_app_accepted(&bounced));

        // Source element removed (e.g. file dropped into Inbox) -> Confirmed.
        let moved_into_folder = classify_drag_outcome(DragReadback {
            had_element_before: true,
            saw_native_drag: true,
            element_removed: true,
            ..base.clone()
        });
        assert!(moved_into_folder.is_confirmed());

        // Source element moved >= 4 pt -> Confirmed.
        let relocated = classify_drag_outcome(DragReadback { had_element_before: true, element_moved: true, ..base });
        assert!(relocated.is_confirmed());
    }

    #[test]
    fn drop_point_cover_check_ignores_own_and_non_standard_windows() {
        use super::{WindowOverlayRecord, covers_point_from_other_app};
        let rec = |owner_pid: u32, layer: i32| WindowOverlayRecord {
            window_id: 9,
            owner_pid,
            layer,
            bounds: Rect { x: 100.0, y: 100.0, width: 200.0, height: 200.0 },
        };
        assert!(covers_point_from_other_app(&[rec(2, 0)], 1, (150.0, 150.0)));
        assert!(!covers_point_from_other_app(&[rec(2, 0)], 1, (50.0, 150.0)));
        assert!(!covers_point_from_other_app(&[rec(1, 0)], 1, (150.0, 150.0)));
        assert!(!covers_point_from_other_app(&[rec(2, 25), rec(2, 500)], 1, (150.0, 150.0)));
        assert!(!covers_point_from_other_app(&[], 1, (150.0, 150.0)));
    }

    #[test]
    fn scroll_pixel_chunks_splits_large_deltas_without_losing_magnitude() {
        use super::scroll_pixel_chunks;

        assert_eq!(scroll_pixel_chunks(0, -180), vec![(0, -180)]);
        let right = scroll_pixel_chunks(0, -1770);
        assert!(right.len() > 1 && right.len() <= 16);
        assert_eq!(right.iter().map(|&(_, x)| x).sum::<i32>(), -1770);
        assert!(right.iter().all(|&(y, x)| y == 0 && x < 0 && x.abs() <= 240));

        let huge = scroll_pixel_chunks(0, -5000);
        assert_eq!(huge.len(), 16);
        assert_eq!(huge.iter().map(|&(_, x)| x).sum::<i32>(), -5000);
    }

    #[test]
    fn scroll_pixel_delta_covers_meaningful_viewport_distance() {
        use super::scroll_pixel_delta;
        use crate::protocol::ScrollDirection;

        // 900 px tall window -> 150 px/step -> amount 4.5 scrolls ~675 px (~3/4 page) in one call.
        assert_eq!(scroll_pixel_delta(ScrollDirection::Down, 4.5, 1440.0, 900.0), (-675, 0));
        assert_eq!(scroll_pixel_delta(ScrollDirection::Up, 2.0, 1440.0, 900.0), (300, 0));
    }

    #[test]
    fn scroll_interruption_returns_partial_after_first_chunk_and_refused_before() {
        use super::finish_scroll_interruption;
        use crate::receipt::{ActionEffect, RefusalCode};

        let refused = ActionEffect::refused(RefusalCode::LeaseRevoked, "revoked");
        assert_eq!(finish_scroll_interruption(0, 4, refused.clone()).refusal_code(), Some(RefusalCode::LeaseRevoked));
        assert!(matches!(
            finish_scroll_interruption(2, 4, refused),
            ActionEffect::Partial { delivered_count, .. } if delivered_count.get() == 2
        ));
    }
}
