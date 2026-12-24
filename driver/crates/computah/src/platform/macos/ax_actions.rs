//! macOS semantic Accessibility actions: picking from a dropdown at a point, and everything done to a control of a
//! window on another desktop ([`act_on_element`]). Each AX mutation passes the revocation fence.

#![allow(unsafe_code, reason = "isolated macOS Accessibility action dispatch FFI")]

use std::collections::HashMap;
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use crate::driver::ActionContext;
use crate::policy::plain_label;
use crate::protocol::{ActionKind, DeliveryMode, ElementSummary, MouseButton, Rect, ScrollDirection};
use crate::receipt::{ActionEffect, ReadbackEvidence, RefusalCode};

use super::ax::{
    RetainedElement, check_live_element, copy_ax_bool_or_int, copy_ax_element, copy_ax_f64, copy_ax_string,
    element_window_id, is_attr_settable, read_checked_state, read_element_bounds, rebind_stale_ax_element,
    set_ax_timeout_secs, text_stamp,
};
use super::ax_filters::{
    CheckedState, ax_element_pid, ax_element_pid_checked, copy_ax_element_array_paged, copy_ax_parent,
    copy_ax_ui_element,
};
use super::capture::{find_nonnegative_layer_window_by_id, query_above_window_records};
use super::cf_helpers::{cf_array_from_refs, cf_number_from_f64, cf_string, frontmost_application_pid};
use super::fence::check_fence;
use super::ffi::{
    AXUIElementCopyElementAtPosition, AXUIElementCreateApplication, AXUIElementPerformAction, AXUIElementRef,
    AXUIElementSetAttributeValue, AXUIElementSetMessagingTimeout, CFEqual, CfRef, K_AX_ERROR_ACTION_UNSUPPORTED,
    K_AX_ERROR_ATTRIBUTE_UNSUPPORTED, K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_INVALID_UI_ELEMENT,
    K_AX_ERROR_NOT_IMPLEMENTED, K_AX_ERROR_SUCCESS, kCFBooleanFalse, kCFBooleanTrue,
};
use super::focus::{MakeKeyState, restore_user_z_order_if_jumped};
use super::input::background_scope;
use super::keyboard::post_unicode_text;

const DISPATCH_READ_TIMEOUT_SECS: f32 = 0.25;
const DISPATCH_MUTATE_TIMEOUT_SECS: f32 = 1.0;
const BACKGROUND: DeliveryMode = DeliveryMode::Background;

/// Roles for which macOS `AXPress` performs a genuine semantic activation in background mode.
/// Text inputs, table rows/cells, static text, images, and generic containers often return
/// `kAXErrorSuccess` to `AXPress` as a silent no-op without focusing the caret or selecting the row.
#[must_use]
fn is_semantic_press_role(role: &str) -> bool {
    matches!(
        role,
        "AXButton"
            | "AXCheckBox"
            | "AXRadioButton"
            | "AXSwitch"
            | "AXMenuItem"
            | "AXLink"
            | "AXDisclosureTriangle"
            | "AXTabButton"
            | "AXTab"
            | "AXIncrementor"
    )
}

/// Roles whose press opens a modal `NSMenu` that stays up and takes the user's key focus.
#[must_use]
fn is_background_popup_trigger_role(role: &str) -> bool {
    matches!(role, "AXPopUpButton" | "AXMenuButton")
}

pub(super) fn action_definitely_unrun(rc: i32) -> bool {
    matches!(rc, K_AX_ERROR_ACTION_UNSUPPORTED | K_AX_ERROR_ATTRIBUTE_UNSUPPORTED | K_AX_ERROR_NOT_IMPLEMENTED)
}

/// Where a scroll bar at `from` (0 to 1) ends up after `steps` of a sixth of the view each, or `None` when the view
/// shows all it has.
fn scrolled_to(from: f64, steps: f64, view: f64, content: f64) -> Option<f64> {
    let hidden = content - view;
    (hidden >= 1.0).then(|| (from + steps * view / 6.0 / hidden).clamp(0.0, 1.0))
}

