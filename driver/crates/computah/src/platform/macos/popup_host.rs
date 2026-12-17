//! Map borderless macOS popup windows (such as Chromium/Electron context menus and popovers)
//! whose `CGWindowID` has no matching `AXWindow` back to the host `AXWindow` that owns their
//! accessibility subtree via a bounded `AXParent` ascent.

#![allow(unsafe_code, reason = "isolated macOS Accessibility popup-host hit-test FFI")]

use std::ptr;
use std::time::{Duration, Instant};

use crate::protocol::Rect;

use super::ax::install_system_wide_ax_timeout;
use super::ax_filters::{ax_element_pid, copy_ax_parent, copy_ax_string, read_element_bounds, set_ax_timeout_secs};
use super::capture::find_nonnegative_layer_window_by_id;
use super::cf_helpers::ax_window_id;
use super::ffi::{
    AXUIElementCopyElementAtPosition, AXUIElementCreateApplication, AXUIElementRef, CfRef, K_AX_ERROR_SUCCESS,
};

const MAX_ANCESTORS: usize = 40;
const AX_TIMEOUT_SECS: f32 = 0.1;
pub(super) const PROBE_BUDGET: Duration = Duration::from_millis(300);
const POPUP_ROLES: &[&str] = &["AXMenu", "AXPopover"];
const EDGE_SLACK: f64 = 2.0;
const MIN_COVER: f64 = 0.5;

/// One element along the hit element's `AXParent` chain (hit first).
#[derive(Debug, Clone, PartialEq)]
pub(super) struct AncestorFacts {
    pub role: Option<String>,
    pub frame: Option<Rect>,
    pub window_id: Option<u64>,
}

fn fits_inside(frame: Rect, bounds: Rect) -> bool {
    frame.width.is_finite()
        && frame.height.is_finite()
        && frame.x.is_finite()
        && frame.y.is_finite()
        && frame.width > 0.0
        && frame.height > 0.0
        && frame.x >= bounds.x - EDGE_SLACK
        && frame.y >= bounds.y - EDGE_SLACK
        && frame.x + frame.width <= bounds.x + bounds.width + EDGE_SLACK
        && frame.y + frame.height <= bounds.y + bounds.height + EDGE_SLACK
}

/// Pure classifier mapping a popup's `AXParent` chain to its host `AXWindow` `CGWindowID`.
///
/// Elements climbing from the hit whose frames fit inside `popup_bounds` belong to the popup.
/// At least one must carry a popup role (`AXMenu` / `AXPopover`) covering `>= 50%` of the popup's
/// area so a control belonging to a window behind an AX-invisible popup is never mistaken for it.
/// The host is the first `AXWindow` above them with a distinct `CGWindowID`.
#[must_use]
pub(super) fn host_from_ancestry(chain: &[AncestorFacts], popup_window_id: u64, popup_bounds: Rect) -> Option<u64> {
    let popup_area = popup_bounds.width * popup_bounds.height;
    if !popup_area.is_finite() || popup_area <= 0.0 {
        return None;
    }
    let inside = chain
        .iter()
        .take_while(|el| {
            el.role.as_deref() != Some("AXWindow")
                && el.frame.is_some_and(|frame| fits_inside(frame, popup_bounds))
        })
        .count();
    let is_popup = chain[..inside].iter().any(|el| {
        let Some(frame) = el.frame else {
            return false;
        };
        el.role.as_deref().is_some_and(|role| POPUP_ROLES.contains(&role))
            && frame.width * frame.height >= MIN_COVER * popup_area
    });
    if !is_popup {
        return None;
    }
    let host = chain[inside..].iter().find(|el| el.role.as_deref() == Some("AXWindow"))?;
    host.window_id.filter(|&id| id != popup_window_id)
}

