//! macOS semantic Accessibility actions: picking from a dropdown at a point, and everything done to a control of a
//! window on another desktop ([`act_on_element`]). Each AX mutation passes the revocation fence.

#![allow(unsafe_code, reason = "isolated macOS Accessibility action dispatch FFI")]

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use crate::driver::ActionContext;
use crate::policy::plain_label;
use crate::protocol::{ActionKind, DeliveryMode, ElementSummary, MouseButton, Rect, ScrollDirection};
use crate::receipt::{ActionEffect, ReadbackEvidence, RefusalCode};

use super::ax::{RetainedElement, attached_sheet_window_ids, element_window_id, find_ax_window, text_stamp};
use super::ax_filters::{
    CheckedState, ancestors, ax_app, ax_element_pid, ax_element_pid_checked, ax_hit, ax_perform, copy_ax_bool_or_int,
    copy_ax_checked_state, copy_ax_element_array_paged, copy_ax_f64, copy_ax_parent, copy_ax_string,
    copy_ax_ui_element, is_attr_settable, is_same, read_element_bounds, set_ax_attr, set_ax_timeout_secs, set_ax_true,
};
use super::ax_security::{check_live_element, rebind_stale_ax_element};
use super::capture::{find_nonnegative_layer_window_by_id, query_above_window_records};
use super::cf_helpers::{cf_array_from_refs, cf_number_from_f64, cf_string, frontmost_application_pid};
use super::fence::{active_fence, check_fence};
use super::ffi::{
    AXUIElementRef, CfRef, K_AX_ERROR_ACTION_UNSUPPORTED, K_AX_ERROR_ATTRIBUTE_UNSUPPORTED, K_AX_ERROR_CANNOT_COMPLETE,
    K_AX_ERROR_INVALID_UI_ELEMENT, K_AX_ERROR_NOT_IMPLEMENTED, K_AX_ERROR_SUCCESS,
};
use super::focus::{MakeKeyState, restore_user_z_order_if_jumped};
use super::input::background_scope;
use super::keyboard::post_unicode_text;

const DISPATCH_READ_TIMEOUT_SECS: f32 = 0.25;
const DISPATCH_MUTATE_TIMEOUT_SECS: f32 = 1.0;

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

/// Changes something through `el`: the fence first, then `change` with time to finish. Returns its `AXError`.
fn mutate(el: AXUIElementRef, change: impl FnOnce() -> i32) -> Result<i32, ActionEffect> {
    check_fence()?;
    set_ax_timeout_secs(el, DISPATCH_MUTATE_TIMEOUT_SECS);
    let rc = change();
    set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    Ok(rc)
}

/// Reads until `done` or `limit` is up. The last thing read, whatever it was.
fn poll<T>(limit: Duration, every: Duration, read: impl Fn() -> T, done: impl Fn(&T) -> bool) -> T {
    let deadline = Instant::now() + limit;
    loop {
        let seen = read();
        let left = deadline.saturating_duration_since(Instant::now());
        if done(&seen) || left.is_zero() || check_fence().is_err() {
            return seen;
        }
        thread::sleep(left.min(every));
    }
}

fn holds_value(element_id: u32, observed: String, wanted: Option<&str>) -> ActionEffect {
    ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
        element_id,
        observed_value: observed,
        expected_value: wanted.map(ToString::to_string),
    })
}

fn is_selected(element_id: u32) -> ActionEffect {
    holds_value(element_id, "selected".to_string(), Some("selected"))
}