/// Sets the scroll bar of the view `el` is in: over there no wheel reaches it, and views support no paging action.
fn scroll_by_bar(el: &CfRef, element_id: u32, direction: ScrollDirection, amount: f64) -> ActionEffect {
    let (attr, vertical, sign) = match direction {
        ScrollDirection::Up => ("AXVerticalScrollBar", true, -1.0),
        ScrollDirection::Down => ("AXVerticalScrollBar", true, 1.0),
        ScrollDirection::Left => ("AXHorizontalScrollBar", false, -1.0),
        ScrollDirection::Right => ("AXHorizontalScrollBar", false, 1.0),
    };
    let extent = |el: &CfRef| read_element_bounds(el.as_ptr()).map(|b| if vertical { b.height } else { b.width });
    let mut area = el.clone();
    let mut bar = copy_ax_ui_element(area.as_ptr(), attr);
    for _ in 0..3 {
        if bar.is_some() {
            break;
        }
        let Some(parent) = copy_ax_ui_element(area.as_ptr(), "AXParent") else { break };
        area = parent;
        bar = copy_ax_ui_element(area.as_ptr(), attr);
    }
    let Some(bar) = bar else { return off_space_refusal("what is there has no scroll bar") };
    let position = || copy_ax_f64(bar.as_ptr(), "AXValue").filter(|value| value.is_finite());
    let content =
        copy_ax_element_array_paged(area.as_ptr(), "AXContents", 4).iter().filter_map(extent).fold(0.0, f64::max);
    let before = position();
    let to = before
        .zip(extent(&area))
        .and_then(|(from, view)| scrolled_to(from, sign * amount.clamp(0.1, 50.0), view, content));
    let (Some(value), Some(name)) = (to.and_then(cf_number_from_f64), cf_string("AXValue")) else {
        return off_space_refusal("what is there gives no length to scroll through");
    };
    if let Err(eff) = check_fence() {
        return eff;
    }
    set_ax_timeout_secs(bar.as_ptr(), DISPATCH_MUTATE_TIMEOUT_SECS);
    // SAFETY: `bar`, `name` and `value` are live CF objects.
    let rc = unsafe { AXUIElementSetAttributeValue(bar.as_ptr(), name.as_ptr(), value.as_ptr()) };
    set_ax_timeout_secs(bar.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
    if rc == K_AX_ERROR_INVALID_UI_ELEMENT {
        return ActionEffect::refused(
            RefusalCode::StaleElement,
            "the scroll bar was replaced before it could be moved",
        );
    }
    if action_definitely_unrun(rc) {
        return off_space_refusal("the scroll bar there can't be moved");
    }
    if rc != K_AX_ERROR_SUCCESS {
        return ActionEffect::unverifiable(format!(
            "moving the scroll bar returned AXError {rc}; observe before retrying"
        ));
    }
    thread::sleep(Duration::from_millis(20));
    match (before, position()) {
        (Some(b), Some(a)) if (a - b).abs() > 1e-6 => ActionEffect::confirmed(ReadbackEvidence::ScrollChanged {
            element_id,
            before_scroll: before,
            after_scroll: Some(a),
        }),
        _ => ActionEffect::unverifiable("scroll sent; the scroll bar did not move"),
    }
}

fn off_space_refusal(why: &str) -> ActionEffect {
    ActionEffect::refused(
        RefusalCode::OffSpace,
        format!("{why} while the window is on another desktop; open the app first"),
    )
}

/// Finds again, by place, role and label, a control whose handle the app replaced (`StaleElement` / `-25202`), with one
/// more try after 35 ms for a page that is still drawing.
fn rebind(
    ctx: &ActionContext<'_>,
    summary: &ElementSummary,
    live_bounds: Option<Rect>,
) -> Result<Option<(CfRef, String)>, ActionEffect> {
    let expected = summary.bounds.or(live_bounds);
    let pt =
        ctx.resolved_point.or_else(|| expected.and_then(|r| ctx.snapshot.window_bounds.contained_point(r.center())));
    for attempt in 0..2 {
        if attempt > 0 {
            check_fence()?;
            thread::sleep(Duration::from_millis(35));
            check_fence()?;
        }
        let (pid, window) = (ctx.lease.app.pid, ctx.snapshot.window_id);
        let found = rebind_stale_ax_element(pid, window, pt, expected, &summary.role, &summary.label, BACKGROUND)?;
        if let Some((fresh, _)) = &found {
            set_ax_timeout_secs(fresh.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
            return Ok(found);
        }
    }
    Ok(None)
}

/// The control's live handle and role, checked against policy as it is now.
fn resolve(
    ctx: &ActionContext<'_>,
    item: &RetainedElement,
    summary: &ElementSummary,
) -> Result<(CfRef, String), ActionEffect> {
    // The observe walk can leave a timeout as low as 1 ms behind.
    set_ax_timeout_secs(item.handle.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
    let (live, role) = match check_live_element(item.handle.as_ptr(), BACKGROUND) {
        Ok(role) => (item.handle.clone(), role),
        Err(eff) if eff.refusal_code() == Some(RefusalCode::StaleElement) => rebind(ctx, summary, None)?.ok_or(eff)?,
        Err(eff) => return Err(eff),
    };
    if let Some(expected) = item.table_stamp {
        let table = match role.as_str() {
            "AXTextField" => copy_ax_ui_element(live.as_ptr(), "AXParent").filter(|parent| {
                matches!(copy_ax_string(parent.as_ptr(), "AXRole").as_deref(), Some("AXTable" | "AXGrid"))
            }),
            "AXTable" | "AXGrid" => Some(live.clone()),
            _ => None,
        };
        let title = table.and_then(|parent| copy_ax_string(parent.as_ptr(), "AXTitle"));
        if title.as_deref().map(text_stamp) != Some(expected) {
            return Err(ActionEffect::refused(
                RefusalCode::StaleElement,
                "The table changed. Read the current sheet before editing.",
            ));
        }
    }
    Ok((live, role))
}

/// Acts on a control of a window on another desktop. `off_space::action_refusal` lets a named control through only there
/// and only in the background, so nothing here has a pointer to fall back to: what the control won't do is refused.
pub(super) fn act_on_element(
    ctx: &ActionContext<'_>,
    item: Option<&RetainedElement>,
    summary: &ElementSummary,
    last_self_input: &Mutex<Option<Instant>>,
    make_key: &MakeKeyState,
) -> ActionEffect {
    let Some(item) = item else {
        return ActionEffect::refused(RefusalCode::StaleElement, super::missing_handle(summary.element_id));
    };
    let act = || -> Result<ActionEffect, ActionEffect> {
        check_fence()?;
        let (el, role) = resolve(ctx, item, summary)?;
        if let ActionKind::Scroll { direction, amount, .. } = ctx.kind {
            return Ok(scroll_by_bar(&el, summary.element_id, *direction, *amount));
        }
        let live_bounds = check_element_not_occluded_by_modal(&el, summary.element_id, &role, ctx)?;
        let once = |el: &CfRef, role: &str| match ctx.kind {
            ActionKind::Click { button: MouseButton::Left, click_count: 1, held: None, .. } => {
                click(ctx, el, role, summary, item.table_stamp.is_some())
            }
            ActionKind::TypeText { text, soft_line_breaks, .. } => {
                if super::verify::element_inside_virtual_table(el)
                    && copy_ax_bool_or_int(el.as_ptr(), "AXSelected") == Some(false)
                    && let Err(effect) =
                        try_select_via_parent_selected_children(el.as_ptr(), &["AXTable", "AXOutline", "AXGrid"])
                {
                    return effect;
                }
                post_unicode_text(
                    ctx.lease.app.pid,
                    ctx.snapshot.window_id,
                    ctx.snapshot.window_bounds,
                    text,
                    *soft_line_breaks,
                    BACKGROUND,
                    last_self_input,
                    make_key,
                    Some((el, summary)),
                )
            }
            _ => off_space_refusal("only a plain click, a scroll or typing reaches a control"),
        };
        let effect = once(&el, &role);
        // Replaced between the check and the press: nothing ran, so the same control may be tried once more.
        if effect.refusal_code() == Some(RefusalCode::StaleElement)
            && item.table_stamp.is_none()
            && let Some((fresh, role)) = rebind(ctx, summary, live_bounds)?
        {
            return Ok(once(&fresh, &role));
        }
        Ok(effect)
    };
    act().unwrap_or_else(|refusal| refusal)
}

fn click(ctx: &ActionContext<'_>, el: &CfRef, role: &str, summary: &ElementSummary, in_table: bool) -> ActionEffect {
    if is_background_popup_trigger_role(role) || is_background_popup_trigger_role(&summary.role) {
        return off_space_refusal("a pop-up can't be opened or picked from");
    }
    let (pid, window) = (ctx.lease.app.pid, ctx.snapshot.window_id);
    let user_pid = frontmost_application_pid().filter(|&u| u != pid && u != std::process::id());
    let in_modal = role == "AXButton" && is_element_in_modal(el.as_ptr());
    let Some(effect) = try_semantic_click(el.as_ptr(), summary.element_id, role) else {
        // Cells and list rows take no press; their list can select them.
        let selected = (!in_table)
            .then(|| try_selection_click(el.as_ptr(), summary.element_id, &["AXTable", "AXOutline", "AXList"], 1))
            .flatten();
        return selected.unwrap_or_else(|| off_space_refusal("that control can't be pressed"));
    };
    if let Some(user) = user_pid {
        restore_user_z_order_if_jumped(user, pid, window);
        if in_modal && check_fence().is_ok() {
            // Dismissing an alert can bring its parent window forward on the app's next turn.
            thread::sleep(Duration::from_millis(25));
            restore_user_z_order_if_jumped(user, pid, window);
        }
    }
    // Some toolkits draw their own tabs and tick boxes, which take a press and do nothing.
    if matches!(effect, ActionEffect::SuspectedNoop { .. }) {
        return off_space_refusal("pressing that control changed nothing");
    }
    effect
}

/// Poll checked (`AXValue`) and/or selected (`AXSelected`) state up to 120 ms in a single pass
/// so controls and sheet/view tabs that update asynchronously on the app's main loop (Electron,
/// Qt, and other cross-platform toolkits) are observed accurately without double-waiting or
/// misreporting no-ops.
fn poll_toggle_or_selected_change(
    el: AXUIElementRef,
    before_checked: Option<bool>,
    before_selected: Option<bool>,
) -> (Option<CheckedState>, Option<bool>) {
    let want_checked = before_checked.map(|prev| if prev { CheckedState::Unchecked } else { CheckedState::Checked });
    let want_selected = before_selected == Some(false);
    let deadline = Instant::now() + Duration::from_millis(120);
    let mut last_checked = before_checked.and_then(|_| read_checked_state(el));
    let mut last_selected = before_selected.and_then(|_| copy_ax_bool_or_int(el, "AXSelected"));
    loop {
        let checked_flipped = want_checked.is_some() && last_checked == want_checked;
        let selected_flipped = want_selected && last_selected == Some(true);
        let unreadable = (before_checked.is_none() || last_checked.is_none())
            && (before_selected.is_none() || last_selected.is_none());
        if checked_flipped || selected_flipped || unreadable || check_fence().is_err() {
            break;
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break;
        }
        thread::sleep(remaining.min(Duration::from_millis(15)));
        if before_checked.is_some() {
            last_checked = read_checked_state(el);
        }
        if before_selected.is_some() {
            last_selected = copy_ax_bool_or_int(el, "AXSelected");
        }
    }
    (last_checked, last_selected)
}

fn poll_expanded_state_change(el: AXUIElementRef, desired: bool, timeout_ms: u64) -> Option<bool> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let mut last = copy_ax_bool_or_int(el, "AXExpanded");
    while last != Some(desired) && last.is_some() {
        if check_fence().is_err() {
            break;
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break;
        }
        thread::sleep(remaining.min(Duration::from_millis(15)));
        last = copy_ax_bool_or_int(el, "AXExpanded");
    }
    last
}

fn is_modal_role_or_subrole(el: AXUIElementRef) -> bool {
    if copy_ax_string(el, "AXRole").is_some_and(|r| matches!(r.as_str(), "AXSheet" | "AXDialog")) {
        return true;
    }
    copy_ax_string(el, "AXSubrole").is_some_and(|sub| {
        let lower = sub.to_ascii_lowercase();
        lower.contains("dialog") || lower.contains("alert") || lower.contains("modal")
    })
}

/// True when `el` itself or any ancestor up to 16 hops is an `AXSheet` / `AXDialog` / modal alert.
pub(super) fn is_element_in_modal(el: AXUIElementRef) -> bool {
    if is_modal_role_or_subrole(el) {
        return true;
    }
    let deadline = Instant::now() + Duration::from_millis(60);
    let mut cur = match copy_ax_parent(el, deadline) {
        Ok(Some(parent)) => parent,
        _ => return false,
    };
    for _ in 0..16 {
        if is_modal_role_or_subrole(cur.as_ptr()) {
            return true;
        }
        match copy_ax_parent(cur.as_ptr(), deadline) {
            Ok(Some(parent)) => cur = parent,
            _ => break,
        }
    }
    false
}

/// The app's window with `AXModal` set, as `(window id, title)`.
fn app_modal_window(pid: u32) -> Option<(u64, String)> {
    let pid_i32 = i32::try_from(pid).ok()?;
    // SAFETY: Creates an owned AX application handle for read-only attribute queries.
    let app_el = CfRef::from_owned(unsafe { AXUIElementCreateApplication(pid_i32) })?;
    set_ax_timeout_secs(app_el.as_ptr(), 0.15);
    let (wid, win) = copy_ax_element_array_paged(app_el.as_ptr(), "AXWindows", 32)
        .into_iter()
        .filter(|win| {
            set_ax_timeout_secs(win.as_ptr(), 0.05);
            copy_ax_bool_or_int(win.as_ptr(), "AXModal") == Some(true)
        })
        .filter_map(|win| Some((element_window_id(win.as_ptr())?, win)))
        .min_by_key(|(_, win)| copy_ax_bool_or_int(win.as_ptr(), "AXFocused") != Some(true))?;
    Some((wid, copy_ax_string(win.as_ptr(), "AXTitle").unwrap_or_default()))
}

/// Before dispatching a semantic mutation on a visible in-window element, verify it is not
/// blocked by an attached `AXSheet`, a covering same-app floating/modal window, or an in-window
/// modal dialog / overlay backdrop (e.g. confirmation modal or consent wall that appeared after
/// the last read). Scrolled off-screen controls and controls inside the modal/sheet itself remain
/// actionable.
fn check_element_not_occluded_by_modal(
    element: &CfRef,
    element_id: u32,
    role: &str,
    ctx: &ActionContext<'_>,
) -> Result<Option<Rect>, ActionEffect> {
    let el = element.as_ptr();
    let pid = ctx.lease.app.pid;
    let window_id = ctx.snapshot.window_id;
    let win_bounds = ctx.snapshot.window_bounds;
    if matches!(role, "AXMenuItem" | "AXMenuBarItem" | "AXMenu" | "AXMenuBar") {
        return Ok(None);
    }
    if win_bounds.width <= 0.0 || win_bounds.height <= 0.0 {
        return Ok(None);
    }
    // Native window chrome traffic-light buttons (Close / Minimize / Zoom / FullScreen) sit under
    // macOS 26's 66x20 traffic-light hover overlay window; never treat that chrome overlay as a
    // modal dialog blocking AXPress on the window's own close/zoom controls.
    if matches!(
        copy_ax_string(el, "AXSubrole").as_deref(),
        Some("AXCloseButton" | "AXMinimizeButton" | "AXZoomButton" | "AXFullScreenButton")
    ) {
        return Ok(None);
    }
    if let Some((modal_wid, title)) = app_modal_window(pid)
        && element_window_id(el) != Some(modal_wid)
    {
        return Err(ActionEffect::refused(
            RefusalCode::CoveredTarget,
            format!(
                "{role} [{element_id}] is blocked by app-modal window {modal_wid} (\"{title}\"); call \
                 read({{ windowId: {modal_wid} }}) to inspect or dismiss it"
            ),
        ));
    }
    if is_element_in_modal(el) {
        return Ok(None);
    }
    // Fast-path check for attached `AXSheets` (e.g. Save/Open/Confirm sheet blocking the entire
    // parent window, even for controls outside the sheet's bounding box). Only incurs AX IPC when
    // another same-PID window actually sits above `window_id` in WindowServer Z-order.
    // Window 0 would list every on-screen window as "above" and send the sheet probe hunting for a
    // window that does not exist.
    let above = u32::try_from(window_id).ok().filter(|&w| w != 0).map(query_above_window_records).unwrap_or_default();
    let has_same_pid_above = above.iter().any(|rec| rec.owner_pid == pid && u64::from(rec.window_id) != window_id);
    if has_same_pid_above {
        let sheets = super::ax::attached_sheet_window_ids(pid, window_id);
        let el_wid = element_window_id(el);
        if let Some(&sheet_wid) = sheets.first()
            && el_wid != Some(sheet_wid)
        {
            return Err(ActionEffect::refused(
                RefusalCode::CoveredTarget,
                format!(
                    "{role} [{element_id}] is blocked by an attached sheet (window {sheet_wid}); call read(\"sheet\") \
                     or read({{ windowId: {sheet_wid} }}) to inspect or dismiss it"
                ),
            ));
        }
    }
    let Some(el_bounds) = read_element_bounds(el) else {
        return Ok(None);
    };
    let Some(vis) = el_bounds.intersection(&win_bounds) else {
        return Ok(Some(el_bounds));
    };
    let Ok(pid_i32) = i32::try_from(pid) else {
        return Ok(Some(el_bounds));
    };
    let (cx, cy) = vis.center();
    // SAFETY: Creates an owned AX application handle with a short timeout and hit-tests `(cx, cy)`.
    let Some(app_el) = CfRef::from_owned(unsafe { AXUIElementCreateApplication(pid_i32) }) else {
        return Ok(Some(el_bounds));
    };
    // SAFETY: `app_el` is a live AXUIElementRef; bounds the hit-test IPC to 80 ms.
    unsafe {
        let _ = AXUIElementSetMessagingTimeout(app_el.as_ptr(), 0.08);
    }
    let mut hit_raw: AXUIElementRef = ptr::null();
    // SAFETY: `app_el` is live and `hit_raw` receives an owned (+1) AXUIElementRef on success.
    if unsafe { AXUIElementCopyElementAtPosition(app_el.as_ptr(), cx as f32, cy as f32, &mut hit_raw) }
        != K_AX_ERROR_SUCCESS
    {
        return Ok(Some(el_bounds));
    }
    let Some(hit) = CfRef::from_owned(hit_raw) else {
        return Ok(Some(el_bounds));
    };
    // SAFETY: Both `hit` and `el` are live CF objects.
    if unsafe { CFEqual(hit.as_ptr(), el) != 0 } {
        return Ok(Some(el_bounds));
    }
    // If hit-testing at `el`'s center landed on a DIFFERENT same-app window that is ACTUALLY
    // stacked ABOVE `el`'s window in WindowServer Z-order (e.g. a floating notification panel or
    // sheet covering a main window — never a parent document window behind an attached AXSheet,
    // nor a tiny non-selectable tooltip/chrome overlay like macOS 26's 66x20 traffic-light strip),
    // refuse with its exact windowId and title so callers can immediately `read({ windowId })`.
    if let (Some(el_wid), Some(hit_wid)) = (element_window_id(el), element_window_id(hit.as_ptr()))
        && hit_wid != el_wid
        && u32::try_from(el_wid)
            .ok()
            .is_some_and(|w| query_above_window_records(w).iter().any(|rec| u64::from(rec.window_id) == hit_wid))
        && let Ok(Some(cover)) = find_nonnegative_layer_window_by_id(pid, hit_wid)
        && super::capture::is_supported_cg_window(&cover)
    {
        // An untitled, non-modal popup overlay (such as Chrome's omnibox autocomplete dropdown)
        // spawned while editing a text field must not
        // block typing into that text field. Real dialogs, sheets, and titled floating windows remain refused.
        if matches!(ctx.kind, ActionKind::TypeText { .. })
            && matches!(role, "AXTextField" | "AXComboBox" | "AXSearchField")
            && el_wid == window_id
            && cover.title.is_empty()
            && !is_element_in_modal(hit.as_ptr())
            && super::ax::find_ax_window(pid, hit_wid).is_none_or(|popup| {
                copy_ax_bool_or_int(popup.as_ptr(), "AXModal") != Some(true)
                    && !matches!(
                        copy_ax_string(popup.as_ptr(), "AXSubrole").as_deref(),
                        Some("AXDialog" | "AXSystemDialog" | "AXSheet")
                    )
            })
        {
            return Ok(Some(el_bounds));
        }
        let cover_title = cover.title;
        return Err(ActionEffect::refused(
            RefusalCode::CoveredTarget,
            format!(
                "{role} [{element_id}] is covered by same-app window {hit_wid} (\"{cover_title}\"); call \
                 read({{ windowId: {hit_wid} }}) to inspect or dismiss it"
            ),
        ));
    }
    let hit_role = copy_ax_string(hit.as_ptr(), "AXRole").unwrap_or_default();
    // Window/web/scroll containers are never modal overlays; hitting one usually means the control
    // is scrolled out of an inner viewport or deep in a Chromium/Electron AX hierarchy.
    if matches!(hit_role.as_str(), "AXWindow" | "AXWebArea" | "AXScrollArea" | "AXSplitGroup") {
        return Ok(Some(el_bounds));
    }

    let deadline = Instant::now() + Duration::from_millis(120);
    let mut hit_in_modal = is_modal_role_or_subrole(hit.as_ptr());
    let mut cur = hit.clone();
    for _ in 0..64 {
        match copy_ax_parent(cur.as_ptr(), deadline) {
            Ok(Some(parent)) => {
                // SAFETY: Both `parent` and `el` are live CF objects.
                if unsafe { CFEqual(parent.as_ptr(), el) != 0 } {
                    return Ok(Some(el_bounds));
                }
                if !hit_in_modal && is_modal_role_or_subrole(parent.as_ptr()) {
                    hit_in_modal = true;
                }
                cur = parent;
            }
            _ => break,
        }
    }

    // If `hit` is an ancestor container of `el` (e.g. `AXWebArea` / parent `AXGroup` up to 64 hops
    // in Chromium/Electron DOMs) or `el` itself lives inside a modal dialog, `el` is not occluded.
    let mut el_cur = match copy_ax_parent(el, deadline) {
        Ok(Some(parent)) => parent,
        _ => return Ok(Some(el_bounds)),
    };
    for _ in 0..64 {
        // SAFETY: Both `el_cur` and `hit` are live CF objects.
        if unsafe { CFEqual(el_cur.as_ptr(), hit.as_ptr()) != 0 } || is_modal_role_or_subrole(el_cur.as_ptr()) {
            return Ok(Some(el_bounds));
        }
        match copy_ax_parent(el_cur.as_ptr(), deadline) {
            Ok(Some(parent)) => el_cur = parent,
            _ => break,
        }
    }

    if hit_in_modal {
        return Err(ActionEffect::refused(
            RefusalCode::CoveredTarget,
            format!(
                "{role} [{element_id}] is covered by an in-window modal or overlay; dismiss the overlay and re-read \
                 before acting"
            ),
        ));
    }
    Ok(Some(el_bounds))
}

/// Check whether `el` appears in `container`'s `AXSelectedChildren` (capped at 8 items).
fn element_in_selected_children(container: AXUIElementRef, el: AXUIElementRef) -> bool {
    copy_ax_element_array_paged(container, "AXSelectedChildren", 8).iter().any(|child| {
        // SAFETY: Both `child` and `el` are live CF objects.
        unsafe { CFEqual(child.as_ptr(), el) != 0 }
    })
}

enum ChildSelection {
    Skipped,
    Verified,
    Unverified(i32),
}

pub(super) fn try_select_via_parent_selected_children(
    el: AXUIElementRef,
    parent_roles: &[&str],
) -> Result<bool, ActionEffect> {
    match select_child(el, parent_roles, 1)? {
        ChildSelection::Skipped => Ok(false),
        ChildSelection::Verified => Ok(true),
        ChildSelection::Unverified(_) => Err(ActionEffect::refused(
            RefusalCode::SurfaceIdentityUnproven,
            "Selection could not be verified; keyboard input not sent.",
        )),
    }
}

fn try_selection_click(el: AXUIElementRef, element_id: u32, roles: &[&str], hops: usize) -> Option<ActionEffect> {
    match select_child(el, roles, hops) {
        Ok(ChildSelection::Skipped) => None,
        Ok(ChildSelection::Verified) => Some(ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
            element_id,
            observed_value: "selected".to_string(),
            expected_value: Some("selected".to_string()),
        })),
        Ok(ChildSelection::Unverified(rc)) => Some(ActionEffect::Unverifiable {
            reason: format!(
                "AXSelectedChildren returned {rc}; selection unverified. Check the selection before retrying."
            ),
            delivery_uncertain: true,
        }),
        Err(effect) => Some(effect),
    }
}

