//! Pure decisions the macOS driver makes, kept apart from the system calls that gather their inputs.

use crate::protocol::Rect;

/// Whether a person's own input should stop the current action.
///
/// Only yields when human HID input is active AND either foreground mode is held, the leased app
/// is frontmost, or the pointer is inside and directly over the leased window. Typing or clicking
/// in an unrelated app must NOT abort background automation.
#[must_use]
pub fn should_yield_to_human(
    in_foreground: bool,
    leased_pid: u32,
    frontmost_pid: Option<u32>,
    leased_window_bounds: Option<Rect>,
    cursor_point: Option<(f64, f64)>,
    top_window_is_leased: bool,
    hid_active: bool,
) -> bool {
    if !hid_active {
        return false;
    }
    if in_foreground || frontmost_pid == Some(leased_pid) {
        return true;
    }
    if let (Some(bounds), Some((cx, cy))) = (leased_window_bounds, cursor_point)
        && bounds.contains(cx, cy)
        && top_window_is_leased
    {
        return true;
    }
    false
}

/// Compute aspect-ratio-preserving downscale dimensions bounded by `max_side`.
/// Never upscales and never produces zero dimensions.
#[must_use]
pub fn compute_downscale_dimensions(src_w: u32, src_h: u32, max_side: u32) -> (u32, u32) {
    if src_w == 0 || src_h == 0 {
        return (0, 0);
    }
    let limit = max_side.max(1);
    let longest = src_w.max(src_h);
    if longest <= limit {
        return (src_w, src_h);
    }
    let ratio = f64::from(limit) / f64::from(longest);
    let dst_w = ((f64::from(src_w) * ratio).round() as u32).clamp(1, limit);
    let dst_h = ((f64::from(src_h) * ratio).round() as u32).clamp(1, limit);
    (dst_w, dst_h)
}

/// Compute logical-point-per-image-pixel scaling factors for screenshot coordinate mapping.
#[must_use]
pub fn compute_scale_factors(window_bounds: Rect, image_w: u32, image_h: u32) -> (f64, f64) {
    (window_bounds.width / f64::from(image_w.max(1)), window_bounds.height / f64::from(image_h.max(1)))
}

/// Candidate window record inspected above a target window for SkyLight overlay compositing.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct WindowOverlayRecord {
    pub window_id: u32,
    pub owner_pid: u32,
    pub layer: i32,
    pub bounds: Rect,
}

/// Returns true when `(top_pid, top_wid)` is a valid same-PID foreground hit target for
/// `(leased_pid, leased_wid)`: either an exact match, or a same-PID nonzero-layer overlay
/// (popover, floating panel, popup menu, modal overlay) currently stacked above `leased_wid`,
/// or a verified attached sheet ID belonging to `leased_wid`.
///
/// Unrelated layer-0 sibling windows and any foreign-PID window are strictly rejected.
#[must_use]
pub fn is_same_pid_foreground_target(
    leased_pid: u32,
    leased_wid: u64,
    top: Option<(u32, u64)>,
    above_windows: &[WindowOverlayRecord],
    attached_sheet_wids: &[u64],
) -> bool {
    let Some((top_pid, top_wid)) = top else {
        return false;
    };
    if top_pid != leased_pid {
        return false;
    }
    if top_wid == leased_wid {
        return true;
    }
    if attached_sheet_wids.contains(&top_wid) {
        return true;
    }
    above_windows.iter().any(|rec| {
        rec.owner_pid == leased_pid && u64::from(rec.window_id) == top_wid && rec.layer > 0
    })
}

/// Collect window IDs in front-to-back compositing order for SkyLight hardware capture:
/// prepends same-PID overlay windows (`layer > 0`) whose bounds intersect `target_bounds`
/// (menus, popovers, sheets, tooltips — excluding layer-0 windows and other apps),
/// followed by `target_wid` itself.
#[must_use]
pub fn collect_composited_window_ids(
    target_wid: u32,
    target_pid: u32,
    target_bounds: Rect,
    above_windows: &[WindowOverlayRecord],
) -> Vec<u32> {
    let mut ids = Vec::with_capacity(above_windows.len().min(16) + 1);
    for rec in above_windows {
        if rec.window_id != target_wid
            && rec.owner_pid == target_pid
            && rec.layer > 0
            && target_bounds.intersects(&rec.bounds)
        {
            ids.push(rec.window_id);
        }
    }
    ids.push(target_wid);
    ids
}

/// One system event-tap row: `(tap_id, tap_point, tapping_pid, tapped_pid, events_of_interest)`.
pub type EventTapRow = (u32, u32, i32, i32, u64);

/// True when the session-wide tap(s) `self_pid` just created at `tap_point` (rows absent from
/// `before`) exist and every one still holds all `required` event bits, i.e. Quartz did not strip
/// them from the granted mask. Fails closed when no such tap is listed.
#[must_use]
pub fn new_event_tap_grants(
    before: &[u32],
    after: &[EventTapRow],
    self_pid: i32,
    tap_point: u32,
    required: u64,
) -> bool {
    let mut ours = after
        .iter()
        .filter(|&&(id, point, owner, tapped, _)| {
            owner == self_pid && point == tap_point && tapped == 0 && !before.contains(&id)
        })
        .peekable();
    ours.peek().is_some() && ours.all(|&(.., mask)| mask & required == required)
}

/// Ken Perlin's C2-continuous smootherstep easing `6t^5 - 15t^4 + 10t^3` clamped to `[0, 1]`.
#[must_use]
pub fn smootherstep(t: f64) -> f64 {
    let x = t.clamp(0.0, 1.0);
    x * x * x * (x * (x * 6.0 - 15.0) + 10.0)
}

/// Fitts's-law drag duration bounded strictly to `<= 0.20 s` (200 ms).
#[must_use]
pub fn drag_duration_secs(distance_pt: f64) -> f64 {
    let d = distance_pt.max(0.0);
    let w = 24.0;
    let raw = (0.05 + 0.15 * (d / w + 1.0).log2()).clamp(0.18, 1.4);
    let bounded = raw.min(1.1).min(0.35 + d.min(900.0) * 0.00035);
    (bounded * 0.65).clamp(0.05, 0.20)
}

/// Pure decision predicate for occluded native `AXBusyIndicator` filtering.
///
/// Returns `true` (spinner is hidden/occluded and should be ignored) iff the center hit-test
/// landed on a *different* element in the *same* window, and walking the spinner's `AXParent`
/// chain reached the root (`reached_root`) without hitting the hit-tested element or an `AXWebArea`.
#[must_use]
pub fn classify_spinner_occlusion(
    same_element: bool,
    same_window: bool,
    ancestor_roles_and_hit: &[(Option<&str>, bool)],
    reached_root: bool,
) -> bool {
    if same_element || !same_window {
        return false;
    }
    for &(role, is_hit) in ancestor_roles_and_hit {
        if is_hit || role == Some("AXWebArea") {
            return false;
        }
    }
    reached_root
}

/// Returns `true` when an AX window's children match macOS's native window-sharing pill
/// (`children.len() == 1 && child.AXTitle == "WindowSharingSessionButton"`).
#[must_use]
pub fn is_sharing_indicator_children(child_titles: &[Option<&str>]) -> bool {
    matches!(child_titles, [Some("WindowSharingSessionButton")])
}

/// Restore the user's clipboard only if nothing else wrote to it after our promise was installed.
#[must_use]
pub fn clipboard_restore_allowed(installed_change_count: isize, current_change_count: Option<isize>) -> bool {
    current_change_count == Some(installed_change_count)
}