fn became_invalid(element_id: u32) -> ActionEffect {
    ActionEffect::refused(RefusalCode::StaleElement, format!("element [{element_id}] became invalid"))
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
    let Some(value) = to.and_then(cf_number_from_f64) else {
        return off_space_refusal("what is there gives no length to scroll through");
    };
    let rc = match mutate(bar.as_ptr(), || set_ax_attr(bar.as_ptr(), "AXValue", value.as_ptr())) {
        Ok(rc) => rc,
        Err(eff) => return eff,
    };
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
fn rebind(ctx: &ActionContext<'_>, summary: &ElementSummary) -> Result<Option<(CfRef, String)>, ActionEffect> {
    // Only a control the look gave a place can be named at all.
    let Some(bounds) = summary.bounds else { return Ok(None) };
    let pt = ctx.resolved_point.unwrap_or(bounds.center());
    let (pid, window) = (ctx.lease.app.pid, ctx.snapshot.window_id);
    let find = || rebind_stale_ax_element(pid, window, pt, bounds, &summary.role, &summary.label, ctx.delivery_mode);
    let mut found = find()?;
    if found.is_none() {
        thread::sleep(Duration::from_millis(35));
        found = find()?;
    }
    if let Some((fresh, _)) = &found {
        set_ax_timeout_secs(fresh.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
    }
    Ok(found)
}

/// The control's live handle and role, checked against policy as it is now.
fn resolve(
    ctx: &ActionContext<'_>,
    item: &RetainedElement,
    summary: &ElementSummary,
) -> Result<(CfRef, String), ActionEffect> {
    // The observe walk can leave a timeout as low as 1 ms behind.
    set_ax_timeout_secs(item.handle.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
    let (live, role) = match check_live_element(item.handle.as_ptr(), ctx.delivery_mode) {
        Ok(role) => (item.handle.clone(), role),
        Err(eff) if eff.refusal_code() == Some(RefusalCode::StaleElement) => rebind(ctx, summary)?.ok_or(eff)?,
        Err(eff) => return Err(eff),
    };
    if let Some(expected) = item.table_stamp {
        let deadline = Instant::now() + Duration::from_millis(80);
        let table = match role.as_str() {
            "AXTextField" => ancestors(live.as_ptr(), deadline).take(8).find(|parent| {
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
    make_key: &MakeKeyState,
) -> ActionEffect {
    let Some(item) = item else {
        return ActionEffect::refused(RefusalCode::StaleElement, super::missing_handle(summary.element_id));
    };
    let act = || -> Result<ActionEffect, ActionEffect> {
        check_fence()?;
        let (el, role) = resolve(ctx, item, summary)?;
        check_element_not_occluded_by_modal(&el, summary.element_id, &role, ctx)?;
        if let ActionKind::Scroll { direction, amount, .. } = ctx.kind {
            return Ok(scroll_by_bar(&el, summary.element_id, *direction, *amount));
        }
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
                    ctx.delivery_mode,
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
            && let Some((fresh, role)) = rebind(ctx, summary)?
        {
            check_element_not_occluded_by_modal(&fresh, summary.element_id, &role, ctx)?;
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
    let pid = ctx.lease.app.pid;
    let user_pid = frontmost_application_pid().filter(|&u| u != pid && u != std::process::id());
    let in_modal = role == "AXButton" && is_element_in_modal(el.as_ptr());
    let Some(effect) = press(el.as_ptr(), summary.element_id, role).unwrap_or_else(Some) else {
        // Cells and list rows take no press; their list can select them.
        let selected = (!in_table)
            .then(|| try_selection_click(el.as_ptr(), summary.element_id, &["AXTable", "AXOutline", "AXList"], 1))
            .flatten();
        return selected.unwrap_or_else(|| off_space_refusal("that control can't be pressed"));
    };
    if let Some(user) = user_pid {
        restore_user_z_order_if_jumped(user, pid);
        if in_modal && check_fence().is_ok() {
            // Dismissing an alert can bring its parent window forward on the app's next turn.
            thread::sleep(Duration::from_millis(25));
            restore_user_z_order_if_jumped(user, pid);
        }
    }
    // Some toolkits draw their own tabs and tick boxes, which take a press and do nothing.
    if matches!(effect, ActionEffect::SuspectedNoop { .. }) {
        return off_space_refusal("pressing that control changed nothing");
    }
    effect
}

/// Tick boxes, tabs and radio buttons can take a moment to show it: their state once one has changed, or after 120 ms.
fn poll_toggle_or_selected_change(
    el: AXUIElementRef,
    before_checked: Option<bool>,
    before_selected: Option<bool>,
) -> (Option<CheckedState>, Option<bool>) {
    let want_checked = before_checked.map(|prev| if prev { CheckedState::Unchecked } else { CheckedState::Checked });
    let read = || {
        (
            before_checked.and_then(|_| copy_ax_checked_state(el)),
            before_selected.and_then(|_| copy_ax_bool_or_int(el, "AXSelected")),
        )
    };
    poll(Duration::from_millis(120), Duration::from_millis(15), read, |(checked, selected)| {
        (want_checked.is_some() && *checked == want_checked)
            || (before_selected == Some(false) && *selected == Some(true))
            || (checked.is_none() && selected.is_none())
    })
}

fn poll_expanded(el: AXUIElementRef, desired: bool, limit: Duration) -> Option<bool> {
    let read = || copy_ax_bool_or_int(el, "AXExpanded");
    poll(limit, Duration::from_millis(15), read, |now| now.is_none_or(|now| now == desired))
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

/// True when `el` is, or is inside of, a sheet, a dialog or an alert.
pub(super) fn is_element_in_modal(el: AXUIElementRef) -> bool {
    let deadline = Instant::now() + Duration::from_millis(60);
    is_modal_role_or_subrole(el) || ancestors(el, deadline).take(17).any(|up| is_modal_role_or_subrole(up.as_ptr()))
}

/// The app's window with `AXModal` set, as `(window id, title)`.
fn app_modal_window(pid: u32) -> Option<(u64, String)> {
    let app_el = ax_app(pid, 0.15)?;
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

/// A press through accessibility reaches a control even under a dialog, where no person could click it. So it is refused
/// while the app has a modal window, the control's window has a sheet, or another window or a dialog in the page covers
/// it. Controls inside that dialog, and ones scrolled out of view, stay usable.
fn check_element_not_occluded_by_modal(
    element: &CfRef,
    element_id: u32,
    role: &str,
    ctx: &ActionContext<'_>,
) -> Result<(), ActionEffect> {
    let el = element.as_ptr();
    let (pid, window_id, win_bounds) = (ctx.lease.app.pid, ctx.snapshot.window_id, ctx.snapshot.window_bounds);
    let covered = |by: String| {
        Err(ActionEffect::refused(
            RefusalCode::CoveredTarget,
            format!("{role} [{element_id}] is covered by {by}; deal with that first"),
        ))
    };
    if matches!(role, "AXMenuItem" | "AXMenuBarItem" | "AXMenu" | "AXMenuBar")
        || win_bounds.width <= 0.0
        || win_bounds.height <= 0.0
        // macOS lays a small window of its own over the close, minimize and zoom buttons. It is no dialog.
        || matches!(
            copy_ax_string(el, "AXSubrole").as_deref(),
            Some("AXCloseButton" | "AXMinimizeButton" | "AXZoomButton" | "AXFullScreenButton")
        )
    {
        return Ok(());
    }
    let el_wid = element_window_id(el);
    if let Some((modal, title)) = app_modal_window(pid).filter(|(modal, _)| el_wid != Some(*modal)) {
        return covered(format!("the app's modal window {modal} (\"{title}\")"));
    }
    if is_element_in_modal(el) {
        return Ok(());
    }
    let above = |window: u64| u32::try_from(window).ok().map(query_above_window_records).unwrap_or_default();
    // Always query attached sheets directly: off-space windows and remote XPC Open/Save panels are
    // invisible to `ON_SCREEN_ABOVE_WINDOW`.
    if window_id != 0
        && let Some(&sheet) = attached_sheet_window_ids(pid, window_id).first()
        && el_wid != Some(sheet)
    {
        return covered(format!("a sheet of its window ({sheet})"));
    }
    let Some(visible) = read_element_bounds(el).and_then(|bounds| bounds.intersection(&win_bounds)) else {
        return Ok(());
    };
    let Some(hit) = ax_app(pid, 0.08).and_then(|app| ax_hit(&app, visible.center()).ok().flatten()) else {
        return Ok(());
    };
    if is_same(hit.as_ptr(), el) {
        return Ok(());
    }
    if let (Some(own), Some(other)) = (el_wid, element_window_id(hit.as_ptr()))
        && own != other
        && above(own).iter().any(|rec| u64::from(rec.window_id) == other)
        && let Ok(Some(cover)) = find_nonnegative_layer_window_by_id(pid, other)
        // Not the strip macOS lays over a window's own buttons.
        && super::capture::is_supported_cg_window(&cover)
    {
        // The suggestions under an address bar are such a window, and no reason not to type into it.
        let suggestions = matches!(ctx.kind, ActionKind::TypeText { .. })
            && matches!(role, "AXTextField" | "AXComboBox" | "AXSearchField")
            && own == window_id
            && cover.title.is_empty()
            && !is_element_in_modal(hit.as_ptr())
            && find_ax_window(pid, other).is_none_or(|popup| {
                copy_ax_bool_or_int(popup.as_ptr(), "AXModal") != Some(true)
                    && !matches!(
                        copy_ax_string(popup.as_ptr(), "AXSubrole").as_deref(),
                        Some("AXDialog" | "AXSystemDialog" | "AXSheet")
                    )
            });
        return if suggestions { Ok(()) } else { covered(format!("window {other} (\"{}\")", cover.title)) };
    }
    // Containers are never what covers a control: it is scrolled out of view, or too deep in a page to be hit.
    if matches!(
        copy_ax_string(hit.as_ptr(), "AXRole").as_deref(),
        Some("AXWindow" | "AXWebArea" | "AXScrollArea" | "AXSplitGroup")
    ) {
        return Ok(());
    }

    let deadline = Instant::now() + Duration::from_millis(120);
    let mut hit_in_modal = is_modal_role_or_subrole(hit.as_ptr());
    for up in ancestors(hit.as_ptr(), deadline).take(64) {
        if is_same(up.as_ptr(), el) {
            return Ok(());
        }
        hit_in_modal = hit_in_modal || is_modal_role_or_subrole(up.as_ptr());
    }
    let mut around = ancestors(el, deadline).take(64).peekable();
    if !hit_in_modal
        || around.peek().is_none()
        || around.any(|up| is_same(up.as_ptr(), hit.as_ptr()) || is_modal_role_or_subrole(up.as_ptr()))
    {
        return Ok(());
    }
    covered("a dialog in the page".to_string())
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
        Ok(ChildSelection::Verified) => Some(is_selected(element_id)),
        Ok(ChildSelection::Unverified(rc)) => Some(ActionEffect::Unverifiable {
            reason: format!(
                "AXSelectedChildren returned {rc}; selection unverified. Check the selection before retrying."
            ),
            delivery_uncertain: true,
        }),
        Err(effect) => Some(effect),
    }
}

/// Selects `el` through the list, table or tab group it is in, up to `max_hops` up.
fn select_child(el: AXUIElementRef, roles: &[&str], max_hops: usize) -> Result<ChildSelection, ActionEffect> {
    const ATTR: &str = "AXSelectedChildren";
    let deadline = Instant::now() + Duration::from_millis(120);
    let container = ancestors(el, deadline).take(max_hops).find(|up| {
        copy_ax_string(up.as_ptr(), "AXRole").is_some_and(|role| roles.contains(&role.as_str()))
            && is_attr_settable(up.as_ptr(), ATTR)
    });
    let Some((container, selection)) = container.zip(cf_array_from_refs(&[el])) else {
        return Ok(ChildSelection::Skipped);
    };
    let list = container.as_ptr();
    let rc = mutate(list, || set_ax_attr(list, ATTR, selection.as_ptr()))?;
    let selected = poll_toggle_or_selected_change(el, None, Some(false)).1 == Some(true)
        || copy_ax_element_array_paged(list, ATTR, 8).iter().any(|child| is_same(child.as_ptr(), el));
    Ok(if selected { ChildSelection::Verified } else { ChildSelection::Unverified(rc) })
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
    let mut raw: super::ffi::CFArrayRef = std::ptr::null();
    set_ax_timeout_secs(el, DISPATCH_READ_TIMEOUT_SECS);
    // SAFETY: `el` is a live AXUIElementRef; `raw` receives a retained CFArray of CFStrings on success.
    let rc = unsafe { super::ffi::AXUIElementCopyActionNames(el, &mut raw) };
    if rc != K_AX_ERROR_SUCCESS {
        return false;
    }
    let Some(names) = CfRef::from_owned(raw) else {
        return false;
    };
    // SAFETY: Verifies `names` is a CFArrayRef before indexing its entries.
    unsafe {
        if super::ffi::CFGetTypeID(names.as_ptr()) != super::ffi::CFArrayGetTypeID() {
            return false;
        }
        (0..super::ffi::CFArrayGetCount(names.as_ptr()).min(32)).any(|idx| {
            let name = super::ffi::CFArrayGetValueAtIndex(names.as_ptr(), idx);
            super::cf_helpers::cf_string_to_rust(name).as_deref() == Some("AXPress")
        })
    }
}

/// Attempt setting `AXFocused = true` directly on a focusable control and confirm within 80 ms.
pub(super) fn try_focus_element_background(el: AXUIElementRef) -> bool {
    is_attr_settable(el, "AXFocused")
        && mutate(el, || set_ax_true(el, "AXFocused")).is_ok_and(|rc| !action_definitely_unrun(rc))
        && poll(
            Duration::from_millis(80),
            Duration::from_millis(15),
            || copy_ax_bool_or_int(el, "AXFocused") == Some(true),
            |focused| *focused,
        )
}

/// Presses a control through accessibility and reports what changed. `None` when it takes no press.
fn press(el: AXUIElementRef, element_id: u32, role: &str) -> Result<Option<ActionEffect>, ActionEffect> {
    let pressable =
        is_semantic_press_role(role) || (matches!(web_area(el), Ok(Some(_))) && element_advertises_press(el));
    if !pressable {
        return Ok(None);
    }
    let is_tab_or_radio = role.contains("Radio") || matches!(role, "AXTab" | "AXTabButton");
    let before_checked = (role.contains("CheckBox") || role.contains("Radio"))
        .then(|| copy_ax_checked_state(el))
        .flatten()
        .filter(|state| *state != CheckedState::Mixed)
        .map(|state| state == CheckedState::Checked);
    let before_selected = if is_tab_or_radio { copy_ax_bool_or_int(el, "AXSelected") } else { None };
    let before_val = copy_ax_string(el, "AXValue");
    let before_focused = copy_ax_bool_or_int(el, "AXFocused").unwrap_or(false);

    // Some toolkits' tabs and radio buttons can be selected but ignore a press, so selecting is tried first: on the
    // control itself, then through the group it is in.
    if is_tab_or_radio && before_selected == Some(false) && is_attr_settable(el, "AXSelected") {
        let rc = mutate(el, || set_ax_true(el, "AXSelected"))?;
        if rc == K_AX_ERROR_INVALID_UI_ELEMENT {
            return Err(became_invalid(element_id));
        }
        if !action_definitely_unrun(rc) && poll_toggle_or_selected_change(el, None, before_selected).1 == Some(true) {
            return Ok(Some(is_selected(element_id)));
        }
    }
    if is_tab_or_radio && before_selected != Some(true) {
        const TAB_CONTAINERS: &[&str] =
            &["AXTabGroup", "AXRadioGroup", "AXTabBar", "AXTable", "AXOutline", "AXList", "AXGroup"];
        if let Some(effect) = try_selection_click(el, element_id, TAB_CONTAINERS, 2) {
            return Ok(Some(effect));
        }
    }

    let mut rc = mutate(el, || ax_perform(el, "AXPress"))?;
    if action_definitely_unrun(rc) {
        rc = mutate(el, || ax_perform(el, "AXPick"))?;
    }
    if rc == K_AX_ERROR_INVALID_UI_ELEMENT {
        return Err(became_invalid(element_id));
    }
    if action_definitely_unrun(rc) {
        return Ok(None);
    }

    if before_checked.is_some() || before_selected == Some(false) {
        let (checked, selected) = poll_toggle_or_selected_change(el, before_checked, before_selected);
        let after = checked.filter(|state| *state != CheckedState::Mixed).map(|state| state == CheckedState::Checked);
        return Ok(Some(match (before_checked, after) {
            _ if before_selected == Some(false) && selected == Some(true) => is_selected(element_id),
            (Some(before), Some(after)) if before != after => {
                ActionEffect::confirmed(ReadbackEvidence::CheckedFlipped { element_id, before, after })
            }
            _ if selected == Some(true) => is_selected(element_id),
            // It answered and shows what it showed before, whatever the press returned.
            _ if selected == Some(false) || checked.is_some() => {
                ActionEffect::suspected_noop("AXPress did not change checkbox/radio/tab state on live read-back")
            }
            _ => ActionEffect::unverifiable("AXPress dispatched but checkbox/tab state could not be read back"),
        }));
    }

    if let Some(observed) = copy_ax_string(el, "AXValue").filter(|now| before_val.as_ref() != Some(now)) {
        return Ok(Some(holds_value(element_id, observed, None)));
    }
    if !before_focused && copy_ax_bool_or_int(el, "AXFocused") == Some(true) {
        return Ok(Some(ActionEffect::confirmed(ReadbackEvidence::FocusChanged {
            element_id: Some(element_id),
            observed_role: Some(role.to_string()),
            observed_label: copy_ax_string(el, "AXTitle"),
        })));
    }
    Ok(Some(ActionEffect::unverifiable(if rc == K_AX_ERROR_SUCCESS {
        "AXPress dispatched; element exposes no post-press value or focus transition to verify".to_string()
    } else {
        format!("AXPress returned AXError {rc}; it may have run, so it is not tried again")
    })))
}

/// Sets a dropdown that takes its value directly.
fn set_popup_value(el: AXUIElementRef, element_id: u32, value: &str) -> ActionEffect {
    let before = copy_ax_string(el, "AXValue");
    let Some(wanted) = cf_string(value) else {
        return ActionEffect::refused(RefusalCode::InvalidAction, "failed to allocate CFString");
    };
    match mutate(el, || set_ax_attr(el, "AXValue", wanted.as_ptr())) {
        Ok(K_AX_ERROR_SUCCESS | K_AX_ERROR_CANNOT_COMPLETE) => {}
        Ok(K_AX_ERROR_INVALID_UI_ELEMENT) => return became_invalid(element_id),
        Ok(rc) => {
            let failed = format!("AXSetValue failed with AXError {rc}");
            return ActionEffect::refused(RefusalCode::BackgroundUnavailable, failed);
        }
        Err(eff) => return eff,
    }
    let taken = |now: &Option<String>| {
        now.as_deref().is_some_and(|now| {
            now == value || (before.as_deref() != Some(now) && super::verify::values_format_equivalent(value, now))
        })
    };
    let read = || copy_ax_string(el, "AXValue");
    // It can take a moment to show, and a page can put the old value back a frame later.
    if taken(&poll(Duration::from_millis(120), Duration::from_millis(15), read, taken)) {
        thread::sleep(Duration::from_millis(25));
    }
    match read() {
        now if taken(&now) => holds_value(element_id, now.unwrap_or_default(), Some(value)),
        Some(now) => ActionEffect::suspected_noop(format!("AXSetValue returned success, but it shows \"{now}\"")),
        None => ActionEffect::unverifiable("AXSetValue dispatched but AXValue was not readable"),
    }
}

fn unknown_host() -> ActionEffect {
    ActionEffect::refused(RefusalCode::StaleSnapshot, "Cannot identify the dropdown host. Read it again.")
}

/// Where the menu of a page's dropdown will appear.
fn web_popup_host(el: AXUIElementRef, area: &CfRef) -> Result<CfRef, ActionEffect> {
    super::ax_filters::copy_ax_ui_element(area.as_ptr(), "AXParent")
        .filter(|_| copy_ax_string(el, "AXPopupValue").as_deref() == Some("menu"))
        .filter(|parent| copy_ax_string(parent.as_ptr(), "AXRole").as_deref() == Some("AXScrollArea"))
        .ok_or_else(unknown_host)
}

const WEB_SELECT_TYPEAHEAD_RESET: Duration = Duration::from_millis(1_050);

type WebSelectKey = (u32, u64, u64);

fn last_web_select_times() -> &'static Mutex<HashMap<WebSelectKey, Instant>> {
    static TIMES: OnceLock<Mutex<HashMap<WebSelectKey, Instant>>> = OnceLock::new();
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
pub(super) struct PopupTarget<'a> {
    pub(super) pid: u32,
    pub(super) window_id: u64,
    pub(super) win_bounds: Rect,
    pub(super) make_key: &'a MakeKeyState,
}

fn select_web_popup_background(
    el: AXUIElementRef,
    element_id: u32,
    want: &str,
    raw_value: &str,
    before_val: Option<&str>,
    target: &PopupTarget<'_>,
) -> ActionEffect {
    let PopupTarget { pid, window_id, win_bounds, make_key } = *target;
    let prefix = web_select_typeahead_prefix(want);
    if prefix.is_empty() || want.chars().any(char::is_control) {
        return ActionEffect::refused(
            RefusalCode::InvalidAction,
            "web dropdown option must start with printable non-space text",
        );
    }
    let is_open = || copy_ax_bool_or_int(el, "AXExpanded") == Some(true);
    let is_focused = || copy_ax_bool_or_int(el, "AXFocused") == Some(true);
    let opened = || {
        cancel_open_popup(None, el, false);
        ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "the web dropdown opened during a background selection; closed it to keep the user's focus",
        )
    };
    if is_open() {
        cancel_open_popup(None, el, false);
        if is_open() {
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
    if let Err(eff) = make_key.make_key_window(pid, window_id, win_bounds, true, |pt, button, count| {
        super::input::post_single_background_click(pid, window_id, win_bounds, pt, button, count)
    }) {
        return eff;
    }
    for attempt in 0..4 {
        if attempt > 0 {
            thread::sleep(Duration::from_millis(25));
        }
        if let Err(eff) = check_fence() {
            return eff;
        }
        if !is_focused() {
            let _ = try_focus_element_background(el);
        }
        if ax_element_pid_checked(el) == Err(K_AX_ERROR_INVALID_UI_ELEMENT) {
            return became_invalid(element_id);
        }
        if is_open() {
            return opened();
        }
        if let Err(eff) = check_fence() {
            return eff;
        }
        if is_focused() {
            break;
        }
    }
    if !is_focused() {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            format!("could not focus web dropdown [{element_id}] in background mode"),
        );
    }
    thread::sleep(Duration::from_millis(25));

    // Key the per-dropdown typeahead cooldown by CFHash rather than snapshot element_id so
    // coordinate-targeted selections (`element_id == 0`) do not collide or leak raw hashes.
    // SAFETY: `el` is a live verified AXUIElementRef.
    let cache_key: WebSelectKey = (pid, window_id, unsafe { super::ffi::CFHash(el) } as u64);
    let prev_at = last_web_select_times().lock().ok().and_then(|map| map.get(&cache_key).copied());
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
        // Re-verify live dropdown identity, focus, and non-sensitive keyboard recipient before every burst
        // (especially after the 1.05 s typeahead reset sleep).
        if let Err(eff) = check_fence() {
            return eff;
        }
        if is_open() {
            return opened();
        }
        if let Err(eff) = check_live_element(el, DeliveryMode::Background) {
            return eff;
        }
        if !is_focused() {
            return ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                format!("web dropdown [{element_id}] lost focus before background keystroke delivery"),
            );
        }
        if let Err(eff) = super::verify::recheck_keyboard_recipient(pid, window_id, true, None) {
            return eff;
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
            map.insert(cache_key, Instant::now());
        }

        let deadline = Instant::now() + Duration::from_millis(250);
        loop {
            if is_open() {
                return opened();
            }
            if let Some(obs) = copy_ax_string(el, "AXValue") {
                if web_select_matches_want(&obs, want) && !is_open() {
                    return holds_value(element_id, obs, Some(raw_value));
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
    if is_open() {
        cancel_open_popup(None, el, false);
    }
    if ax_element_pid_checked(el) == Err(K_AX_ERROR_INVALID_UI_ELEMENT) {
        return became_invalid(element_id);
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

/// Opens a closed dropdown in a page, in the foreground.
fn open_web_popup(el: AXUIElementRef) -> Result<(), ActionEffect> {
    let mut rc = K_AX_ERROR_ATTRIBUTE_UNSUPPORTED;
    if is_attr_settable(el, "AXExpanded") {
        rc = mutate(el, || set_ax_true(el, "AXExpanded"))?;
    }
    if action_definitely_unrun(rc) {
        rc = mutate(el, || ax_perform(el, "AXPress"))?;
    }
    if action_definitely_unrun(rc) {
        let failed = format!("the dropdown can be neither expanded nor pressed (AXError {rc})");
        return Err(ActionEffect::refused(RefusalCode::BackgroundUnavailable, failed));
    }
    match poll_expanded(el, true, Duration::from_millis(120)) {
        Some(true) => Ok(()),
        Some(false) if rc == K_AX_ERROR_SUCCESS => Err(ActionEffect::suspected_noop("the dropdown did not open")),
        _ => Err(ActionEffect::unverifiable("opening the dropdown could not be verified")),
    }
}

fn read_option_label(el: AXUIElementRef) -> Option<String> {
    ["AXTitle", "AXValue", "AXDescription"]
        .iter()
        .filter_map(|attr| copy_ax_string(el, attr))
        .map(|label| label.trim().to_string())
        .find(|label| !label.is_empty())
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

fn cancel_open_popup(menu: Option<&CfRef>, control: AXUIElementRef, control_busy: bool) {
    if let Some(menu) = menu {
        set_ax_timeout_secs(menu.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
        if !action_definitely_unrun(ax_perform(menu.as_ptr(), "AXCancel")) {
            poll_expanded(control, false, Duration::from_millis(450));
            return;
        }
    }
    if !control_busy {
        set_ax_timeout_secs(control, DISPATCH_READ_TIMEOUT_SECS);
    }
    let _ = ax_perform(control, "AXCancel");
}

/// Picks an option of the dropdown `el`, an `AXPopUpButton` found under the point the app named.
pub(super) fn perform_select_option(
    el: AXUIElementRef,
    element_id: u32,
    value: &str,
    mode: DeliveryMode,
    target: &PopupTarget<'_>,
) -> ActionEffect {
    let PopupTarget { pid, window_id, .. } = *target;
    if let Err(eff) = check_live_element(el, mode) {
        return eff;
    }
    let want = value.trim();
    let read_value = || copy_ax_string(el, "AXValue");
    let before_val = read_value();
    if let Some(current) = &before_val
        && !want.is_empty()
        && current.trim().eq_ignore_ascii_case(want)
        && copy_ax_bool_or_int(el, "AXExpanded") != Some(true)
    {
        return holds_value(element_id, current.clone(), Some(value));
    }
    let host = match web_area(el) {
        Ok(Some(_)) if mode == DeliveryMode::Background => {
            return select_web_popup_background(el, element_id, want, value, before_val.as_deref(), target);
        }
        Ok(Some(area)) => match web_popup_host(el, &area) {
            Ok(host) => Some(host),
            Err(eff) => return eff,
        },
        Ok(None) => None,
        Err(()) if ax_element_pid_checked(el) == Err(K_AX_ERROR_INVALID_UI_ELEMENT) => {
            return became_invalid(element_id);
        }
        Err(()) => return unknown_host(),
    };
    if !want.is_empty() && host.is_none() && is_attr_settable(el, "AXValue") {
        return set_popup_value(el, element_id, value);
    }

    let scope = match background_scope(mode, pid, window_id, false) {
        Ok(scope) => scope,
        Err(eff) => return eff,
    };
    let _popup_z_guard = scope.as_ref().and_then(super::focus::BackgroundFocusScope::start_popup_z_order_guard);

    let (mut menu_el, mut items) = collect_popup_option_items(el, pid);
    struct PopupOpenerGuard {
        handle: Option<thread::JoinHandle<bool>>,
        restore_timeout: Option<CfRef>,
    }
    impl PopupOpenerGuard {
        fn join_if_live(&mut self) {
            let mut worker_still_running = false;
            if let Some(h) = self.handle.take() {
                if check_fence().is_ok() {
                    drop(h.join());
                } else {
                    worker_still_running = !h.is_finished();
                    drop(h);
                }
            }
            if let Some(el_ref) = self.restore_timeout.take()
                && !worker_still_running
            {
                set_ax_timeout_secs(el_ref.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
            }
        }
    }
    impl Drop for PopupOpenerGuard {
        fn drop(&mut self) {
            self.join_if_live();
        }
    }
    let mut opener_guard = PopupOpenerGuard { handle: None, restore_timeout: None };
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
        if let Err(eff) = open_web_popup(el) {
            return eff;
        }
        let mut opened = menus();
        menu_el = opened.next();
        items = menu_el.as_ref().map(|menu| menu_items(menu.as_ptr(), pid)).unwrap_or_default();
        let labels = collect_popup_option_items(el, pid).1;
        if opened.next().is_some() || !labels.iter().map(|item| &item.1).eq(items.iter().map(|item| &item.1)) {
            cancel_open_popup(menu_el.as_ref(), el, false);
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
        let worker_fence = active_fence();
        if let Some(el_owned) = CfRef::retain_borrowed(el) {
            // Set timeout once before spawning so the worker and polling thread never race
            // `AXUIElementSetMessagingTimeout` on the same `AXUIElementRef`.
            set_ax_timeout_secs(el, 0.35);
            opener_guard.restore_timeout = CfRef::retain_borrowed(el);
            opener_guard.handle = thread::Builder::new()
                .name("computah-popup-open".to_string())
                .spawn(move || {
                    for action in ["AXShowMenu", "AXPress"] {
                        if worker_fence.as_ref().is_some_and(crate::driver::RevocationFence::is_revoked) {
                            return false;
                        }
                        if !action_definitely_unrun(ax_perform(el_owned.as_ptr(), action)) {
                            return true;
                        }
                    }
                    false
                })
                .ok();
        }
        if opener_guard.handle.is_none() {
            return ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                format!("failed to spawn popup menu opener for element [{element_id}]"),
            );
        }
        let deadline = Instant::now() + Duration::from_millis(750);
        loop {
            if let Err(eff) = check_fence() {
                cancel_open_popup(menu_el.as_ref(), el, opener_guard.handle.is_some());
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
            if opener_guard.handle.as_ref().is_some_and(thread::JoinHandle::is_finished)
                && let Some(h) = opener_guard.handle.take()
                && !h.join().unwrap_or(false)
            {
                if let Err(eff) = check_fence() {
                    return eff;
                }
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
        cancel_open_popup(menu_el.as_ref(), el, opener_guard.handle.is_some());
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "Could not verify the full menu (1–64 choices).",
        );
    }

    let exact = items.iter().any(|(_, label)| label == want);
    let mut matches =
        items.iter().filter(|(_, label)| if exact { label == want } else { label.eq_ignore_ascii_case(want) });
    let Some((chosen_el, chosen_label)) = matches.next() else {
        cancel_open_popup(menu_el.as_ref(), el, opener_guard.handle.is_some());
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
        cancel_open_popup(menu_el.as_ref(), el, opener_guard.handle.is_some());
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
        cancel_open_popup(menu_el.as_ref(), el, opener_guard.handle.is_some());
        return ActionEffect::refused(RefusalCode::StaleSnapshot, "Option disabled or selection changed. Read again.");
    }
    if let Err(eff) = check_live_element(chosen_el.as_ptr(), mode).and_then(|_| check_fence()) {
        cancel_open_popup(menu_el.as_ref(), el, opener_guard.handle.is_some());
        if eff.refusal_code() == Some(RefusalCode::StaleElement) {
            return ActionEffect::refused(RefusalCode::StaleSnapshot, "Option changed. Read the control again.");
        }
        return eff;
    }

    set_ax_timeout_secs(chosen_el.as_ptr(), DISPATCH_MUTATE_TIMEOUT_SECS);
    let mut press_rc = ax_perform(chosen_el.as_ptr(), "AXPress");
    if action_definitely_unrun(press_rc) {
        if let Err(eff) = check_fence() {
            set_ax_timeout_secs(chosen_el.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
            cancel_open_popup(menu_el.as_ref(), el, opener_guard.handle.is_some());
            return eff;
        }
        press_rc = ax_perform(chosen_el.as_ptr(), "AXPick");
    }
    set_ax_timeout_secs(chosen_el.as_ptr(), DISPATCH_READ_TIMEOUT_SECS);
    if press_rc != K_AX_ERROR_SUCCESS && press_rc != K_AX_ERROR_CANNOT_COMPLETE {
        cancel_open_popup(menu_el.as_ref(), el, opener_guard.handle.is_some());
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
        if check_fence().is_err() {
            break;
        }
        if let Some(observed) = read_value() {
            if observed.trim() == chosen_label {
                opener_guard.join_if_live();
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
                last_observed = read_value().or(Some(observed));
                break;
            }
            last_observed = Some(observed);
        }
        if Instant::now() >= readback_deadline {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    opener_guard.join_if_live();

    if let Some(observed) = last_observed {
        if observed.trim() != chosen_label {
            return ActionEffect::suspected_noop(format!(
                "requested option {:?} but the control shows {:?}; inspect it before retrying",
                plain_label(chosen_label, 48),
                plain_label(&observed, 48)
            ));
        }
        return holds_value(element_id, observed, Some(value));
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