fn select_child(el: AXUIElementRef, roles: &[&str], max_hops: usize) -> Result<ChildSelection, ActionEffect> {
    let Some(attr) = cf_string("AXSelectedChildren") else {
        return Ok(ChildSelection::Skipped);
    };
    let deadline = Instant::now() + Duration::from_millis(120);
    let mut parent: Option<CfRef> = None;
    for _ in 0..max_hops {
        let Ok(Some(cur)) = copy_ax_parent(parent.as_ref().map_or(el, CfRef::as_ptr), deadline) else {
            break;
        };
        if copy_ax_string(cur.as_ptr(), "AXRole").as_deref().is_some_and(|r| roles.contains(&r))
            && is_attr_settable(cur.as_ptr(), "AXSelectedChildren")
            && let Some(selection) = cf_array_from_refs(&[el])
        {
            check_fence()?;
            set_ax_timeout_secs(cur.as_ptr(), DISPATCH_MUTATE_TIMEOUT_SECS);
            // SAFETY: `cur`, `attr`, and `selection` are live CF objects.
            let rc = unsafe { AXUIElementSetAttributeValue(cur.as_ptr(), attr.as_ptr(), selection.as_ptr()) };
            set_ax_timeout_secs(cur.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
            if poll_toggle_or_selected_change(el, None, Some(false)).1 == Some(true)
                || element_in_selected_children(cur.as_ptr(), el)
            {
                return Ok(ChildSelection::Verified);
            }
            return Ok(ChildSelection::Unverified(rc));
        }
        parent = Some(cur);
    }
    Ok(ChildSelection::Skipped)
}

pub(super) fn web_area(el: AXUIElementRef) -> Result<Option<CfRef>, ()> {
    let deadline = Instant::now() + Duration::from_millis(60);
    let mut cur = copy_ax_parent(el, deadline).map_err(|_| ())?.ok_or(())?;
    for _ in 0..40 {
        match copy_ax_string(cur.as_ptr(), "AXRole").as_deref() {
            Some("AXWebArea") => return Ok(Some(cur)),
            Some("AXWindow" | "AXApplication") => return Ok(None),
            None => return Err(()),
            Some(_) => {}
        }
        cur = copy_ax_parent(cur.as_ptr(), deadline).map_err(|_| ())?.ok_or(())?;
    }
    Err(())
}

/// True when `el`'s live `AXUIElementCopyActionNames` includes `AXPress`.
fn element_advertises_press(el: AXUIElementRef) -> bool {
    let mut raw: super::ffi::CFArrayRef = ptr::null();
    set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    // SAFETY: `el` is a live AXUIElementRef; `raw` receives a retained CFArray of CFStrings on success.
    let rc = unsafe { super::ffi::AXUIElementCopyActionNames(el, &mut raw) };
    if rc != K_AX_ERROR_SUCCESS || raw.is_null() {
        return false;
    }
    let Some(arr) = CfRef::from_owned(raw) else {
        return false;
    };
    // SAFETY: `arr` is a valid CFArray of CFString action names.
    let count = unsafe { super::ffi::CFArrayGetCount(arr.as_ptr()) }.clamp(0, 32);
    for idx in 0..count {
        // SAFETY: `idx` is within `0..count`.
        let item = unsafe { super::ffi::CFArrayGetValueAtIndex(arr.as_ptr(), idx) };
        if super::cf_helpers::cf_string_to_rust(item).as_deref() == Some("AXPress") {
            return true;
        }
    }
    false
}

/// Attempt setting `AXFocused = true` directly on a focusable control and confirm within 80 ms.
pub(super) fn try_focus_element_background(el: AXUIElementRef) -> bool {
    if !is_attr_settable(el, "AXFocused") {
        return false;
    }
    let Some(attr) = cf_string("AXFocused") else {
        return false;
    };
    if check_fence().is_err() {
        return false;
    }
    set_ax_timeout_secs(el, DISPATCH_MUTATE_TIMEOUT_SECS);
    // SAFETY: `el`, `attr`, and `kCFBooleanTrue` are live CF objects.
    let rc = unsafe { AXUIElementSetAttributeValue(el, attr.as_ptr(), kCFBooleanTrue) };
    set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    if action_definitely_unrun(rc) {
        return false;
    }
    let deadline = Instant::now() + Duration::from_millis(80);
    loop {
        if copy_ax_bool_or_int(el, "AXFocused") == Some(true) {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(15));
    }
}

/// Callers must already have run `check_element_not_occluded_by_modal` against the leased window.
fn try_semantic_click(el: AXUIElementRef, element_id: u32, role: &str) -> Option<ActionEffect> {
    let in_web_pressable =
        !is_semantic_press_role(role) && matches!(web_area(el), Ok(Some(_))) && element_advertises_press(el);
    if !is_semantic_press_role(role) && !in_web_pressable {
        return None;
    }
    let is_tab_or_radio = role.contains("Radio") || matches!(role, "AXTab" | "AXTabButton");
    let before_checked = if role.contains("CheckBox") || role.contains("Radio") {
        match read_checked_state(el) {
            Some(CheckedState::Checked) => Some(true),
            Some(CheckedState::Unchecked) => Some(false),
            Some(CheckedState::Mixed) | None => None,
        }
    } else {
        None
    };
    let before_selected = if is_tab_or_radio { copy_ax_bool_or_int(el, "AXSelected") } else { None };
    let before_val = copy_ax_string(el, "AXValue");
    let before_focused = copy_ax_bool_or_int(el, "AXFocused").unwrap_or(false);

    // Some toolkits expose tabs/radios with a settable `AXSelected` attribute even when `AXPress`
    // is a no-op; try semantic `AXSelected = true` first before falling through to `AXPress`.
    if is_tab_or_radio
        && before_selected == Some(false)
        && is_attr_settable(el, "AXSelected")
        && let Some(attr) = cf_string("AXSelected")
    {
        if let Err(eff) = check_fence() {
            return Some(eff);
        }
        set_ax_timeout_secs(el, DISPATCH_MUTATE_TIMEOUT_SECS);
        // SAFETY: `el`, `attr`, and `kCFBooleanTrue` are valid live CF objects.
        let set_rc = unsafe { AXUIElementSetAttributeValue(el, attr.as_ptr(), kCFBooleanTrue) };
        set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
        if set_rc == K_AX_ERROR_INVALID_UI_ELEMENT {
            return Some(ActionEffect::refused(
                RefusalCode::StaleElement,
                format!(
                    "element [{element_id}] became invalid before AXSelected (kAXErrorInvalidUIElement / AXError {set_rc})"
                ),
            ));
        }
        if !action_definitely_unrun(set_rc) && poll_toggle_or_selected_change(el, None, before_selected).1 == Some(true)
        {
            return Some(ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                element_id,
                observed_value: "selected".to_string(),
                expected_value: Some("selected".to_string()),
            }));
        }
    }

    // Standard macOS selection containers (AXTabGroup, AXRadioGroup, AXTabBar, AXTable, AXList,
    // AXOutline, and tab-bar AXGroup containers) expose settable `AXSelectedChildren` on the
    // parent even when child `AXSelected` or `AXPress` is read-only/unsupported.
    if is_tab_or_radio && before_selected != Some(true) {
        const TAB_CONTAINERS: &[&str] =
            &["AXTabGroup", "AXRadioGroup", "AXTabBar", "AXTable", "AXOutline", "AXList", "AXGroup"];
        if let Some(effect) = try_selection_click(el, element_id, TAB_CONTAINERS, 2) {
            return Some(effect);
        }
    }

    let act = cf_string("AXPress")?;
    if let Err(eff) = check_fence() {
        return Some(eff);
    }
    set_ax_timeout_secs(el, DISPATCH_MUTATE_TIMEOUT_SECS);
    // SAFETY: `el` and `act` are live CF objects.
    let mut rc = unsafe { AXUIElementPerformAction(el, act.as_ptr()) };
    set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    if action_definitely_unrun(rc)
        && let Some(pick_act) = cf_string("AXPick")
    {
        if let Err(eff) = check_fence() {
            return Some(eff);
        }
        set_ax_timeout_secs(el, DISPATCH_MUTATE_TIMEOUT_SECS);
        // SAFETY: `el` and `pick_act` are live CF objects.
        rc = unsafe { AXUIElementPerformAction(el, pick_act.as_ptr()) };
        set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    }
    if rc == K_AX_ERROR_INVALID_UI_ELEMENT {
        return Some(ActionEffect::refused(
            RefusalCode::StaleElement,
            format!("element [{element_id}] became invalid before AXPress (kAXErrorInvalidUIElement / AXError {rc})"),
        ));
    }
    if action_definitely_unrun(rc) {
        return None;
    }
    let ambiguous = rc != K_AX_ERROR_SUCCESS;

    if before_checked.is_some() || before_selected == Some(false) {
        let (after_checked, after_selected) = poll_toggle_or_selected_change(el, before_checked, before_selected);
        if before_selected == Some(false) && after_selected == Some(true) {
            return Some(ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                element_id,
                observed_value: "selected".to_string(),
                expected_value: Some("selected".to_string()),
            }));
        }
        if let Some(prev_ck) = before_checked {
            match after_checked {
                Some(CheckedState::Checked) if !prev_ck => {
                    return Some(ActionEffect::confirmed(ReadbackEvidence::CheckedFlipped {
                        element_id,
                        before: prev_ck,
                        after: true,
                    }));
                }
                Some(CheckedState::Unchecked) if prev_ck => {
                    return Some(ActionEffect::confirmed(ReadbackEvidence::CheckedFlipped {
                        element_id,
                        before: prev_ck,
                        after: false,
                    }));
                }
                _ => {}
            }
        }
        if before_selected == Some(true) && after_selected == Some(true) {
            return Some(ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                element_id,
                observed_value: "selected".to_string(),
                expected_value: Some("selected".to_string()),
            }));
        }
        // Live read-back proved the toggle/tab element is still alive and neither AXSelected nor
        // AXValue changed — even when AXPress returned a non-zero AXError without switching state.
        if after_selected == Some(false) || after_checked.is_some() {
            return Some(ActionEffect::suspected_noop(
                "AXPress did not change checkbox/radio/tab state on live read-back",
            ));
        }
        return Some(ActionEffect::unverifiable("AXPress dispatched but checkbox/tab state could not be read back"));
    }

    let after_val = copy_ax_string(el, "AXValue");
    if after_val != before_val
        && let Some(observed) = after_val
    {
        return Some(ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
            element_id,
            observed_value: observed,
            expected_value: None,
        }));
    }

    let after_focused = copy_ax_bool_or_int(el, "AXFocused").unwrap_or(false);
    if !before_focused && after_focused {
        return Some(ActionEffect::confirmed(ReadbackEvidence::FocusChanged {
            element_id: Some(element_id),
            observed_role: Some(role.to_string()),
            observed_label: copy_ax_string(el, "AXTitle"),
        }));
    }

    if ambiguous {
        return Some(ActionEffect::unverifiable(format!(
            "AXPress returned AXError {rc}; refusing pointer fallback to avoid double-trigger"
        )));
    }
    Some(ActionEffect::unverifiable(
        "AXPress dispatched; element exposes no post-press value or focus transition to verify",
    ))
}