/// Resolve the host `CGWindowID` of `pid` whose AX tree owns the borderless popup `popup_window_id`
/// when no `AXWindow` reports `popup_window_id`. Bounded to `min(deadline, now + 300 ms)`.
#[must_use]
pub(super) fn popup_host_window(pid: u32, popup_window_id: u64, deadline: Instant) -> Option<u64> {
    let budget_deadline = deadline.min(Instant::now() + PROBE_BUDGET);
    if Instant::now() >= budget_deadline {
        return None;
    }
    let popup = find_nonnegative_layer_window_by_id(pid, popup_window_id).ok()??;
    if !popup.on_screen || popup.bounds.width <= 0.0 || popup.bounds.height <= 0.0 {
        return None;
    }
    let chain = ancestor_chain(pid, popup.bounds.center(), budget_deadline);
    let host_wid = host_from_ancestry(&chain, popup_window_id, popup.bounds)?;
    let host = find_nonnegative_layer_window_by_id(pid, host_wid).ok()??;
    host.on_screen.then_some(host_wid)
}

fn call_timeout(deadline: Instant) -> Option<f32> {
    let left = deadline.saturating_duration_since(Instant::now()).as_secs_f32();
    (left > 0.001).then(|| left.min(AX_TIMEOUT_SECS))
}

fn ancestor_chain(pid: u32, pt: (f64, f64), deadline: Instant) -> Vec<AncestorFacts> {
    let _ = install_system_wide_ax_timeout();
    let Ok(pid_i32) = i32::try_from(pid) else {
        return Vec::new();
    };
    let Some(timeout) = call_timeout(deadline) else {
        return Vec::new();
    };
    // SAFETY: Creates an owned AX application handle for `pid`.
    let Some(app_el) = CfRef::from_owned(unsafe { AXUIElementCreateApplication(pid_i32) }) else {
        return Vec::new();
    };
    set_ax_timeout_secs(app_el.as_ptr(), timeout);
    let mut hit_raw: AXUIElementRef = ptr::null();
    // SAFETY: `app_el` is live and `hit_raw` receives an owned (+1) AXUIElementRef on success.
    let rc = unsafe { AXUIElementCopyElementAtPosition(app_el.as_ptr(), pt.0 as f32, pt.1 as f32, &mut hit_raw) };
    if rc != K_AX_ERROR_SUCCESS {
        return Vec::new();
    }
    let Some(mut cur) = CfRef::from_owned(hit_raw) else {
        return Vec::new();
    };
    let mut chain = Vec::new();
    for _ in 0..MAX_ANCESTORS {
        let Some(t) = call_timeout(deadline) else {
            break;
        };
        if ax_element_pid(cur.as_ptr()) != Some(pid) {
            break;
        }
        set_ax_timeout_secs(cur.as_ptr(), t);
        let role = copy_ax_string(cur.as_ptr(), "AXRole");
        let is_window = role.as_deref() == Some("AXWindow");
        let window_id = if is_window { ax_window_id(cur.as_ptr()) } else { None };
        let frame = read_element_bounds(cur.as_ptr());
        chain.push(AncestorFacts { role, frame, window_id });
        if is_window {
            break;
        }
        match copy_ax_parent(cur.as_ptr(), deadline) {
            Ok(Some(parent)) => cur = parent,
            Ok(None) | Err(_) => break,
        }
    }
    chain
}

#[cfg(test)]
mod tests {
    use super::{AncestorFacts, host_from_ancestry};
    use crate::protocol::Rect;

    const POPUP: u64 = 501;
    const MAIN: u64 = 77;

    fn popup_bounds() -> Rect {
        Rect { x: 300.0, y: 200.0, width: 240.0, height: 400.0 }
    }

    fn el(role: &str, x: f64, y: f64, width: f64, height: f64) -> AncestorFacts {
        AncestorFacts { role: Some(role.into()), frame: Some(Rect { x, y, width, height }), window_id: None }
    }

    fn window(id: Option<u64>) -> AncestorFacts {
        AncestorFacts {
            role: Some("AXWindow".into()),
            frame: Some(Rect { x: 0.0, y: 0.0, width: 1440.0, height: 900.0 }),
            window_id: id,
        }
    }

    fn chrome_menu_chain() -> Vec<AncestorFacts> {
        vec![
            el("AXMenuItem", 304.0, 380.0, 232.0, 22.0),
            el("AXMenu", 300.0, 200.0, 240.0, 400.0),
            el("AXGroup", 0.0, 80.0, 1440.0, 820.0),
            window(Some(MAIN)),
        ]
    }