fn perform_ax_set_value(el: AXUIElementRef, element_id: u32, value: &str, mode: DeliveryMode) -> ActionEffect {
    if let Err(eff) = check_live_element(el, mode) {
        return eff;
    }
    if !is_attr_settable(el, "AXValue") {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            format!("element [{element_id}] AXValue attribute is not settable"),
        );
    }
    let before_val = copy_ax_string(el, "AXValue");
    let (Some(attr), Some(cf_val)) = (cf_string("AXValue"), cf_string(value)) else {
        return ActionEffect::refused(RefusalCode::InvalidAction, "failed to allocate CFString");
    };
    if let Err(eff) = check_fence() {
        return eff;
    }
    set_ax_timeout_secs(el, DISPATCH_MUTATE_TIMEOUT_SECS);
    // SAFETY: `el`, `attr`, and `cf_val` are valid live CF objects.
    let rc = unsafe { AXUIElementSetAttributeValue(el, attr.as_ptr(), cf_val.as_ptr()) };
    set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    if rc == K_AX_ERROR_INVALID_UI_ELEMENT {
        return ActionEffect::refused(
            RefusalCode::StaleElement,
            format!(
                "element [{element_id}] became invalid during AXSetValue (kAXErrorInvalidUIElement / AXError {rc})"
            ),
        );
    }
    if rc != K_AX_ERROR_SUCCESS && rc != K_AX_ERROR_CANNOT_COMPLETE {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            format!("AXSetValue failed with AXError {rc}"),
        );
    }
    let matches_want = |obs: &str| {
        obs == value || (before_val.as_deref() != Some(obs) && super::verify::values_format_equivalent(value, obs))
    };
    // A remote renderer can acknowledge AXSetValue before publishing its new accessibility value,
    // or a React controlled input can snap back on its next render frame. Poll up to 120 ms and
    // verify once after a 25 ms settle to catch immediate controlled-input reversion.
    let readback_deadline = Instant::now() + Duration::from_millis(120);
    let mut attempt = 0u32;
    let mut observed = loop {
        if check_fence().is_err() {
            set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
            return ActionEffect::unverifiable("AXSetValue dispatched before its lease was revoked");
        }
        let remaining = readback_deadline.saturating_duration_since(Instant::now());
        set_ax_timeout_secs(el, remaining.as_secs_f32().max(0.001));
        let obs = copy_ax_string(el, "AXValue");
        let remaining = readback_deadline.saturating_duration_since(Instant::now());
        if obs.as_deref().is_some_and(matches_want) || remaining.is_zero() {
            break obs;
        }
        attempt += 1;
        thread::sleep(remaining.min(Duration::from_millis(15)));
    };
    if attempt == 0 && observed.as_deref().is_some_and(matches_want) && check_fence().is_ok() {
        thread::sleep(Duration::from_millis(25));
        set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
        if let Some(recheck) = copy_ax_string(el, "AXValue") {
            observed = Some(recheck);
        }
    }
    set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    match observed {
        Some(observed) if matches_want(&observed) => {
            // Focus single-line inputs (e.g. address bars, spreadsheet Name Boxes, search fields)
            // after confirmed AXSetValue so a follow-up `press("Enter")` submits this field rather
            // than the previously focused control. Best-effort and strictly in-window (no activation).
            if check_fence().is_ok()
                && !value.contains('\n')
                && matches!(
                    copy_ax_string(el, "AXRole").as_deref(),
                    Some("AXComboBox" | "AXTextField" | "AXSearchField" | "AXTextArea")
                )
                && is_attr_settable(el, "AXFocused")
                && let Some(focus_attr) = cf_string("AXFocused")
            {
                // SAFETY: `el`, `focus_attr`, and `kCFBooleanTrue` are valid live CF objects.
                let _ = unsafe { AXUIElementSetAttributeValue(el, focus_attr.as_ptr(), kCFBooleanTrue) };
            }
            ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                element_id,
                observed_value: observed,
                expected_value: Some(value.to_string()),
            })
        }
        Some(observed) => {
            ActionEffect::suspected_noop(format!("AXSetValue returned success, but read-back returned \"{observed}\""))
        }
        None => ActionEffect::unverifiable("AXSetValue dispatched but AXValue was not readable"),
    }
}

fn web_popup_host(el: AXUIElementRef, role: &str) -> Result<Option<CfRef>, ActionEffect> {
    if role != "AXPopUpButton" {
        return Ok(None);
    }
    let unknown =
        || ActionEffect::refused(RefusalCode::StaleSnapshot, "Cannot identify the dropdown host. Read it again.");
    let Some(area) = web_area(el).map_err(|()| unknown())? else {
        return Ok(None);
    };
    if copy_ax_string(el, "AXPopupValue").as_deref() != Some("menu") {
        return Err(unknown());
    }
    copy_ax_element(area.as_ptr(), "AXParent")
        .filter(|parent| copy_ax_string(parent.as_ptr(), "AXRole").as_deref() == Some("AXScrollArea"))
        .map(Some)
        .ok_or_else(unknown)
}

const WEB_SELECT_TYPEAHEAD_RESET: Duration = Duration::from_millis(1_050);

fn last_web_select_times() -> &'static Mutex<HashMap<(u32, u32), Instant>> {
    static TIMES: OnceLock<Mutex<HashMap<(u32, u32), Instant>>> = OnceLock::new();
    TIMES.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Extract the leading non-space, non-colon type-ahead prefix for a web `<select>`.
#[must_use]
fn web_select_typeahead_prefix(want: &str) -> &str {
    want.split([' ', ':']).next().unwrap_or("")
}