    #[test]
    fn chromium_menu_and_popover_under_host_window_resolve_host_id() {
        assert_eq!(host_from_ancestry(&chrome_menu_chain(), POPUP, popup_bounds()), Some(MAIN));

        // Edge-rounding slack (<= 2 pt) still fits inside popup bounds.
        let mut rounded = chrome_menu_chain();
        rounded[1].frame = Some(Rect { x: 299.0, y: 199.5, width: 241.5, height: 401.0 });
        assert_eq!(host_from_ancestry(&rounded, POPUP, popup_bounds()), Some(MAIN));

        // Wrapper group around AXMenu still resolves host.
        let mut wrapped = chrome_menu_chain();
        wrapped.insert(2, el("AXGroup", 300.0, 200.0, 240.0, 400.0));
        assert_eq!(host_from_ancestry(&wrapped, POPUP, popup_bounds()), Some(MAIN));

        // AXPopover filling the popup resolves host.
        let popover = vec![
            el("AXButton", 320.0, 240.0, 100.0, 30.0),
            el("AXPopover", 300.0, 200.0, 240.0, 400.0),
            window(Some(MAIN)),
        ];
        assert_eq!(host_from_ancestry(&popover, POPUP, popup_bounds()), Some(MAIN));
    }

    #[test]
    fn popup_host_rejects_unproven_or_spoofed_ancestry_chains() {
        // Small control behind popup (no popup role covering >= 50%).
        let small_behind = vec![
            el("AXButton", 400.0, 390.0, 30.0, 20.0),
            el("AXToolbar", 0.0, 380.0, 1440.0, 40.0),
            window(Some(MAIN)),
        ];
        assert_eq!(host_from_ancestry(&small_behind, POPUP, popup_bounds()), None);

        // Filling element without a popup role (sibling window behind AX-invisible popup).
        let no_popup_role = vec![
            el("AXGroup", 300.0, 200.0, 240.0, 400.0),
            el("AXSplitGroup", 0.0, 80.0, 1440.0, 820.0),
            window(Some(MAIN)),
        ];
        assert_eq!(host_from_ancestry(&no_popup_role, POPUP, popup_bounds()), None);

        // Small AXMenu (< 50% area).
        let small_menu = vec![
            el("AXMenu", 400.0, 390.0, 60.0, 40.0),
            el("AXGroup", 0.0, 80.0, 1440.0, 820.0),
            window(Some(MAIN)),
        ];
        assert_eq!(host_from_ancestry(&small_menu, POPUP, popup_bounds()), None);

        // Truncated chain without AXWindow.
        let mut truncated = chrome_menu_chain();
        truncated.truncate(3);
        assert_eq!(host_from_ancestry(&truncated, POPUP, popup_bounds()), None);

        // Popup is never its own host.
        let mut self_host = chrome_menu_chain();
        self_host[3] = window(Some(POPUP));
        assert_eq!(host_from_ancestry(&self_host, POPUP, popup_bounds()), None);

        // Missing host window_id or parented directly to AXApplication.
        let mut no_id = chrome_menu_chain();
        no_id[3] = window(None);
        assert_eq!(host_from_ancestry(&no_id, POPUP, popup_bounds()), None);

        let app_parented = vec![
            el("AXMenuItem", 304.0, 380.0, 232.0, 22.0),
            el("AXMenu", 300.0, 200.0, 240.0, 400.0),
            el("AXApplication", 0.0, 0.0, 0.0, 0.0),
        ];
        assert_eq!(host_from_ancestry(&app_parented, POPUP, popup_bounds()), None);

        // Missing frame on hit or degenerate popup bounds.
        let mut no_frame = chrome_menu_chain();
        no_frame[0].frame = None;
        assert_eq!(host_from_ancestry(&no_frame, POPUP, popup_bounds()), None);
        assert_eq!(host_from_ancestry(&[], POPUP, popup_bounds()), None);
        assert_eq!(
            host_from_ancestry(&chrome_menu_chain(), POPUP, Rect { width: 0.0, ..popup_bounds() }),
            None
        );
    }
}