/// The option picked is the one wanted: the same words, or one is the start of the other up to a separator
/// (`"Family"` for `"Family, $22"`, and `"RWC-184: Overlay…"` for `"RWC-184"`).
#[must_use]
fn web_select_matches_want(obs: &str, want: &str) -> bool {
    let (obs, want) = (obs.trim(), want.trim());
    let (short, long) = if obs.len() <= want.len() { (obs, want) } else { (want, obs) };
    if short.is_empty() || !long.is_char_boundary(short.len()) {
        return false;
    }
    let (head, tail) = long.split_at(short.len());
    head.eq_ignore_ascii_case(short)
        && (tail.is_empty() || short.len() >= 2 && tail.starts_with([':', ',', ' ', '\u{2013}', '\u{2014}', '(', '/']))
}

/// Non-raising background `<select>` selection inside an `AXWebArea`: focuses via `AXFocused = true`
/// inside `BackgroundFocusScope` and posts non-space type-ahead prefix keystrokes via `CGEventPostToPid`.
/// Never expands the dropdown or sends space (which can pop open a focus-stealing layer-101 NSMenu).
fn select_web_popup_background(
    el: AXUIElementRef,
    element_id: u32,
    want: &str,
    raw_value: &str,
    before_val: Option<&str>,
    pid: u32,
    window_id: u64,
) -> ActionEffect {
    let prefix = web_select_typeahead_prefix(want);
    if prefix.is_empty() || want.chars().any(char::is_control) {
        return ActionEffect::refused(
            RefusalCode::InvalidAction,
            "web dropdown option must start with printable non-space text",
        );
    }
    if copy_ax_bool_or_int(el, "AXExpanded") == Some(true) {
        cancel_open_popup(None, el);
        if copy_ax_bool_or_int(el, "AXExpanded") == Some(true) {
            return ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                "Close the existing menu before selecting.",
            );
        }
    }
    if !super::keyboard::background_key_focus_available() {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "this macOS build cannot preserve user keyboard focus for background web dropdown selection",
        );
    }
    let _scope = match super::focus::BackgroundFocusScope::enter(pid, window_id, true) {
        Ok(scope) => scope,
        Err(eff) => return eff,
    };
    let _z_guard = _scope.start_popup_z_order_guard();
    for attempt in 0..4 {
        if let Err(eff) = check_fence() {
            return eff;
        }
        if attempt > 0 {
            thread::sleep(Duration::from_millis(25));
            if let Err(eff) = check_fence() {
                return eff;
            }
        }
        if copy_ax_bool_or_int(el, "AXFocused") != Some(true) {
            let _ = try_focus_element_background(el);
        }
        if ax_element_pid_checked(el) == Err(K_AX_ERROR_INVALID_UI_ELEMENT) {
            return ActionEffect::refused(RefusalCode::StaleElement, format!("element [{element_id}] became invalid"));
        }
        if copy_ax_bool_or_int(el, "AXExpanded") == Some(true) {
            cancel_open_popup(None, el);
            return ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                "web dropdown expanded unexpectedly; cancelled",
            );
        }
        if let Err(eff) = check_fence() {
            return eff;
        }
        if copy_ax_bool_or_int(el, "AXFocused") == Some(true) {
            break;
        }
    }
    if copy_ax_bool_or_int(el, "AXFocused") != Some(true) {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            format!("could not focus web dropdown [{element_id}] in background mode"),
        );
    }
    thread::sleep(Duration::from_millis(25));

    let prev_at = last_web_select_times().lock().ok().and_then(|map| map.get(&(pid, element_id)).copied());
    let mut last_observed: Option<String> = None;

    for attempt in 0..2 {
        if attempt > 0 {
            let Some(prev) = prev_at else {
                break;
            };
            let wait_rem = WEB_SELECT_TYPEAHEAD_RESET.saturating_sub(prev.elapsed());
            if wait_rem.is_zero() {
                break;
            }
            let wait_deadline = Instant::now() + wait_rem;
            while Instant::now() < wait_deadline {
                if let Err(eff) = check_fence() {
                    return eff;
                }
                thread::sleep(wait_deadline.saturating_duration_since(Instant::now()).min(Duration::from_millis(25)));
            }
        }
        for (idx, ch) in prefix.chars().enumerate() {
            if idx > 0 {
                thread::sleep(Duration::from_millis(5));
            }
            if let Err(eff) = super::keyboard::post_text_char(pid, window_id, DeliveryMode::Background, ch) {
                return eff;
            }
        }
        if let Ok(mut map) = last_web_select_times().lock() {
            if map.len() > 64 {
                map.retain(|_, ts| ts.elapsed() < Duration::from_secs(10));
            }
            map.insert((pid, element_id), Instant::now());
        }

        let deadline = Instant::now() + Duration::from_millis(250);
        loop {
            if copy_ax_bool_or_int(el, "AXExpanded") == Some(true) {
                cancel_open_popup(None, el);
                return ActionEffect::refused(
                    RefusalCode::BackgroundUnavailable,
                    "web dropdown expanded during background selection; cancelled to preserve user focus",
                );
            }
            if let Some(obs) = copy_ax_string(el, "AXValue") {
                if web_select_matches_want(&obs, want) && copy_ax_bool_or_int(el, "AXExpanded") != Some(true) {
                    return ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                        element_id,
                        observed_value: obs,
                        expected_value: Some(raw_value.to_string()),
                    });
                }
                last_observed = Some(obs);
            }
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() || check_fence().is_err() {
                break;
            }
            thread::sleep(rem.min(Duration::from_millis(10)));
        }
        if last_observed.as_deref() != before_val {
            break;
        }
    }
    if copy_ax_bool_or_int(el, "AXExpanded") == Some(true) {
        cancel_open_popup(None, el);
    }
    if ax_element_pid_checked(el) == Err(K_AX_ERROR_INVALID_UI_ELEMENT) {
        return ActionEffect::refused(RefusalCode::StaleElement, format!("element [{element_id}] became invalid"));
    }
    if last_observed.as_deref() != before_val
        && let Some(obs) = last_observed
    {
        return ActionEffect::partial(
            1,
            format!(
                "web dropdown [{element_id}] changed to {:?} instead of {:?}; inspect before retrying",
                plain_label(&obs, 64),
                plain_label(want, 64)
            ),
        );
    }
    ActionEffect::refused(
        RefusalCode::InvalidAction,
        format!(
            "option \"{}\" could not be selected on web dropdown [{element_id}] (current: {:?})",
            plain_label(want, 64),
            last_observed.as_deref().unwrap_or("")
        ),
    )
}

/// Idempotent stateful expand/collapse transition using live `AXExpanded` read-back.
fn perform_set_expanded(
    el: AXUIElementRef,
    element_id: u32,
    desired: bool,
    mode: DeliveryMode,
    role: &str,
) -> ActionEffect {
    let expected = if desired { "expanded" } else { "collapsed" };
    let Some(before) = copy_ax_bool_or_int(el, "AXExpanded") else {
        let code = if ax_element_pid_checked(el) == Err(K_AX_ERROR_INVALID_UI_ELEMENT) {
            RefusalCode::StaleElement
        } else {
            RefusalCode::BackgroundUnavailable
        };
        return ActionEffect::refused(code, format!("element [{element_id}] exposes no live AXExpanded state"));
    };
    if before == desired {
        return ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
            element_id,
            observed_value: expected.to_string(),
            expected_value: Some(expected.to_string()),
        });
    }
    if desired && mode == DeliveryMode::Background && role == "AXPopUpButton" && matches!(web_area(el), Ok(Some(_))) {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "Expanding a web dropdown opens a modal popup that can divert typing. Use select(ref, value) or foreground().",
        );
    }
    let mut rc = K_AX_ERROR_ATTRIBUTE_UNSUPPORTED;
    if is_attr_settable(el, "AXExpanded")
        && let Some(attr) = cf_string("AXExpanded")
    {
        if let Err(eff) = check_fence() {
            return eff;
        }
        set_ax_timeout_secs(el, DISPATCH_MUTATE_TIMEOUT_SECS);
        // SAFETY: `el`, `attr`, and the CFBoolean constant are valid live CF objects.
        rc = unsafe {
            let val = if desired { kCFBooleanTrue } else { kCFBooleanFalse };
            AXUIElementSetAttributeValue(el, attr.as_ptr(), val)
        };
        set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    }
    if action_definitely_unrun(rc) {
        let Some(act) = cf_string("AXPress") else {
            return ActionEffect::refused(RefusalCode::InvalidAction, "failed to allocate AXPress action name");
        };
        if let Err(eff) = check_fence() {
            return eff;
        }
        set_ax_timeout_secs(el, DISPATCH_MUTATE_TIMEOUT_SECS);
        // SAFETY: `el` and `act` are valid live CF objects.
        rc = unsafe { AXUIElementPerformAction(el, act.as_ptr()) };
        set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
        if action_definitely_unrun(rc) {
            return ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                format!("AXExpanded set and AXPress both failed (AXError {rc})"),
            );
        }
    }
    match poll_expanded_state_change(el, desired, 120) {
        Some(after) if after == desired => ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
            element_id,
            observed_value: expected.to_string(),
            expected_value: Some(expected.to_string()),
        }),
        Some(_) if rc != K_AX_ERROR_SUCCESS => {
            ActionEffect::unverifiable("expand/collapse returned an error; state transition unverifiable")
        }
        Some(_) => {
            ActionEffect::suspected_noop(format!("expand/collapse dispatched but element did not become {expected}"))
        }
        None => ActionEffect::unverifiable("expand/collapse dispatched but AXExpanded could not be read back"),
    }
}

fn read_option_label(el: AXUIElementRef) -> Option<String> {
    for attr in ["AXTitle", "AXValue", "AXDescription"] {
        if let Some(val) = copy_ax_string(el, attr) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn menu_items(menu: AXUIElementRef, pid: u32) -> Vec<(CfRef, String)> {
    copy_ax_element_array_paged(menu, "AXChildren", 65)
        .into_iter()
        .filter(|item| ax_element_pid(item.as_ptr()) == Some(pid))
        .filter_map(|item| read_option_label(item.as_ptr()).map(|label| (item, label)))
        .collect()
}

fn collect_popup_option_items(el: AXUIElementRef, pid: u32) -> (Option<CfRef>, Vec<(CfRef, String)>) {
    let mut menu_container: Option<CfRef> = None;
    let mut direct_items: Vec<(CfRef, String)> = Vec::new();
    for child in copy_ax_element_array_paged(el, "AXChildren", 65) {
        if ax_element_pid(child.as_ptr()) != Some(pid) {
            continue;
        }
        let role = copy_ax_string(child.as_ptr(), "AXRole").unwrap_or_default();
        if matches!(role.as_str(), "AXMenu" | "AXList" | "AXTable") {
            let items = menu_items(child.as_ptr(), pid);
            if !items.is_empty() {
                return (Some(child), items);
            }
            menu_container.get_or_insert(child);
        } else if role == "AXScrollArea" {
            for sub in copy_ax_element_array_paged(child.as_ptr(), "AXChildren", 8) {
                if ax_element_pid(sub.as_ptr()) != Some(pid) {
                    continue;
                }
                let sub_role = copy_ax_string(sub.as_ptr(), "AXRole").unwrap_or_default();
                if matches!(sub_role.as_str(), "AXList" | "AXTable" | "AXMenu") {
                    let items = menu_items(sub.as_ptr(), pid);
                    if !items.is_empty() {
                        return (Some(sub), items);
                    }
                }
            }
        } else if matches!(role.as_str(), "AXMenuItem" | "AXStaticText" | "AXRow")
            && let Some(label) = read_option_label(child.as_ptr())
        {
            direct_items.push((child, label));
        }
    }
    (menu_container, direct_items)
}

fn cancel_open_popup(menu_el: Option<&CfRef>, control_el: AXUIElementRef) {
    let Some(cancel) = cf_string("AXCancel") else {
        return;
    };
    if let Some(menu) = menu_el {
        set_ax_timeout_secs(menu.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
        // SAFETY: `menu` and `cancel` are live CF objects.
        let rc = unsafe { AXUIElementPerformAction(menu.as_ptr(), cancel.as_ptr()) };
        if !action_definitely_unrun(rc) {
            poll_expanded_state_change(control_el, false, 450);
            return;
        }
    }
    set_ax_timeout_secs(control_el, DISPATCH_READ_TIMEOUT_SECS);
    // SAFETY: `control_el` and `cancel` are live CF objects.
    unsafe {
        let _ = AXUIElementPerformAction(control_el, cancel.as_ptr());
    }
}

pub(super) fn perform_select_option(
    el: AXUIElementRef,
    element_id: u32,
    value: &str,
    mode: DeliveryMode,
    pid: u32,
    window_id: u64,
) -> ActionEffect {
    let role = match check_live_element(el, mode) {
        Ok(role) => role,
        Err(eff) => return eff,
    };
    let want = value.trim();
    let read_value = || {
        copy_ax_string(el, "AXValue")
            .or_else(|| if role == "AXPopUpButton" { None } else { copy_ax_string(el, "AXTitle") })
    };
    let before_val = read_value();
    if let Some(current) = &before_val
        && !want.is_empty()
        && current.trim().eq_ignore_ascii_case(want)
        && copy_ax_bool_or_int(el, "AXExpanded") != Some(true)
    {
        return ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
            element_id,
            observed_value: current.clone(),
            expected_value: Some(value.to_string()),
        });
    }
    if mode == DeliveryMode::Background && role == "AXPopUpButton" {
        match web_area(el) {
            Ok(Some(_)) => {
                return select_web_popup_background(el, element_id, want, value, before_val.as_deref(), pid, window_id);
            }
            Ok(None) => {}
            Err(()) => {
                let code = if ax_element_pid_checked(el) == Err(K_AX_ERROR_INVALID_UI_ELEMENT) {
                    RefusalCode::StaleElement
                } else {
                    RefusalCode::StaleSnapshot
                };
                return ActionEffect::refused(code, "Cannot identify the dropdown host. Read it again.");
            }
        }
    }
    let host = match web_popup_host(el, &role) {
        Ok(host) => host,
        Err(effect) => return effect,
    };
    if !want.is_empty() && host.is_none() && is_attr_settable(el, "AXValue") {
        return perform_ax_set_value(el, element_id, value, mode);
    }

    let scope = match background_scope(mode, pid, window_id, false) {
        Ok(scope) => scope,
        Err(eff) => return eff,
    };
    let _popup_z_guard = scope.as_ref().and_then(super::focus::BackgroundFocusScope::start_popup_z_order_guard);

    let (mut menu_el, mut items) = collect_popup_option_items(el, pid);
    let mut opener_thread: Option<thread::JoinHandle<bool>> = None;
    if let Some(parent) = &host {
        let menus = || {
            copy_ax_element_array_paged(parent.as_ptr(), "AXChildren", 8).into_iter().filter(|node| {
                ax_element_pid(node.as_ptr()) == Some(pid)
                    && copy_ax_string(node.as_ptr(), "AXRole").as_deref() == Some("AXMenu")
            })
        };
        if menus().next().is_some() || copy_ax_bool_or_int(el, "AXExpanded") != Some(false) {
            return ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                "Close the existing menu before selecting.",
            );
        }
        if items.len() != 1
            || copy_ax_bool_or_int(items[0].0.as_ptr(), "AXSelected") != Some(true)
            || copy_ax_string(items[0].0.as_ptr(), "AXRole").as_deref() != Some("AXMenuItem")
        {
            return ActionEffect::refused(RefusalCode::BackgroundUnavailable, "Cannot identify the selected option.");
        }
        let expanded = perform_set_expanded(el, element_id, true, mode, &role);
        if !expanded.is_confirmed() {
            return expanded;
        }
        let mut opened = menus();
        menu_el = opened.next();
        items = menu_el.as_ref().map(|menu| menu_items(menu.as_ptr(), pid)).unwrap_or_default();
        let labels = collect_popup_option_items(el, pid).1;
        if opened.next().is_some() || !labels.iter().map(|item| &item.1).eq(items.iter().map(|item| &item.1)) {
            cancel_open_popup(menu_el.as_ref(), el);
            return ActionEffect::refused(
                RefusalCode::StaleSnapshot,
                "Popup choices do not match the control. Read it again.",
            );
        }
    } else if items.is_empty() {
        // AppKit NSPopUpButton enters modal NSMenu tracking synchronously inside AXShowMenu/AXPress.
        // Dispatch AXShowMenu on a short-lived worker thread while `_popup_z_guard` keeps the user's
        // frontmost window on top within ~1ms, and press the target AXMenuItem as soon as the menu opens.
        if let Err(eff) = check_fence() {
            return eff;
        }
        if let Some(el_owned) = CfRef::retain_borrowed(el) {
            opener_thread = thread::Builder::new()
                .name("computah-popup-open".to_string())
                .spawn(move || {
                    for action_name in ["AXShowMenu", "AXPress"] {
                        let Some(cf_act) = cf_string(action_name) else {
                            continue;
                        };
                        set_ax_timeout_secs(el_owned.as_ptr(), 0.35);
                        // SAFETY: `el_owned` and `cf_act` are valid owned live CF objects.
                        let rc = unsafe { AXUIElementPerformAction(el_owned.as_ptr(), cf_act.as_ptr()) };
                        set_ax_timeout_secs(el_owned.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
                        if !action_definitely_unrun(rc) {
                            return true;
                        }
                    }
                    false
                })
                .ok();
        }
        let deadline = Instant::now() + Duration::from_millis(750);
        loop {
            if let Err(eff) = check_fence() {
                cancel_open_popup(menu_el.as_ref(), el);
                return eff;
            }
            let (found_menu, found_items) = collect_popup_option_items(el, pid);
            if found_menu.is_some() {
                menu_el = found_menu;
            }
            if !found_items.is_empty() {
                items = found_items;
                break;
            }
            if opener_thread.as_ref().is_some_and(thread::JoinHandle::is_finished)
                && let Some(h) = opener_thread.take()
                && !h.join().unwrap_or(false)
            {
                return ActionEffect::refused(
                    RefusalCode::BackgroundUnavailable,
                    format!("element [{element_id}] supports neither AXValue assignment nor popup menu actions"),
                );
            }
            if Instant::now() >= deadline {
                break;
            }
            thread::sleep(Duration::from_millis(3));
        }
    }

    if items.is_empty() || items.len() > 64 {
        cancel_open_popup(menu_el.as_ref(), el);
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "Could not verify the full menu (1–64 choices).",
        );
    }

    let exact = items.iter().any(|(_, label)| label == want);
    let mut matches =
        items.iter().filter(|(_, label)| if exact { label == want } else { label.eq_ignore_ascii_case(want) });
    let Some((chosen_el, chosen_label)) = matches.next() else {
        cancel_open_popup(menu_el.as_ref(), el);
        let available: Vec<String> = items.iter().take(20).map(|(_, l)| plain_label(l, 48)).collect();
        return ActionEffect::refused(
            RefusalCode::InvalidAction,
            format!(
                "option \"{}\" not found on element [{element_id}]; available: {}",
                plain_label(want, 64),
                available.join(", ")
            ),
        );
    };
    if matches.next().is_some() {
        cancel_open_popup(menu_el.as_ref(), el);
        return ActionEffect::refused(
            RefusalCode::InvalidAction,
            "Multiple options match that label. Inspect the menu before choosing.",
        );
    }
    if copy_ax_bool_or_int(chosen_el.as_ptr(), "AXEnabled") == Some(false)
        || read_option_label(chosen_el.as_ptr()).as_ref() != Some(chosen_label)
        || (host.is_some()
            && (copy_ax_string(el, "AXValue") != before_val
                || copy_ax_string(chosen_el.as_ptr(), "AXRole").as_deref() != Some("AXMenuItem")))
    {
        cancel_open_popup(menu_el.as_ref(), el);
        return ActionEffect::refused(RefusalCode::StaleSnapshot, "Option disabled or selection changed. Read again.");
    }
    if let Err(eff) = check_live_element(chosen_el.as_ptr(), mode).and_then(|_| check_fence()) {
        cancel_open_popup(menu_el.as_ref(), el);
        if eff.refusal_code() == Some(RefusalCode::StaleElement) {
            return ActionEffect::refused(RefusalCode::StaleSnapshot, "Option changed. Read the control again.");
        }
        return eff;
    }

    let mut press_rc = K_AX_ERROR_ACTION_UNSUPPORTED;
    for act_name in ["AXPress", "AXPick"] {
        let Some(cf_act) = cf_string(act_name) else {
            continue;
        };
        set_ax_timeout_secs(chosen_el.as_ptr(), DISPATCH_MUTATE_TIMEOUT_SECS);
        // SAFETY: `chosen_el` and `cf_act` are live CF objects.
        press_rc = unsafe { AXUIElementPerformAction(chosen_el.as_ptr(), cf_act.as_ptr()) };
        set_ax_timeout_secs(chosen_el.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
        if !action_definitely_unrun(press_rc) {
            break;
        }
    }
    if press_rc != K_AX_ERROR_SUCCESS && press_rc != K_AX_ERROR_CANNOT_COMPLETE {
        cancel_open_popup(menu_el.as_ref(), el);
        if !action_definitely_unrun(press_rc) {
            return ActionEffect::unverifiable(format!(
                "Selection returned AXError {press_rc}. Check the value before continuing."
            ));
        }
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            format!("selecting option \"{}\" failed with AXError {press_rc}", plain_label(chosen_label, 48)),
        );
    }

    let readback_deadline = Instant::now() + Duration::from_millis(400);
    let mut last_observed: Option<String> = None;
    loop {
        if let Some(observed) = read_value() {
            if observed.trim() == chosen_label {
                if let Some(h) = opener_thread.take() {
                    drop(h.join());
                }
                // Wait briefly for the transient NSMenu AX children to finish tearing down while
                // the background focus / Z-order guards remain active so immediate post-action
                // readback does not index stale AXMenuItem nodes.
                let close_deadline = Instant::now() + Duration::from_millis(300);
                let still_open = || match &host {
                    Some(_) => copy_ax_bool_or_int(el, "AXExpanded") != Some(false),
                    None => !collect_popup_option_items(el, pid).1.is_empty(),
                };
                while still_open() && check_fence().is_ok() {
                    let rem = close_deadline.saturating_duration_since(Instant::now());
                    if rem.is_zero() {
                        break;
                    }
                    thread::sleep(rem.min(Duration::from_millis(10)));
                }
                if host.is_some() && still_open() {
                    return ActionEffect::unverifiable(
                        "Selection dispatched, but menu dismissal could not be verified.",
                    );
                }
                last_observed = read_value();
                break;
            }
            last_observed = Some(observed);
        }
        if Instant::now() >= readback_deadline {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    if let Some(h) = opener_thread.take() {
        drop(h.join());
    }

    if let Some(observed) = last_observed {
        if observed.trim() != chosen_label {
            return ActionEffect::suspected_noop(format!(
                "requested option {:?} but the control shows {:?}; inspect it before retrying",
                plain_label(chosen_label, 48),
                plain_label(&observed, 48)
            ));
        }
        return ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
            element_id,
            observed_value: observed,
            expected_value: Some(value.to_string()),
        });
    }
    ActionEffect::unverifiable(format!(
        "selected option \"{}\" on element [{element_id}]; read-back unavailable",
        plain_label(chosen_label, 48)
    ))
}

#[cfg(test)]
mod tests {
    use super::{
        is_background_popup_trigger_role, is_semantic_press_role, web_select_matches_want, web_select_typeahead_prefix,
    };

    #[test]
    fn web_select_prefix_and_token_match_accepts_suffixed_labels_and_rejects_mismatches() {
        assert_eq!(web_select_typeahead_prefix("RWC-184: Overlay inspector"), "RWC-184");
        assert_eq!(web_select_typeahead_prefix("Duplicate"), "Duplicate");
        assert!(web_select_matches_want("Duplicate", "duplicate"));
        assert!(web_select_matches_want("RWC-184", "RWC-184: Overlay inspector opens without an active panel"));
        assert!(web_select_matches_want("Navy", "Navy (Default)"));
        assert!(web_select_matches_want("Family, $22", "Family"));
        assert!(!web_select_matches_want("Familyhood", "Family"));
        assert!(!web_select_matches_want("Release", "Research"));
        assert!(!web_select_matches_want("R", "RWC-184"));
        assert!(!web_select_matches_want("RWC", "RWC-184"));
    }

    #[test]
    fn a_scroll_step_is_a_sixth_of_the_view_and_stops_at_both_ends() {
        use super::scrolled_to;
        let near = |got: Option<f64>, want: f64| got.is_some_and(|got| (got - want).abs() < 1e-9);
        // 160 points of 2,560 show: six steps move the content by exactly one view.
        assert!(near(scrolled_to(0.0, 6.0, 160.0, 2_560.0), 160.0 / 2_400.0));
        assert!(near(scrolled_to(0.5, -3.0, 160.0, 2_560.0), 0.5 - 80.0 / 2_400.0));
        assert!(near(scrolled_to(0.01, -3.0, 160.0, 2_560.0), 0.0));
        assert!(near(scrolled_to(0.99, 50.0, 160.0, 2_560.0), 1.0));
        for content in [0.0, 100.0, 160.0] {
            assert_eq!(scrolled_to(0.0, 3.0, 160.0, content), None, "nothing is hidden in {content}");
        }
    }

    #[test]
    fn semantic_press_is_restricted_to_pressable_controls() {
        assert!(is_semantic_press_role("AXButton"));
        assert!(is_semantic_press_role("AXCheckBox"));
        assert!(is_semantic_press_role("AXRadioButton"));
        assert!(is_semantic_press_role("AXMenuItem"));
        assert!(!is_semantic_press_role("AXPopUpButton"));
        assert!(!is_semantic_press_role("AXMenuButton"));
        assert!(is_background_popup_trigger_role("AXPopUpButton"));
        assert!(is_background_popup_trigger_role("AXMenuButton"));
        assert!(!is_background_popup_trigger_role("AXButton"));
        assert!(!is_semantic_press_role("AXTextField"));
        assert!(!is_semantic_press_role("AXTextArea"));
        assert!(!is_semantic_press_role("AXRow"));
        assert!(!is_semantic_press_role("AXCell"));
        assert!(!is_semantic_press_role("AXGroup"));
        assert!(!is_semantic_press_role("AXStaticText"));
    }
}
