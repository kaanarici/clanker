//! What has to hold before anything is pressed or typed: the element at a point or behind a handle is read again, and
//! password fields, card and code fields, blocked menu items, other windows and unreadable elements are refused.

#![allow(unsafe_code, reason = "isolated macOS Accessibility security hit-test and CFTypeID FFI")]

use std::collections::VecDeque;
use std::ptr;
use std::thread;
use std::time::{Duration, Instant};

use crate::platform::planner::{WindowOverlayRecord, is_same_pid_foreground_target};
use crate::policy::{
    blocked_menu_item_reason_in_mode, is_apple_menu_label, is_menu_role, is_password_node, is_sensitive_field_label,
    is_text_input_role, normalize_key_chord,
};
use crate::protocol::{DeliveryMode, Rect};
use crate::receipt::{ActionEffect, RefusalCode};

use super::ax::{attached_sheet_window_ids, copy_ax_bool_or_int, element_window_id, find_ax_window};
use super::ax_filters::{
    Visited, apply_deadline_timeout, ax_app, ax_element_pid_checked, ax_hit, batch_bool_checked, batch_i64_checked,
    batch_optional_label_checked, batch_string_checked, batch_subrole_checked, cf_array_to_ax_elements, copy_attrs,
    copy_ax_element_array_paged, copy_ax_element_array_paged_checked, copy_ax_raw, copy_ax_string,
    copy_ax_string_checked, deadline_timeout, is_attr_settable, read_element_bounds, set_ax_attr, set_ax_timeout_secs,
};
use super::capture::{find_nonnegative_layer_window_by_id, find_window_by_id, query_above_window_records};
use super::cf_helpers::{
    ax_window_id, cf_string, cf_string_to_rust, frontmost_application_pid, query_session_security,
};
use super::fence::check_fence;
use super::ffi::{
    AXUIElementCopyAttributeValue, AXUIElementGetTypeID, AXUIElementRef, CFArrayGetTypeID, CFGetTypeID, CFTypeRef,
    CfRef, K_AX_ERROR_ATTRIBUTE_UNSUPPORTED, K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_FAILURE,
    K_AX_ERROR_INVALID_UI_ELEMENT, K_AX_ERROR_NO_VALUE, K_AX_ERROR_NOT_IMPLEMENTED, K_AX_ERROR_SUCCESS,
    kCFBooleanFalse,
};

const HIT_PARENT_TIMEOUT_SECS: f32 = 0.35;
const MAX_HIT_PARENT_HOPS: usize = 64;
const MAX_REBIND_PARENT_HOPS: usize = 12;
const MAX_REBIND_WINDOW_NODES: usize = 1200;
const MAX_FALLBACK_SCAN_NODES: usize = 256;

const LIVE_ATTRS: &[&str] = &["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXHelp", "AXPlaceholderValue"];
const ROLE_ATTRS: &[&str] = &["AXRole", "AXSubrole"];
const LABEL_ATTRS: &[&str] = &["AXTitle", "AXDescription", "AXHelp", "AXPlaceholderValue"];
pub(super) const MENU_SHORTCUT_ATTRS: &[&str] =
    &["AXMenuItemCmdChar", "AXMenuItemCmdModifiers", "AXMenuItemCmdVirtualKey", "AXMenuItemCmdGlyph"];

fn call_timeout(deadline: Instant) -> Option<f32> {
    deadline_timeout(deadline, HIT_PARENT_TIMEOUT_SECS)
}

/// Shared predicate identifying Apple menu items or blank/unlabeled `AXMenuBarItem` entries.
#[must_use]
pub(super) fn is_blocked_menubar_labels(title: Option<&str>, desc: Option<&str>) -> bool {
    title.is_some_and(is_apple_menu_label)
        || desc.is_some_and(is_apple_menu_label)
        || (title.is_none_or(|t| t.trim().is_empty()) && desc.is_none_or(|d| d.trim().is_empty()))
}

/// Read `(AXTitle, AXDescription)` of an `AXMenuBarItem` bounded by `deadline`, tolerating
/// AppKit's routine `kAXErrorFailure` / `kAXErrorNotImplemented` on optional `AXDescription`
/// while failing closed (`Err`) on all other AX errors, type mismatches, or deadline expiry.
pub(super) fn read_menubar_item_labels(
    el: AXUIElementRef,
    deadline: Instant,
) -> Result<(Option<String>, Option<String>), i32> {
    let read_checked = |attr: &str, allow_optional_absence: bool| {
        if !apply_deadline_timeout(el, deadline) {
            return Err(K_AX_ERROR_CANNOT_COMPLETE);
        }
        match copy_ax_raw(el, attr) {
            Ok(None) => Ok(None),
            Ok(Some(v)) => cf_string_to_rust(v.as_ptr()).map(Some).ok_or(-1),
            Err(rc) if allow_optional_absence && matches!(rc, K_AX_ERROR_FAILURE | K_AX_ERROR_NOT_IMPLEMENTED) => {
                Ok(None)
            }
            Err(rc) => Err(rc),
        }
    };
    let title = read_checked("AXTitle", false)?;
    let desc = read_checked("AXDescription", true)?;
    Ok((title, desc))
}

/// Checked classifier for `AXMenuBarItem` bounded by `deadline`: returns `(title, skip)` where
/// `skip == true` if the item is the Apple menu OR its title/description cannot be safely established.
#[must_use]
pub(super) fn classify_menubar_item(el: AXUIElementRef, deadline: Instant) -> (Option<String>, bool) {
    match read_menubar_item_labels(el, deadline) {
        Ok((title, desc)) => {
            let skip = is_blocked_menubar_labels(title.as_deref(), desc.as_deref());
            (title, skip)
        }
        Err(_) => (None, true),
    }
}

/// An attribute read before `deadline`; `Ok(None)` only for "no value".
fn copy_strict(el: AXUIElementRef, attr: &str, deadline: Instant) -> Result<Option<CfRef>, i32> {
    set_ax_timeout_secs(el, call_timeout(deadline).ok_or(K_AX_ERROR_CANNOT_COMPLETE)?);
    let attr = cf_string(attr).ok_or(K_AX_ERROR_CANNOT_COMPLETE)?;
    let mut out: CFTypeRef = ptr::null();
    // SAFETY: `el` and `attr` are valid live CF objects.
    match unsafe { AXUIElementCopyAttributeValue(el, attr.as_ptr(), &mut out) } {
        K_AX_ERROR_NO_VALUE => Ok(None),
        K_AX_ERROR_SUCCESS => CfRef::from_owned(out).map(Some).ok_or(K_AX_ERROR_CANNOT_COMPLETE),
        err => Err(err),
    }
}

/// `AXParent` for the security walks: an app that does not support it, or answers with something else, is an error.
fn copy_ax_parent_strict(el: AXUIElementRef, deadline: Instant) -> Result<Option<CfRef>, i32> {
    let Some(parent) = copy_strict(el, "AXParent", deadline)? else { return Ok(None) };
    // SAFETY: `parent` is a live CF object.
    if unsafe { CFGetTypeID(parent.as_ptr()) != AXUIElementGetTypeID() } {
        return Err(K_AX_ERROR_CANNOT_COMPLETE);
    }
    set_ax_timeout_secs(parent.as_ptr(), call_timeout(deadline).ok_or(K_AX_ERROR_CANNOT_COMPLETE)?);
    Ok(Some(parent))
}

/// The hit test before `deadline`. The flag on an error says the app sat out the whole timeout.
fn timed_point_hit(scope: &CfRef, pt: (f64, f64), deadline: Instant) -> Result<Option<CfRef>, (i32, bool)> {
    let timeout = call_timeout(deadline).ok_or((K_AX_ERROR_CANNOT_COMPLETE, false))?;
    let started = Instant::now();
    set_ax_timeout_secs(scope.as_ptr(), timeout);
    ax_hit(scope, pt).map_err(|err| (err, super::ax::waited_out_timeout(err, started.elapsed(), timeout)))
}

const POINT_PROBE_BUDGET: Duration = Duration::from_millis(600);
const POINT_RECOVERY_BUDGET: Duration = Duration::from_millis(1_200);
const LIVE_ELEMENT_RETRY_SETTLE: Duration = Duration::from_millis(25);

enum PointProbe {
    Verified,
    NoHit,
}

enum PointProbeError {
    Ax(&'static str, i32),
    Refusal(ActionEffect),
}

impl From<ActionEffect> for PointProbeError {
    fn from(effect: ActionEffect) -> Self {
        Self::Refusal(effect)
    }
}

impl PointProbeError {
    fn into_effect(self) -> ActionEffect {
        match self {
            // Destroyed/invalid AXUIElementRef (-25202 / kAXErrorInvalidUIElement): fail closed
            // cleanly as `StaleElement` so callers re-observe.
            Self::Ax(stage, K_AX_ERROR_INVALID_UI_ELEMENT) => ActionEffect::refused(
                RefusalCode::StaleElement,
                format!(
                    "target element became invalid during live accessibility {stage} (kAXErrorInvalidUIElement / AXError {K_AX_ERROR_INVALID_UI_ELEMENT}); refusing fail-closed"
                ),
            ),
            // Never misreport transient AX timeouts or stale element handles as `PasswordField`
            // or `BlockedKeyChord`; still fail closed with `StaleElement`.
            Self::Ax(stage, code) => ActionEffect::refused(
                RefusalCode::StaleElement,
                format!("live accessibility {stage} failed (AXError {code}); refusing fail-closed"),
            ),
            Self::Refusal(effect) => effect,
        }
    }
}

fn should_retry_point_probe(err: &PointProbeError) -> bool {
    match err {
        PointProbeError::Ax(_, K_AX_ERROR_CANNOT_COMPLETE) => true,
        // If `AXUIElementCopyElementAtPosition` succeeded (`stage != "hit-test"`) and the dynamic
        // DOM/Electron/GTK node was replaced mid-probe (`-25202`), redo the entire probe once from
        // scratch under the single recovery budget. An invalid `app_el` at `"hit-test"` still
        // fails closed immediately without retry.
        PointProbeError::Ax(stage, K_AX_ERROR_INVALID_UI_ELEMENT) => *stage != "hit-test",
        _ => false,
    }
}

fn verify_point_with_recovery(
    mut probe: impl FnMut(Instant) -> Result<PointProbe, PointProbeError>,
    before_retry: impl FnOnce() -> Result<(), ActionEffect>,
) -> Result<(), ActionEffect> {
    let start = Instant::now();
    match probe(start + POINT_PROBE_BUDGET) {
        Err(ref err) if should_retry_point_probe(err) && Instant::now() < start + POINT_RECOVERY_BUDGET => {
            // A busy or dynamically re-rendering app can interrupt a read before any input is sent.
            // Redo the entire probe under one hard budget so a refreshed hit is never combined with
            // old ancestors.
            before_retry()?;
            match probe(start + POINT_RECOVERY_BUDGET) {
                Ok(PointProbe::Verified) => Ok(()),
                Ok(PointProbe::NoHit) => Err(ActionEffect::refused(
                    RefusalCode::StaleElement,
                    "the pointer target no longer exposes an Accessibility hit after the retry",
                )),
                Err(err) => Err(err.into_effect()),
            }
        }
        result => result.map(|_| ()).map_err(PointProbeError::into_effect),
    }
}

/// `AXChildren` for the exhaustive scan: a leaf has none, anything unreadable is an error.
fn copy_ax_children_strict(el: AXUIElementRef, deadline: Instant) -> Result<Vec<CfRef>, i32> {
    match copy_strict(el, "AXChildren", deadline) {
        Ok(None) | Err(K_AX_ERROR_ATTRIBUTE_UNSUPPORTED | K_AX_ERROR_NOT_IMPLEMENTED) => Ok(Vec::new()),
        // SAFETY: `found` is a live CF object.
        Ok(Some(found)) if unsafe { CFGetTypeID(found.as_ptr()) == CFArrayGetTypeID() } => {
            Ok(cf_array_to_ax_elements(found.as_ptr()))
        }
        Ok(Some(_)) => Err(K_AX_ERROR_CANNOT_COMPLETE),
        Err(err) => Err(err),
    }
}

/// Fail-closed fallback when `AXUIElementCopyElementAtPosition` persistently returns
/// `kAXErrorCannotComplete (-25204)` on a custom-drawn canvas, scrollbar track, or GTK3 region
/// inside an otherwise live, responsive AX window.
///
/// Security proof (never relaxes password/secure-field or foreign-window guarantees):
/// 1. Lease fence must be live and OS `screen_locked` / `secure_input_active` must both be false.
/// 2. `expected_window_id` must exist in `CGWindowList` owned by `pid` and contain `pt`.
/// 3. No same-PID window/sheet stacked above `expected_window_id` may cover `pt` (foreign windows
///    are independently blocked by `ensure_foreground_mouse_target` in foreground mode and by
///    kernel-pinned `CGEventPostToPid` in background mode).
/// 4. The live `AXWindow` for `(pid, expected_window_id)` must pass PID, window-ID, and live
///    security checks, and its ENTIRE AX subtree must be exhaustively scanned (<= 256 nodes,
///    <= 250 ms, 0 AX errors). Any password/sensitive/blocked node whose bounds contain `pt` OR
///    whose bounds are unreadable refuses immediately; any truncation or AX error fails closed.
fn verify_point_via_exhaustive_window_scan(
    pid: u32,
    expected_window_id: u64,
    pt: (f64, f64),
    mode: DeliveryMode,
    original_err: ActionEffect,
) -> Result<(), ActionEffect> {
    check_fence()?;
    let (screen_locked, secure_input) = query_session_security();
    if screen_locked {
        return Err(ActionEffect::refused(
            RefusalCode::ScreenLocked,
            "screen is locked; pointer target refused fail-closed",
        ));
    }
    if secure_input {
        return Err(ActionEffect::refused(
            RefusalCode::SecureInput,
            "OS Secure Event Input is active; pointer target refused fail-closed",
        ));
    }
    let Ok(Some(cg_win)) = find_nonnegative_layer_window_by_id(pid, expected_window_id) else {
        return Err(original_err);
    };
    if !cg_win.on_screen || !cg_win.bounds.contains(pt.0, pt.1) {
        return Err(original_err);
    }
    // Any same-PID overlay/sheet covering `pt` cannot be verified without hit-testing: fail closed.
    if let Ok(wid_u32) = u32::try_from(expected_window_id) {
        let above = query_above_window_records(wid_u32);
        let same_pid_covering: Vec<&WindowOverlayRecord> = above
            .iter()
            .filter(|rec| {
                rec.owner_pid == pid
                    && u64::from(rec.window_id) != expected_window_id
                    && rec.bounds.contains(pt.0, pt.1)
            })
            .collect();
        if !same_pid_covering.is_empty() {
            let covered_by_nonneg = same_pid_covering.iter().any(|rec| rec.layer >= 0);
            if covered_by_nonneg {
                return Err(original_err);
            }
            let sheets = attached_sheet_window_ids(pid, expected_window_id);
            if same_pid_covering.iter().any(|rec| sheets.contains(&u64::from(rec.window_id))) {
                return Err(original_err);
            }
        }
    }
    let Some(win_el) = find_ax_window(pid, expected_window_id) else {
        return Err(original_err);
    };
    if ax_element_pid_checked(win_el.as_ptr()).ok() != Some(pid)
        || ax_window_id(win_el.as_ptr()) != Some(expected_window_id)
    {
        return Err(original_err);
    }
    let deadline = Instant::now() + Duration::from_millis(250);
    let mut visited = Visited::default();
    let mut queue = VecDeque::new();
    visited.insert(&win_el);
    queue.push_back(win_el);
    let mut scanned = 0usize;

    while let Some(cur) = queue.pop_front() {
        check_fence()?;
        if scanned >= MAX_FALLBACK_SCAN_NODES || !apply_deadline_timeout(cur.as_ptr(), deadline) {
            return Err(original_err);
        }
        scanned += 1;
        if ax_element_pid_checked(cur.as_ptr()).ok() != Some(pid) {
            return Err(original_err);
        }
        let cur_role = match check_live_element_probe(cur.as_ptr(), mode) {
            Ok(role) => role,
            Err(PointProbeError::Refusal(sec_eff)) => {
                // Fail closed if this password/sensitive/blocked node covers `pt` OR has invalid/unreadable bounds.
                let covers_pt = read_element_bounds(cur.as_ptr()).is_none_or(|b| {
                    !b.x.is_finite()
                        || !b.y.is_finite()
                        || !b.width.is_finite()
                        || !b.height.is_finite()
                        || b.width <= 0.0
                        || b.height <= 0.0
                        || b.contains(pt.0, pt.1)
                });
                if covers_pt {
                    return Err(sec_eff);
                }
                continue;
            }
            Err(PointProbeError::Ax(..)) => return Err(original_err),
        };
        // Skip descending into clipped layout/table containers whose own live bounds exclude `pt`
        // so large spreadsheets or tables (e.g. LibreOffice Calc) never exhaust the scan budget on
        // off-point cells while every container covering `pt` is still scanned exhaustively.
        if matches!(
            cur_role.as_str(),
            "AXTable" | "AXOutline" | "AXRow" | "AXColumn" | "AXScrollArea" | "AXSplitGroup" | "AXGroup" | "AXWebArea"
        ) && let Some(b) = read_element_bounds(cur.as_ptr())
            && b.x.is_finite()
            && b.y.is_finite()
            && b.width.is_finite()
            && b.height.is_finite()
            && b.width > 0.0
            && b.height > 0.0
            && !b.contains(pt.0, pt.1)
        {
            continue;
        }
        let Ok(children) = copy_ax_children_strict(cur.as_ptr(), deadline) else {
            return Err(original_err);
        };
        for child in children {
            if visited.insert(&child) {
                queue.push_back(child);
            }
        }
    }
    Ok(())
}

/// Unhide a Cmd+H-hidden macOS app (`AXHidden = false`) behind the user's frontmost window so
/// background pointer/keyboard verification can resolve its windows without stealing focus.
fn unhide_hidden_app_in_background(pid: u32) -> bool {
    let Some(app_el) = ax_app(pid, HIT_PARENT_TIMEOUT_SECS) else {
        return false;
    };
    if copy_ax_bool_or_int(app_el.as_ptr(), "AXHidden") != Some(true) {
        return false;
    }
    let user_pid = frontmost_application_pid().filter(|&u| u != pid && u != std::process::id());
    // SAFETY: `kCFBooleanFalse` is a process-lifetime constant.
    let off = unsafe { kCFBooleanFalse };
    if check_fence().is_err() || set_ax_attr(app_el.as_ptr(), "AXHidden", off) != K_AX_ERROR_SUCCESS {
        return false;
    }
    thread::sleep(Duration::from_millis(80));
    if let Some(u_pid) = user_pid {
        super::focus::restore_user_z_order_if_jumped(u_pid, pid);
    }
    true
}

pub(super) fn check_live_point_target(
    pid: u32,
    expected_window_id: u64,
    pt: (f64, f64),
    mode: DeliveryMode,
) -> Result<(), ActionEffect> {
    check_live_point_target_hit(pid, expected_window_id, pt, mode).map(|_| ())
}

/// Hit-tests a point against the live window and checks what is there and everything it is inside of: the process, the
/// window, password fields and blocked menu items. Returns the element, or `None` when the app says nothing is there.
pub(super) fn check_live_point_target_hit(
    pid: u32,
    expected_window_id: u64,
    pt: (f64, f64),
    mode: DeliveryMode,
) -> Result<Option<(CfRef, String)>, ActionEffect> {
    let check = || {
        let (mut hit, mut hit_test_failed) = (None, false);
        let checked = verify_point_with_recovery(
            |deadline| {
                hit = None;
                let outcome = check_live_point_target_once(pid, expected_window_id, pt, mode, deadline, &mut hit);
                hit_test_failed = matches!(
                    outcome,
                    Err(PointProbeError::Ax("hit-test", K_AX_ERROR_CANNOT_COMPLETE | K_AX_ERROR_NOT_IMPLEMENTED))
                );
                outcome
            },
            check_fence,
        );
        (checked.map(|()| hit), hit_test_failed)
    };
    let (mut found, mut hit_test_failed) = check();
    if found.as_ref().err().and_then(ActionEffect::refusal_code) == Some(RefusalCode::CoveredTarget)
        && mode == DeliveryMode::Background
        && unhide_hidden_app_in_background(pid)
    {
        (found, hit_test_failed) = check();
    }
    match found {
        Err(eff) if hit_test_failed => {
            verify_point_via_exhaustive_window_scan(pid, expected_window_id, pt, mode, eff).map(|()| None)
        }
        found => found,
    }
}

/// Open and Save sheets are drawn by another process: their controls report a window of their own, or the document
/// under them, never the sheet's window. The sheet they sit in has that window's exact frame.
pub(super) fn on_remote_sheet(el: &CfRef, pid: u32, window_id: u64, deadline: Instant) -> bool {
    if element_window_id(el.as_ptr()) == Some(window_id) {
        return false;
    }
    let Some(window) = find_window_by_id(pid, window_id).ok().flatten().filter(|w| w.on_screen) else {
        return false;
    };
    let mut cur = Some(el.clone());
    for _ in 0..MAX_HIT_PARENT_HOPS {
        let Some(node) = cur else { return false };
        if !apply_deadline_timeout(node.as_ptr(), deadline) {
            return false;
        }
        let Ok(node_pid) = ax_element_pid_checked(node.as_ptr()) else {
            return false;
        };
        if node_pid != pid && !super::capture::is_owned_panel_service(node_pid, pid) {
            return false;
        }
        if copy_ax_string(node.as_ptr(), "AXRole").as_deref() == Some("AXSheet") {
            return read_element_bounds(node.as_ptr()).is_some_and(|b| same_frame(b, window.bounds));
        }
        cur = copy_ax_parent_strict(node.as_ptr(), deadline).ok().flatten();
    }
    false
}

fn same_frame(a: Rect, b: Rect) -> bool {
    !a.moved_beyond(&b, 3.0)
}

fn check_same_process(el: &CfRef, pid: u32, stage: &'static str, refusal: &str) -> Result<(), PointProbeError> {
    match ax_element_pid_checked(el.as_ptr()) {
        Ok(actual) if actual == pid => Ok(()),
        Err(K_AX_ERROR_INVALID_UI_ELEMENT) => Err(PointProbeError::Ax(stage, K_AX_ERROR_INVALID_UI_ELEMENT)),
        _ => Err(ActionEffect::refused(RefusalCode::CoveredTarget, refusal).into()),
    }
}

fn check_live_point_target_once(
    pid: u32,
    expected_window_id: u64,
    pt: (f64, f64),
    mode: DeliveryMode,
    deadline: Instant,
    verified_hit: &mut Option<(CfRef, String)>,
) -> Result<PointProbe, PointProbeError> {
    let app_el = ax_app(pid, HIT_PARENT_TIMEOUT_SECS).ok_or_else(|| {
        ActionEffect::refused(
            RefusalCode::SurfaceIdentityUnproven,
            "failed to create AX application handle for live pointer security check",
        )
    })?;
    let hit = match timed_point_hit(&app_el, pt, deadline) {
        Ok(Some(hit)) => hit,
        Ok(None) => return Ok(PointProbe::NoHit),
        Err((rc, true)) => {
            return Err(ActionEffect::refused(
                RefusalCode::StaleElement,
                format!(
                    "app_unresponsive: live accessibility hit-test on pid {pid} timed out (AXError {rc}); refusing fail-closed"
                ),
            )
            .into());
        }
        Err((rc, false)) => return Err(PointProbeError::Ax("hit-test", rc)),
    };
    let timeout = call_timeout(deadline).ok_or(PointProbeError::Ax("hit-test", K_AX_ERROR_CANNOT_COMPLETE))?;
    check_same_process(&hit, pid, "PID verification", "live pointer hit-test failed PID verification")?;
    set_ax_timeout_secs(hit.as_ptr(), timeout);
    let hit_role = check_live_element_probe(hit.as_ptr(), mode)?;
    let mut saw_menu = is_menu_role(&hit_role) || hit_role == "AXMenu";
    let mut saw_menubar = hit_role == "AXMenuBar";
    let mut saw_window = hit_role == "AXWindow";
    let mut saw_web_area = hit_role == "AXWebArea";
    let mut saw_attached_overlay = matches!(hit_role.as_str(), "AXSheet" | "AXPopover");
    let mut ancestor_wid: Option<u64> = if hit_role == "AXWindow" { ax_window_id(hit.as_ptr()) } else { None };
    if !matches!(hit_role.as_str(), "AXWindow" | "AXApplication") {
        let mut cur = hit.clone();
        let mut reached_root = false;
        for _ in 0..MAX_HIT_PARENT_HOPS {
            match copy_ax_parent_strict(cur.as_ptr(), deadline) {
                Ok(None) => {
                    reached_root = true;
                    break;
                }
                Ok(Some(parent)) => {
                    check_same_process(
                        &parent,
                        pid,
                        "ancestor PID verification",
                        "live pointer ancestor belongs to a different process",
                    )?;
                    let role = check_live_ancestor_element_probe(parent.as_ptr(), mode)?;
                    if is_menu_role(&role) || role == "AXMenu" {
                        saw_menu = true;
                    }
                    if role == "AXMenuBar" {
                        saw_menubar = true;
                    }
                    if role == "AXWebArea" {
                        saw_web_area = true;
                    }
                    if matches!(role.as_str(), "AXSheet" | "AXPopover") {
                        saw_attached_overlay = true;
                    }
                    if role == "AXWindow" {
                        saw_window = true;
                        ancestor_wid = ax_window_id(parent.as_ptr());
                    }
                    if matches!(role.as_str(), "AXWindow" | "AXApplication") {
                        reached_root = true;
                        break;
                    }
                    cur = parent;
                }
                Err(err) => return Err(PointProbeError::Ax("ancestor walk", err)),
            }
        }
        if !reached_root {
            return Err(PointProbeError::Ax("ancestor walk exceeded hop limit", K_AX_ERROR_CANNOT_COMPLETE));
        }
    }
    if !is_native_app_menubar(saw_menubar, saw_window, saw_web_area, ancestor_wid) {
        let mut hit_wid = element_window_id(hit.as_ptr());
        if mode == DeliveryMode::Foreground
            && ancestor_wid == Some(expected_window_id)
            && let Some(proxy) = hit_wid
            && proxy != expected_window_id
            && super::capture::panel_service_pid(pid, expected_window_id, proxy).is_some()
        {
            hit_wid = ancestor_wid;
        }
        if let Some(outer) = hit_wid
            && outer != expected_window_id
            && mode == DeliveryMode::Foreground
            && nested_toolbar(pid, outer, expected_window_id)
        {
            hit_wid = Some(expected_window_id);
        }
        let remote_sheet =
            hit_wid != Some(expected_window_id) && on_remote_sheet(&hit, pid, expected_window_id, deadline);
        if remote_sheet && mode == DeliveryMode::Background {
            // Mouse events posted to the app never reach the process that draws the sheet, and nothing says so.
            return Err(ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                "this dialog is drawn by another process and only takes clicks in the foreground",
            )
            .into());
        }
        let attached_to_expected = (saw_attached_overlay || saw_menu) && ancestor_wid == Some(expected_window_id);
        if let (Some(hw), Some(aw)) = (hit_wid, ancestor_wid)
            && hw != aw
            // In full screen a toolbar is a window of its own that hangs in the page window's accessibility tree.
            && hw != expected_window_id
            && !remote_sheet
            && !attached_to_expected
        {
            return Err(ActionEffect::refused(
                RefusalCode::CoveredTarget,
                format!("live pointer hit-test window {hw} disagreed with AXWindow ancestor {aw}"),
            )
            .into());
        }
        let resolved_wid = if attached_to_expected { ancestor_wid } else { hit_wid.or(ancestor_wid) };
        if resolved_wid != Some(expected_window_id) && !remote_sheet {
            let overlay_ok = match resolved_wid {
                Some(wid) => {
                    let above =
                        u32::try_from(expected_window_id).ok().map(query_above_window_records).unwrap_or_default();
                    let sheets = if above.iter().any(|r| r.owner_pid == pid) {
                        attached_sheet_window_ids(pid, expected_window_id)
                    } else {
                        Vec::new()
                    };
                    is_same_pid_foreground_target(pid, expected_window_id, Some((pid, wid)), &above, &sheets)
                        || super::popup_host::popup_host_window(pid, wid, deadline) == Some(expected_window_id)
                }
                // Some non-Cocoa toolkits (e.g. LibreOffice VCL formula bars, GTK3/Qt subwidgets)
                // return a live same-PID AX child whose `_AXUIElementGetWindow` is unavailable and
                // whose `AXParent` chain terminates without an `AXWindow`. Accept only when
                // WindowServer proves `expected_window_id` is on-screen at `pt` with no other
                // same-PID window covering `pt` above it (the hit + ancestors already passed
                // live PID and password/sensitive checks).
                None if hit_role != "AXApplication" => {
                    let on_screen_bounds = find_window_by_id(pid, expected_window_id)
                        .ok()
                        .flatten()
                        .filter(|w| w.on_screen)
                        .map(|w| w.bounds);
                    let above =
                        u32::try_from(expected_window_id).ok().map(query_above_window_records).unwrap_or_default();
                    let detached_menu = saw_menu && !saw_window && !saw_web_area;
                    detached_hit_belongs_to_unobscured_window(
                        pid,
                        expected_window_id,
                        pt,
                        on_screen_bounds,
                        &above,
                        detached_menu,
                    )
                }
                None => false,
            };
            if !overlay_ok {
                let detail = match resolved_wid {
                    None => format!(
                        "live pointer hit-test found no window, not leased window {expected_window_id}; a dialog may cover it"
                    ),
                    Some(other) => {
                        let title = find_ax_window(pid, other).and_then(|w| copy_ax_string(w.as_ptr(), "AXTitle"));
                        format!(
                            "live pointer hit-test resolved same-app window {other} “{}”, not leased window {expected_window_id}",
                            title.as_deref().unwrap_or_default().trim()
                        )
                    }
                };
                return Err(ActionEffect::refused_covered(detail, resolved_wid).into());
            }
        }
    }
    *verified_hit = Some((hit, hit_role));
    Ok(PointProbe::Verified)
}

/// Full screen splits one bar into nameless windows inside each other: the outer one answers for what the inner one shows.
/// The window server delivers a real click to the right one; an event sent to the inner one would be ignored.
fn nested_toolbar(pid: u32, outer: u64, inner: u64) -> bool {
    let nameless = |id| find_window_by_id(pid, id).ok().flatten().filter(|w| w.on_screen && w.title.is_empty());
    nameless(outer).zip(nameless(inner)).is_some_and(|(outer, inner)| {
        let (o, i) = (outer.bounds, inner.bounds);
        o.x <= i.x && o.y <= i.y && o.x + o.width >= i.x + i.width && o.y + o.height >= i.y + i.height
    })
}

/// Only a top-level macOS menu bar (`AXMenuBar` directly under `AXApplication`, never inside an
/// `AXWindow` or `AXWebArea` such as HTML ARIA `role="menubar"`) may skip window-ID isolation.
#[must_use]
fn is_native_app_menubar(saw_menubar: bool, saw_window: bool, saw_web_area: bool, ancestor_wid: Option<u64>) -> bool {
    saw_menubar && !saw_window && !saw_web_area && ancestor_wid.is_none()
}

fn detached_hit_belongs_to_unobscured_window(
    pid: u32,
    expected_window_id: u64,
    pt: (f64, f64),
    expected_on_screen_bounds: Option<Rect>,
    above: &[WindowOverlayRecord],
    detached_menu: bool,
) -> bool {
    let Some(bounds) = expected_on_screen_bounds else {
        return false;
    };
    if detached_menu {
        let covered_by_layer0_sibling = above.iter().any(|rec| {
            rec.owner_pid == pid
                && u64::from(rec.window_id) != expected_window_id
                && rec.layer == 0
                && rec.bounds.width >= 48.0
                && rec.bounds.height >= 48.0
                && rec.bounds.contains(pt.0, pt.1)
        });
        if covered_by_layer0_sibling {
            return false;
        }
        let has_same_pid_overlay =
            above.iter().any(|rec| rec.owner_pid == pid && rec.layer > 0 && rec.bounds.contains(pt.0, pt.1));
        return has_same_pid_overlay || bounds.contains(pt.0, pt.1);
    }
    if !bounds.contains(pt.0, pt.1) {
        return false;
    }
    !above.iter().any(|rec| {
        rec.owner_pid == pid
            && u64::from(rec.window_id) != expected_window_id
            && rec.layer >= 0
            && rec.bounds.width >= 48.0
            && rec.bounds.height >= 48.0
            && rec.bounds.contains(pt.0, pt.1)
    })
}

fn check_live_menu_item_probe(
    el: AXUIElementRef,
    role: &str,
    labels: &[String],
    mode: DeliveryMode,
) -> Result<(), PointProbeError> {
    let key = copy_attrs(el, MENU_SHORTCUT_ATTRS)
        .and_then(|batch| MenuKey::read(&batch, 0))
        .map_err(|rc| PointProbeError::Ax("menu shortcut", rc))?;
    let shortcuts = key.candidates();
    let reasons = shortcuts.iter().map(|sc| blocked_menu_item_reason_in_mode(role, "", Some(sc), mode));
    let named = labels.iter().map(|label| blocked_menu_item_reason_in_mode(role, label, None, mode));
    match reasons.chain(named).flatten().next() {
        Some(reason) => Err(ActionEffect::refused(RefusalCode::BlockedKeyChord, reason).into()),
        None => Ok(()),
    }
}

/// The role in a batch that starts with [`ROLE_ATTRS`]. Unreadable ones and password fields are refused.
fn check_role(batch: &CfRef, what: &str) -> Result<String, PointProbeError> {
    let role = batch_string_checked(batch, 0)
        .map_err(|rc| PointProbeError::Ax("AXRole", rc))?
        .filter(|r| !r.trim().is_empty())
        .ok_or_else(|| {
            ActionEffect::refused(
                RefusalCode::StaleElement,
                format!("AXRole of the {what} was empty; refusing fail-closed"),
            )
        })?;
    let subrole =
        batch_subrole_checked(batch, 1, Some(role.trim())).map_err(|rc| PointProbeError::Ax("AXSubrole", rc))?;
    if is_password_node(&role, false) || subrole.as_deref().is_some_and(|s| is_password_node(s, false)) {
        let refusal = format!("{what} is a secure/password field");
        return Err(ActionEffect::refused(RefusalCode::PasswordField, refusal).into());
    }
    Ok(role)
}

/// The [`LABEL_ATTRS`] in `batch` from `first` on, each with its attribute's name.
fn live_labels(batch: &CfRef, first: isize) -> Result<Vec<(&'static str, String)>, PointProbeError> {
    let mut labels = Vec::with_capacity(LABEL_ATTRS.len());
    for (idx, attr) in (first..).zip(LABEL_ATTRS) {
        if let Some(label) = batch_optional_label_checked(batch, idx).map_err(|rc| PointProbeError::Ax(attr, rc))? {
            labels.push((*attr, label));
        }
    }
    Ok(labels)
}

/// What a pointer target is inside of may not be a password field or a blocked menu item. A window whose title only
/// sounds sensitive is fine.
fn check_live_ancestor_element_probe(el: AXUIElementRef, mode: DeliveryMode) -> Result<String, PointProbeError> {
    let batch = copy_attrs(el, ROLE_ATTRS).map_err(|rc| PointProbeError::Ax("ancestor batch", rc))?;
    let role = check_role(&batch, "ancestor element")?;
    if is_menu_role(&role) {
        let batch = copy_attrs(el, LABEL_ATTRS).map_err(|rc| PointProbeError::Ax("ancestor menu labels", rc))?;
        let labels: Vec<String> = live_labels(&batch, 0)?.into_iter().map(|(_, label)| label).collect();
        check_live_menu_item_probe(el, &role, &labels, mode)?;
    }
    Ok(role)
}

/// Reads the element again, in one call, and refuses password fields, card and code fields and blocked menu items. One
/// that can't be read is stale, never a password field.
fn check_live_element_probe(el: AXUIElementRef, mode: DeliveryMode) -> Result<String, PointProbeError> {
    let batch = copy_attrs(el, LIVE_ATTRS).map_err(|rc| PointProbeError::Ax("attribute batch", rc))?;
    let role = check_role(&batch, "target element")?;
    let labels = live_labels(&batch, 2)?;
    // Only issue the cross-process `AXValue` settability IPC when a label actually looks sensitive.
    if let Some((attr, _)) = labels.iter().find(|(_, label)| is_sensitive_field_label(label))
        && (is_text_input_role(&role) || is_attr_settable(el, "AXValue"))
    {
        let refusal = format!("live {attr} marks the element as a payment/OTP/secret field");
        return Err(ActionEffect::refused(RefusalCode::SensitiveField, refusal).into());
    }
    if is_menu_role(&role) {
        let labels: Vec<String> = labels.into_iter().map(|(_, label)| label).collect();
        check_live_menu_item_probe(el, &role, &labels, mode)?;
    }
    Ok(role)
}

pub(super) fn check_live_element(el: AXUIElementRef, mode: DeliveryMode) -> Result<String, ActionEffect> {
    match check_live_element_probe(el, mode) {
        Err(PointProbeError::Ax(_, K_AX_ERROR_CANNOT_COMPLETE)) => {
            // A busy app can briefly fail a live AX batch with kAXErrorCannotComplete (-25204)
            // during layout or recalculation; retry once under the revocation fence, still failing
            // closed on any persistent error or security refusal.
            thread::sleep(LIVE_ELEMENT_RETRY_SETTLE);
            check_fence()?;
            check_live_element_probe(el, mode).map_err(PointProbeError::into_effect)
        }
        other => other.map_err(PointProbeError::into_effect),
    }
}

fn roles_match_ax(live_role: &str, expected_role: &str) -> bool {
    let norm = |r: &str| {
        let lower = r.trim().to_ascii_lowercase();
        lower.strip_prefix("ax").unwrap_or(&lower).to_string()
    };
    !live_role.trim().is_empty() && norm(live_role) == norm(expected_role)
}

fn normalize_rebind_label(raw: &str) -> String {
    raw.split_whitespace().collect::<Vec<_>>().join(" ").to_ascii_lowercase()
}

#[must_use]
fn labels_match_exact(candidate: &str, expected: &str) -> bool {
    let want = normalize_rebind_label(expected);
    if want.is_empty() {
        return false;
    }
    let got = normalize_rebind_label(candidate);
    if got == want {
        return true;
    }
    // Cached snapshot labels are truncated with a trailing `…` (`plain_label`); allow normalized
    // prefix matching ONLY for truncated labels (>= 12 chars before `…`) so short labels
    // like "Save" vs "Don't Save" can never falsely match.
    if let Some(prefix) = want.strip_suffix('…').map(str::trim)
        && prefix.chars().count() >= 12
    {
        return got.starts_with(prefix);
    }
    false
}

/// What to search a page for: the start of the label.
fn rebind_search_query(expected_label: &str) -> String {
    expected_label.trim().trim_end_matches('…').trim().chars().take(64).collect::<String>().trim().to_string()
}

/// The first two words, for a row whose label was put together from several texts.
fn rebind_short_search_query(query: &str) -> Option<String> {
    let words: Vec<&str> = query.split_whitespace().collect();
    (words.len() > 2).then(|| words[..2].join(" ")).filter(|short| short.chars().count() >= 4)
}

fn collect_nested_static_text(el: AXUIElementRef, depth: u8, expected: &str, out: &mut Vec<String>) -> bool {
    const MAX_LEAVES: usize = 12;
    if depth == 0 || out.len() >= MAX_LEAVES {
        return false;
    }
    for child in copy_ax_element_array_paged(el, "AXChildren", MAX_LEAVES) {
        if out.len() >= MAX_LEAVES {
            break;
        }
        let role = copy_ax_string(child.as_ptr(), "AXRole");
        if role.as_deref() == Some("AXStaticText") {
            for attr in ["AXValue", "AXTitle", "AXDescription"] {
                if let Some(val) = copy_ax_string(child.as_ptr(), attr) {
                    let trimmed = val.trim();
                    if !trimmed.is_empty() {
                        if labels_match_exact(trimmed, expected) {
                            return true;
                        }
                        out.push(trimmed.to_string());
                        break;
                    }
                }
            }
        } else if depth > 1 && collect_nested_static_text(child.as_ptr(), depth - 1, expected, out) {
            return true;
        }
    }
    false
}

fn live_label_matches_exact(el: AXUIElementRef, expected_label: &str) -> bool {
    if normalize_rebind_label(expected_label).is_empty() {
        return false;
    }
    let own = LABEL_ATTRS.iter().chain(&["AXValue"]).filter_map(|attr| copy_ax_string(el, attr));
    if own.into_iter().any(|val| labels_match_exact(&val, expected_label)) {
        return true;
    }
    // Chromium/Electron controls and multi-child rows (e.g. `AXCheckBox -> AXGroup -> AXStaticText`)
    // often expose visible text via nested `AXStaticText` descendants while leaving direct attributes
    // blank. Collect up to 12 leaves within depth 2 and match strictly.
    let mut parts = Vec::new();
    if collect_nested_static_text(el, 2, expected_label, &mut parts) {
        return true;
    }
    !parts.is_empty() && labels_match_exact(&parts.join(" "), expected_label)
}

/// Whether a control found again is where the snapshot had it: overlapping, or moved by a list row or so.
#[must_use]
fn rebind_bounds_match(expected: Rect, live: Option<Rect>) -> bool {
    live.is_some_and(|live| {
        let ((ex, ey), (lx, ly)) = (expected.center(), live.center());
        let max_shift = (expected.width.max(expected.height) * 1.5).clamp(48.0, 160.0);
        expected.intersects(&live) || (ex - lx).hypot(ey - ly) <= max_shift
    })
}

/// Verify all remaining `AXParent` ancestors up to `AXWindow`/`AXApplication` belong to `pid` and
/// are not password/secure fields or blocked menu items. Propagates any hard security refusal.
fn verify_rebind_ancestors(el: &CfRef, pid: u32, mode: DeliveryMode, deadline: Instant) -> Result<bool, ActionEffect> {
    let mut cur = el.clone();
    for _ in 0..MAX_HIT_PARENT_HOPS {
        match copy_ax_parent_strict(cur.as_ptr(), deadline) {
            Ok(None) => return Ok(true),
            Ok(Some(parent)) => {
                if ax_element_pid_checked(parent.as_ptr()).ok() != Some(pid) {
                    return Ok(false);
                }
                match check_live_ancestor_element_probe(parent.as_ptr(), mode) {
                    Ok(role) => {
                        if matches!(role.as_str(), "AXWindow" | "AXApplication") {
                            return Ok(true);
                        }
                        cur = parent;
                    }
                    Err(PointProbeError::Refusal(sec_eff)) => return Err(sec_eff),
                    Err(PointProbeError::Ax(..)) => return Ok(false),
                }
            }
            Err(_) => return Ok(false),
        }
    }
    // Fail closed if ancestor walk exhausts MAX_HIT_PARENT_HOPS without reaching AXWindow/AXApplication.
    Ok(false)
}

/// Finds again a control whose handle the app threw away (`kAXErrorInvalidUIElement`), as pages do when they redraw.
///
/// First at the point `pt` and in what is around it, then through the whole window by name. It has to be the same
/// process, window, role and label, in about the same place `expected`, and pass every live check; in the window it
/// also has to be the only one. A refusal by those checks (a text field that became a password field) is passed on.
pub(super) fn rebind_stale_ax_element(
    pid: u32,
    window_id: u64,
    pt: (f64, f64),
    expected: Rect,
    expected_role: &str,
    expected_label: &str,
    mode: DeliveryMode,
) -> Result<Option<(CfRef, String)>, ActionEffect> {
    check_fence()?;
    let deadline = Instant::now() + Duration::from_millis(300);
    let Some(app) = ax_app(pid, HIT_PARENT_TIMEOUT_SECS) else { return Ok(None) };
    let in_place = |el: &CfRef| -> Result<bool, ActionEffect> {
        Ok(element_window_id(el.as_ptr()) == Some(window_id)
            && rebind_bounds_match(expected, read_element_bounds(el.as_ptr()))
            && verify_rebind_ancestors(el, pid, mode, deadline)?)
    };
    let nameless = expected_label.trim().is_empty();
    let named = |el: &CfRef| nameless || live_label_matches_exact(el.as_ptr(), expected_label);

    let hit = match timed_point_hit(&app, pt, deadline) {
        Ok(found) => found,
        Err((_, true)) => return Ok(None),
        Err((K_AX_ERROR_CANNOT_COMPLETE, false)) if Instant::now() < deadline => {
            thread::sleep(LIVE_ELEMENT_RETRY_SETTLE);
            check_fence()?;
            timed_point_hit(&app, pt, deadline).ok().flatten()
        }
        Err(_) => None,
    };
    let mut around = hit.clone();
    for hop in 0..MAX_REBIND_PARENT_HOPS {
        let Some(cur) = around else { break };
        check_fence()?;
        if ax_element_pid_checked(cur.as_ptr()) != Ok(pid) {
            break;
        }
        let role = match check_live_element_probe(cur.as_ptr(), mode) {
            Ok(role) => role,
            Err(PointProbeError::Refusal(refusal)) => return Err(refusal),
            Err(PointProbeError::Ax(..)) => break,
        };
        if roles_match_ax(&role, expected_role)
            && (named(&cur) || (hop > 0 && hit.as_ref().is_some_and(named)))
            && in_place(&cur)?
        {
            return Ok(Some((cur, role)));
        }
        around = copy_ax_parent_strict(cur.as_ptr(), deadline).ok().flatten();
    }

    if nameless || Instant::now() >= deadline {
        return Ok(None);
    }
    let Some(window) = find_ax_window(pid, window_id)
        .filter(|win| ax_element_pid_checked(win.as_ptr()) == Ok(pid) && ax_window_id(win.as_ptr()) == Some(window_id))
    else {
        return Ok(None);
    };
    let mut visited = Visited::default();
    visited.insert(&window);
    let mut queue = VecDeque::from([window]);
    let mut found: Option<(CfRef, String)> = None;
    for _ in 0..MAX_REBIND_WINDOW_NODES {
        let Some(cur) = queue.pop_front() else { break };
        check_fence()?;
        if !apply_deadline_timeout(cur.as_ptr(), deadline) {
            return Ok(None);
        }
        match ax_element_pid_checked(cur.as_ptr()) {
            Ok(actual) if actual == pid => {}
            Ok(_) => continue,
            Err(_) => return Ok(None),
        }
        let Ok(role_opt) = copy_ax_string_checked(cur.as_ptr(), "AXRole") else {
            return Ok(None);
        };
        let role = role_opt.unwrap_or_default();
        if roles_match_ax(&role, expected_role) && named(&cur) {
            let role = match check_live_element_probe(cur.as_ptr(), mode) {
                Ok(role) => role,
                Err(PointProbeError::Refusal(refusal)) => return Err(refusal),
                Err(PointProbeError::Ax(..)) => return Ok(None),
            };
            if in_place(&cur)? && found.replace((cur.clone(), role)).is_some() {
                return Ok(None);
            }
        }
        // Asking a page for the label is one call; walking its groups would use up the time.
        let hits = if role == "AXWebArea" { search_page(&cur, expected_label) } else { Vec::new() };
        if hits.len() > 32 {
            return Ok(None);
        }
        if hits.is_empty() {
            let Ok(children) = copy_ax_element_array_paged_checked(cur.as_ptr(), "AXChildren", 65) else {
                return Ok(None);
            };
            if children.len() > 64 {
                return Ok(None);
            }
            queue.extend(children.into_iter().filter(|c| visited.insert(c)));
        }
        for hit in hits {
            let mut up = copy_ax_parent_strict(hit.as_ptr(), deadline).ok().flatten();
            for _ in 0..4 {
                let Some(parent) = up else { break };
                let role = copy_ax_string(parent.as_ptr(), "AXRole");
                if matches!(role.as_deref(), Some("AXWebArea" | "AXWindow" | "AXApplication")) {
                    break;
                }
                up = copy_ax_parent_strict(parent.as_ptr(), deadline).ok().flatten();
                if visited.insert(&parent) {
                    queue.push_back(parent);
                }
            }
            if visited.insert(&hit) {
                queue.push_back(hit);
            }
        }
    }
    if !queue.is_empty() {
        return Ok(None);
    }
    Ok(found)
}

fn search_page(page: &CfRef, label: &str) -> Vec<CfRef> {
    let search = |query: &str| super::ax::web_area_search_predicate(page.as_ptr(), 33, false, Some(query));
    let query = rebind_search_query(label);
    if query.is_empty() {
        return Vec::new();
    }
    let hits = search(&query);
    match rebind_short_search_query(&query).filter(|_| hits.is_empty()) {
        Some(short) => search(&short),
        None => hits,
    }
}

fn map_special_virtual_key(vk: i64) -> Option<&'static str> {
    super::keyboard::macos_virtual_keycode_name(vk)
}

fn map_special_menu_glyph(glyph: i64) -> Option<&'static str> {
    Some(match glyph {
        0x02 | 0x03 => "tab",
        0x04 | 0x0B..=0x0D => "return",
        0x09 => "space",
        0x0A => "forward_delete",
        0x17 => "backspace",
        0x1B => "escape",
        0x62 => "pageup",
        0x64 => "left",
        0x65 => "right",
        0x68 => "up",
        0x6A => "down",
        0x6B => "pagedown",
        0x6E => "power",
        0x6F => "f1",
        0x70 => "f2",
        0x71 => "f3",
        0x72 => "f4",
        0x73 => "f5",
        0x74 => "f6",
        0x75 => "f7",
        0x76 => "f8",
        0x77 => "f9",
        0x78 => "f10",
        0x79 => "f11",
        0x7A => "f12",
        _ => return None,
    })
}

fn join_shortcut(key: &str, mods: Option<i64>) -> String {
    let bits = mods.unwrap_or(0);
    let mut parts: Vec<&str> = Vec::new();
    if bits & (1 << 2) != 0 {
        parts.push("Control_L");
    }
    if bits & (1 << 1) != 0 {
        parts.push("Alt_L");
    }
    if bits & (1 << 0) != 0 {
        parts.push("Shift_L");
    }
    if bits & (1 << 3) == 0 {
        parts.push("Super_L");
    }
    parts.push(key);
    parts.join("+")
}

/// A menu item's shortcut as macOS stores it: a character, a key code or a glyph, any of which may be set.
#[derive(Debug, Default)]
pub(super) struct MenuKey {
    cmd_char: Option<String>,
    mods: Option<i64>,
    virtual_key: Option<i64>,
    glyph: Option<i64>,
}

impl MenuKey {
    /// From a batch that has the [`MENU_SHORTCUT_ATTRS`] from `first` on.
    pub(super) fn read(batch: &CfRef, first: isize) -> Result<Self, i32> {
        Ok(Self {
            cmd_char: batch_string_checked(batch, first)?,
            mods: batch_i64_checked(batch, first + 1)?,
            virtual_key: batch_i64_checked(batch, first + 2)?,
            glyph: batch_i64_checked(batch, first + 3)?,
        })
    }

    /// Every chord the item may answer to. They are decoded apart, so a harmless character never hides a blocked key;
    /// a key without a name counts only when there is no character.
    fn candidates(&self) -> Vec<String> {
        let mut out = Vec::with_capacity(3);
        let char_key = self.cmd_char.as_deref().and_then(|raw| match raw {
            " " => Some("space"),
            "\u{1b}" => Some("escape"),
            "\u{08}" => Some("backspace"),
            "\u{7f}" => Some("delete"),
            "\t" => Some("tab"),
            "\r" | "\n" => Some("return"),
            other => Some(other.trim()).filter(|k| !k.is_empty()),
        });
        out.extend(char_key.map(|k| join_shortcut(k, self.mods)));
        if let Some(vk) = self.virtual_key.filter(|&v| v != 0) {
            let key = map_special_virtual_key(vk).or(char_key.is_none().then_some("\u{E000}"));
            out.extend(key.map(|k| join_shortcut(k, self.mods)));
        }
        if let Some(glyph) = self.glyph.filter(|&v| v != 0) {
            let key = map_special_menu_glyph(glyph).or(out.is_empty().then_some("\u{E000}"));
            out.extend(key.map(|k| join_shortcut(k, self.mods)));
        }
        out
    }
}

/// The one shortcut to show: a chord that is always blocked, else one blocked in the background, else the first.
pub(super) fn select_menu_shortcut(key: &MenuKey) -> Option<String> {
    let candidates = key.candidates();
    [DeliveryMode::Foreground, DeliveryMode::Background]
        .into_iter()
        .find_map(|mode| {
            candidates.iter().find(|sc| blocked_menu_item_reason_in_mode("AXMenuItem", "", Some(sc), mode).is_some())
        })
        .or(candidates.first())
        .cloned()
}

const MENU_ITEM_ATTRS: &[&str] = &[
    "AXRole",
    "AXTitle",
    "AXEnabled",
    "AXMenuItemCmdChar",
    "AXMenuItemCmdModifiers",
    "AXMenuItemCmdVirtualKey",
    "AXMenuItemCmdGlyph",
];

/// Outcome of scanning an application's `AXMenuBar` for a background `Cmd+<key>` menu shortcut.
pub(super) enum MenuShortcutLookup {
    Found { element: CfRef, title: String },
    Blocked(String),
    None,
}

const MENU_SHORTCUT_LOOKUP_BUDGET: Duration = Duration::from_millis(600);
const MAX_MENU_SHORTCUT_NODES: usize = 768;
const MAX_MENU_SHORTCUT_DEPTH: usize = 7;

/// Pure matcher verifying any of a menu item's decoded shortcut candidates matches
/// `target_normalized` without conflating `Fn`/Globe (`1 << 4`) modifiers with plain Command shortcuts.
#[must_use]
fn menu_item_matches_shortcut(target_normalized: &str, key: &MenuKey) -> Option<String> {
    if key.mods.is_some_and(|m| (m & (1 << 4)) != 0) {
        return None;
    }
    let canon = |s: &str| {
        s.strip_suffix("+delete").map_or_else(
            || {
                if s == "delete" { "backspace".to_string() } else { s.to_string() }
            },
            |p| format!("{p}+backspace"),
        )
    };
    let want = canon(target_normalized);
    key.candidates().into_iter().find(|raw| normalize_key_chord(raw).ok().is_some_and(|norm| canon(&norm) == want))
}

/// Walk `pid`'s native `AXMenuBar` in menu-bar DFS order (App -> File -> Edit -> View -> ...,
/// skipping the Apple menu and unreadable top-level entries) to locate the first enabled
/// `AXMenuItem` bound to `normalized` (e.g. `cmd+s`, `cmd+z`). DFS avoids triggering lazy
/// `menuNeedsUpdate:` across unrelated later menus (e.g. LibreOffice's 12 top-level menus)
/// before reaching `File > Save` or `Edit > Undo`. Enforces menu policy blocks fail-closed.
pub(super) fn find_background_menu_shortcut_item(pid: u32, normalized: &str, mode: DeliveryMode) -> MenuShortcutLookup {
    let deadline = Instant::now() + MENU_SHORTCUT_LOOKUP_BUDGET;
    let Some(app_el) = ax_app(pid, HIT_PARENT_TIMEOUT_SECS) else {
        return MenuShortcutLookup::None;
    };
    if !apply_deadline_timeout(app_el.as_ptr(), deadline) {
        return MenuShortcutLookup::Blocked("menu bar policy lookup timed out".into());
    }
    let bar = match copy_ax_raw(app_el.as_ptr(), "AXMenuBar") {
        Ok(Some(val)) => {
            // SAFETY: Verifies `val` is an AXUIElementRef before using it as an AX handle.
            if unsafe { CFGetTypeID(val.as_ptr()) != AXUIElementGetTypeID() } {
                return MenuShortcutLookup::Blocked("AXMenuBar returned non-AXUIElement".into());
            }
            val
        }
        Ok(None) => return MenuShortcutLookup::None,
        Err(rc) => {
            return MenuShortcutLookup::Blocked(format!(
                "AXMenuBar query failed (AXError {rc}); refusing background command shortcut fail-closed"
            ));
        }
    };
    if ax_element_pid_checked(bar.as_ptr()).ok() != Some(pid) || !apply_deadline_timeout(bar.as_ptr(), deadline) {
        return MenuShortcutLookup::Blocked("AXMenuBar ownership or deadline could not be verified".into());
    }

    let mut top_items: Vec<CfRef> = Vec::new();
    const MAX_MENUBAR_TOP_ITEMS: usize = 32;
    let bar_children = match copy_ax_element_array_paged_checked(bar.as_ptr(), "AXChildren", MAX_MENUBAR_TOP_ITEMS + 1)
    {
        Ok(children) if children.len() > MAX_MENUBAR_TOP_ITEMS => {
            return MenuShortcutLookup::Blocked(
                "AXMenuBar exceeded top-level item limit; refusing background command shortcut fail-closed".into(),
            );
        }
        Ok(children) => children,
        Err(rc) => {
            return MenuShortcutLookup::Blocked(format!(
                "AXMenuBar children query failed (AXError {rc}); refusing background command shortcut fail-closed"
            ));
        }
    };
    for (idx, top_item) in bar_children.into_iter().enumerate() {
        if Instant::now() >= deadline {
            return MenuShortcutLookup::Blocked("menu bar policy scan timed out".into());
        }
        match ax_element_pid_checked(top_item.as_ptr()) {
            Ok(item_pid) if item_pid == pid => {}
            Ok(_) => continue,
            Err(rc) => {
                return MenuShortcutLookup::Blocked(format!(
                    "AXMenuBarItem ownership query failed (AXError {rc}); refusing background command shortcut fail-closed"
                ));
            }
        }
        match read_menubar_item_labels(top_item.as_ptr(), deadline) {
            Ok((title, desc)) => {
                if (idx == 0 && is_blocked_menubar_labels(title.as_deref(), desc.as_deref()))
                    || title.as_deref().is_some_and(is_apple_menu_label)
                    || desc.as_deref().is_some_and(is_apple_menu_label)
                {
                    continue;
                }
            }
            Err(rc) => {
                return MenuShortcutLookup::Blocked(format!(
                    "AXMenuBarItem label query failed (AXError {rc}); refusing background command shortcut fail-closed"
                ));
            }
        }
        top_items.push(top_item);
    }

    // DFS stack pushed in reverse order so menu-bar order (App, File, Edit, ...) is searched first.
    let mut stack: Vec<(CfRef, usize)> = top_items.into_iter().rev().map(|el| (el, 1)).collect();
    let mut visited = 0usize;
    while let Some((el, depth)) = stack.pop() {
        if Instant::now() >= deadline || !apply_deadline_timeout(el.as_ptr(), deadline) {
            return MenuShortcutLookup::Blocked("menu bar policy scan timed out".into());
        }
        if visited >= MAX_MENU_SHORTCUT_NODES {
            return MenuShortcutLookup::Blocked("menu bar policy scan exceeded node budget".into());
        }
        visited += 1;
        if depth >= 3 {
            let batch = match copy_attrs(el.as_ptr(), MENU_ITEM_ATTRS) {
                Ok(batch) => batch,
                Err(rc) => {
                    return MenuShortcutLookup::Blocked(format!(
                        "menu item attribute batch failed (AXError {rc}); refusing background command shortcut fail-closed"
                    ));
                }
            };
            let role = match batch_string_checked(&batch, 0) {
                Ok(role) => role,
                Err(rc) => {
                    return MenuShortcutLookup::Blocked(format!(
                        "menu item AXRole read failed (AXError {rc}); refusing background command shortcut fail-closed"
                    ));
                }
            };
            if role.as_deref() == Some("AXMenuItem") {
                match evaluate_menu_shortcut_attrs(
                    normalized,
                    mode,
                    batch_string_checked(&batch, 1),
                    batch_string_checked(&batch, 3),
                    batch_i64_checked(&batch, 4),
                    batch_i64_checked(&batch, 5),
                    batch_i64_checked(&batch, 6),
                    batch_bool_checked(&batch, 2),
                ) {
                    MenuAttrMatch::NoMatch => {}
                    MenuAttrMatch::Blocked(reason) => return MenuShortcutLookup::Blocked(reason),
                    MenuAttrMatch::Matched { title, enabled } => {
                        if ax_element_pid_checked(el.as_ptr()).ok() != Some(pid) {
                            return MenuShortcutLookup::Blocked(
                                "menu item process identity could not be verified".into(),
                            );
                        }
                        if enabled != Some(false) {
                            return MenuShortcutLookup::Found { element: el, title };
                        }
                    }
                }
            }
        }
        if depth >= MAX_MENU_SHORTCUT_DEPTH {
            match copy_ax_element_array_paged_checked(el.as_ptr(), "AXChildren", 1) {
                Ok(c) if c.is_empty() => continue,
                Ok(_) => {
                    return MenuShortcutLookup::Blocked(
                        "menu bar policy scan exceeded depth limit; refusing background command shortcut fail-closed"
                            .into(),
                    );
                }
                Err(rc) => {
                    return MenuShortcutLookup::Blocked(format!(
                        "menu depth probe failed (AXError {rc}); refusing background command shortcut fail-closed"
                    ));
                }
            }
        }
        let max_children = if depth == 1 { 4 } else { 64 };
        let children = match copy_ax_element_array_paged_checked(el.as_ptr(), "AXChildren", max_children + 1) {
            Ok(children) if children.len() > max_children => {
                return MenuShortcutLookup::Blocked(
                    "menu exceeded child budget; refusing background command shortcut fail-closed".into(),
                );
            }
            Ok(children) => children,
            Err(rc) => {
                return MenuShortcutLookup::Blocked(format!(
                    "menu children query failed (AXError {rc}); refusing background command shortcut fail-closed"
                ));
            }
        };
        for child in children.into_iter().rev() {
            if Instant::now() >= deadline {
                return MenuShortcutLookup::Blocked("menu bar policy scan timed out".into());
            }
            if depth == 1 {
                if !apply_deadline_timeout(child.as_ptr(), deadline) {
                    return MenuShortcutLookup::Blocked("menu bar policy scan timed out".into());
                }
                match ax_element_pid_checked(child.as_ptr()) {
                    Ok(child_pid) if child_pid == pid => {}
                    Ok(_) => continue,
                    Err(rc) => {
                        return MenuShortcutLookup::Blocked(format!(
                            "menu child ownership query failed (AXError {rc}); refusing background command shortcut fail-closed"
                        ));
                    }
                }
                match copy_ax_string_checked(child.as_ptr(), "AXRole") {
                    Ok(role) if role.as_deref() == Some("AXMenu") => {}
                    Ok(_) => continue,
                    Err(rc) => {
                        return MenuShortcutLookup::Blocked(format!(
                            "menu AXRole read failed (AXError {rc}); refusing background command shortcut fail-closed"
                        ));
                    }
                }
            }
            stack.push((child, depth + 1));
        }
    }

    MenuShortcutLookup::None
}

#[derive(Debug, PartialEq, Eq)]
enum MenuAttrMatch {
    NoMatch,
    Blocked(String),
    Matched { title: String, enabled: Option<bool> },
}

/// Evaluates batched `AXMenuItem` attributes fail-closed: any AX error reading shortcut bindings or
/// a matching item's title returns `Blocked` so callers never fall through to raw key delivery.
#[allow(clippy::too_many_arguments)]
fn evaluate_menu_shortcut_attrs(
    normalized: &str,
    mode: DeliveryMode,
    title: Result<Option<String>, i32>,
    cmd_char: Result<Option<String>, i32>,
    mods: Result<Option<i64>, i32>,
    virtual_key: Result<Option<i64>, i32>,
    glyph: Result<Option<i64>, i32>,
    enabled: Result<Option<bool>, i32>,
) -> MenuAttrMatch {
    let (Ok(cmd_char), Ok(mods), Ok(virtual_key), Ok(glyph)) = (cmd_char, mods, virtual_key, glyph) else {
        return MenuAttrMatch::Blocked(
            "menu item shortcut attributes could not be read for policy verification".into(),
        );
    };
    let key = MenuKey { cmd_char, mods, virtual_key, glyph };
    let Some(raw_sc) = menu_item_matches_shortcut(normalized, &key) else {
        return MenuAttrMatch::NoMatch;
    };
    let Ok(title_opt) = title else {
        return MenuAttrMatch::Blocked("menu item title could not be read for policy verification".into());
    };
    let Ok(enabled) = enabled else {
        return MenuAttrMatch::Blocked("menu item enabled state could not be read for policy verification".into());
    };
    let title = title_opt.unwrap_or_default();
    let policy_sc = select_menu_shortcut(&key).unwrap_or(raw_sc);
    if let Some(reason) = blocked_menu_item_reason_in_mode("AXMenuItem", &title, Some(&policy_sc), mode) {
        return MenuAttrMatch::Blocked(reason.to_string());
    }
    MenuAttrMatch::Matched { title, enabled }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn menu_shortcut_eval_fails_closed_on_ax_attribute_errors() {
        // AX error on shortcut bindings blocks fallback raw key dispatch.
        let bad_shortcut = evaluate_menu_shortcut_attrs(
            "cmd+s",
            DeliveryMode::Background,
            Ok(Some("Save".into())),
            Err(-25204),
            Ok(Some(0)),
            Ok(None),
            Ok(None),
            Ok(Some(true)),
        );
        assert!(matches!(bad_shortcut, MenuAttrMatch::Blocked(_)));

        // AX error on title of a matching shortcut blocks fallback raw key dispatch.
        let bad_title = evaluate_menu_shortcut_attrs(
            "cmd+s",
            DeliveryMode::Background,
            Err(-25204),
            Ok(Some("S".into())),
            Ok(Some(0)),
            Ok(None),
            Ok(None),
            Ok(Some(true)),
        );
        assert!(matches!(bad_title, MenuAttrMatch::Blocked(_)));

        // AX error on AXEnabled of a matching shortcut blocks fallback raw key dispatch.
        let bad_enabled = evaluate_menu_shortcut_attrs(
            "shift+cmd+s",
            DeliveryMode::Background,
            Ok(Some("Save As…".into())),
            Ok(Some("S".into())),
            Ok(Some(1)),
            Ok(None),
            Ok(None),
            Err(-25204),
        );
        assert!(matches!(bad_enabled, MenuAttrMatch::Blocked(_)));

        // Omitted AXEnabled on a matching shortcut still surfaces the item so dialog ellipsis guard runs.
        let omitted_enabled = evaluate_menu_shortcut_attrs(
            "shift+cmd+s",
            DeliveryMode::Background,
            Ok(Some("Save As…".into())),
            Ok(Some("S".into())),
            Ok(Some(1)),
            Ok(None),
            Ok(None),
            Ok(None),
        );
        assert_eq!(omitted_enabled, MenuAttrMatch::Matched { title: "Save As…".into(), enabled: None });

        // AX error on title of an unrelated non-matching item does not block.
        let unrelated = evaluate_menu_shortcut_attrs(
            "cmd+s",
            DeliveryMode::Background,
            Err(-25204),
            Ok(Some("Z".into())),
            Ok(Some(0)),
            Ok(None),
            Ok(None),
            Ok(Some(true)),
        );
        assert_eq!(unrelated, MenuAttrMatch::NoMatch);

        // Matching blocked title returns Blocked; matching safe enabled item returns Matched.
        let blocked = evaluate_menu_shortcut_attrs(
            "cmd+k",
            DeliveryMode::Background,
            Ok(Some("Empty Trash".into())),
            Ok(Some("K".into())),
            Ok(Some(0)),
            Ok(None),
            Ok(None),
            Ok(Some(true)),
        );
        assert!(matches!(blocked, MenuAttrMatch::Blocked(_)));

        let allowed = evaluate_menu_shortcut_attrs(
            "cmd+s",
            DeliveryMode::Background,
            Ok(Some("Save".into())),
            Ok(Some("S".into())),
            Ok(Some(0)),
            Ok(None),
            Ok(None),
            Ok(Some(true)),
        );
        assert_eq!(allowed, MenuAttrMatch::Matched { title: "Save".into(), enabled: Some(true) });

        // Multi-candidate shortcut (cmd_char + virtual_key) matches either candidate so policy cannot miss.
        let via_vk = evaluate_menu_shortcut_attrs(
            "cmd+backspace",
            DeliveryMode::Background,
            Ok(Some("Delete".into())),
            Ok(Some("D".into())),
            Ok(Some(0)),
            Ok(Some(51)), // kVK_Delete (backspace)
            Ok(None),
            Ok(Some(true)),
        );
        assert_eq!(via_vk, MenuAttrMatch::Matched { title: "Delete".into(), enabled: Some(true) });

        // Blocked virtual_key (shift+cmd+backspace = Empty Trash) must still block even when cmd_char and title look harmless.
        let blocked_via_vk = evaluate_menu_shortcut_attrs(
            "shift+cmd+backspace",
            DeliveryMode::Background,
            Ok(Some("Save".into())),
            Ok(Some("S".into())),
            Ok(Some(1)),
            Ok(Some(51)), // kVK_Delete (backspace)
            Ok(None),
            Ok(Some(true)),
        );
        assert!(matches!(blocked_via_vk, MenuAttrMatch::Blocked(_)));
    }

    fn key(cmd_char: &str, mods: i64, virtual_key: Option<i64>) -> MenuKey {
        MenuKey { cmd_char: Some(cmd_char.into()), mods: Some(mods), virtual_key, glyph: None }
    }

    #[test]
    fn a_sheet_is_recognized_only_by_its_exact_frame() {
        let sheet = Rect { x: 351.0, y: 285.0, width: 390.0, height: 218.0 };
        assert!(super::same_frame(sheet, Rect { width: 389.5, ..sheet }));
        assert!(!super::same_frame(sheet, Rect { x: 253.0, y: 150.0, width: 586.0, height: 488.0 }));
        assert!(!super::same_frame(sheet, Rect { height: 260.0, ..sheet }));
    }

    #[test]
    fn transient_read_restarts_the_probe_once_under_one_deadline() {
        let mut deadlines = Vec::new();
        let result = verify_point_with_recovery(
            |deadline| {
                deadlines.push(deadline);
                if deadlines.len() == 1 {
                    Err(PointProbeError::Ax("ancestor walk", K_AX_ERROR_CANNOT_COMPLETE))
                } else {
                    Ok(PointProbe::Verified)
                }
            },
            || Ok(()),
        );
        assert!(result.is_ok());
        assert_eq!(deadlines.len(), 2);
        assert_eq!(deadlines[1] - deadlines[0], POINT_RECOVERY_BUDGET - POINT_PROBE_BUDGET);
    }

    #[test]
    fn retry_never_retries_a_policy_refusal_or_runs_after_revocation() {
        let covered = ActionEffect::refused(RefusalCode::CoveredTarget, "wrong window");
        assert_eq!(
            verify_point_with_recovery(|_| Err(covered.clone().into()), || panic!("policy refusal was retried")),
            Err(covered),
        );
        let revoked = ActionEffect::refused(RefusalCode::LeaseRevoked, "permission revoked");
        let mut calls = 0;
        assert_eq!(
            verify_point_with_recovery(
                |_| {
                    calls += 1;
                    Err(PointProbeError::Ax("hit-test", K_AX_ERROR_CANNOT_COMPLETE))
                },
                || Err(revoked.clone()),
            ),
            Err(revoked),
        );
        assert_eq!(calls, 1);
    }

    #[test]
    fn an_incomplete_probe_cannot_recover_without_a_live_hit() {
        let mut calls = 0;
        let result = verify_point_with_recovery(
            |_| {
                calls += 1;
                if calls == 1 {
                    Err(PointProbeError::Ax("ancestor walk", K_AX_ERROR_CANNOT_COMPLETE))
                } else {
                    Ok(PointProbe::NoHit)
                }
            },
            || Ok(()),
        );
        assert!(matches!(result, Err(ActionEffect::Refused { code: RefusalCode::StaleElement, .. })));
        assert_eq!(calls, 2);
    }

    #[test]
    fn invalid_ui_element_ax_error_maps_cleanly_to_stale_element_without_retry() {
        let eff = PointProbeError::Ax("attribute batch", K_AX_ERROR_INVALID_UI_ELEMENT).into_effect();
        assert_eq!(eff.refusal_code(), Some(RefusalCode::StaleElement));

        let mut calls = 0;
        let res = verify_point_with_recovery(
            |_| {
                calls += 1;
                Err(PointProbeError::Ax("hit-test", K_AX_ERROR_INVALID_UI_ELEMENT))
            },
            || panic!("invalid UI element (-25202) should fail closed immediately without retry"),
        );
        assert_eq!(calls, 1);
        assert!(matches!(res, Err(ActionEffect::Refused { code: RefusalCode::StaleElement, .. })));
    }

    #[test]
    fn blocked_virtual_key_beats_benign_printable_cmd_char() {
        // CmdChar = "a" (benign), CmdVirtualKey = 0x0C (ANSI 'q'), mods = 4 (Control+Cmd+Q = Lock Screen)
        let selected = select_menu_shortcut(&key("a", 4, Some(0x0C)));
        assert_eq!(selected.as_deref(), Some("Control_L+Super_L+q"));
        // Globally blocked Empty Trash (shift+cmd+backspace, vk=0x33, mods=1) beats clipboard-only shift+cmd+v
        let trash = select_menu_shortcut(&key("v", 1, Some(0x33)));
        assert_eq!(trash.as_deref(), Some("Shift_L+Super_L+backspace"));
    }

    #[test]
    fn a_key_nobody_can_name_is_blocked_unless_the_item_also_has_a_character() {
        let blocked = |key: &MenuKey| {
            select_menu_shortcut(key).is_some_and(|sc| {
                blocked_menu_item_reason_in_mode("AXMenuItem", "", Some(&sc), DeliveryMode::Foreground).is_some()
            })
        };
        assert!(blocked(&MenuKey { virtual_key: Some(0x7F), ..MenuKey::default() }));
        assert!(blocked(&MenuKey { glyph: Some(0x01), ..MenuKey::default() }));
        assert!(!blocked(&key(",", 0, Some(0x7F))));
        assert!(!blocked(&MenuKey::default()), "most items have no shortcut");
    }

    #[test]
    fn mid_probe_invalid_ui_element_retries_once_and_never_weakens_security() {
        // Dynamic node destroyed after hit-test succeeded (`attribute batch` / `ancestor walk`):
        // restarts the entire probe once from scratch under the recovery budget.
        for stage in ["attribute batch", "ancestor walk", "PID verification"] {
            let mut calls = 0;
            let res = verify_point_with_recovery(
                |_| {
                    calls += 1;
                    if calls == 1 {
                        Err(PointProbeError::Ax(stage, K_AX_ERROR_INVALID_UI_ELEMENT))
                    } else {
                        Ok(PointProbe::Verified)
                    }
                },
                || Ok(()),
            );
            assert!(res.is_ok(), "stage {stage} should recover on single retry");
            assert_eq!(calls, 2);
        }

        // If the replacement node is a password field, the retry propagates `PasswordField` fail-closed.
        let mut pw_calls = 0;
        let pw_res = verify_point_with_recovery(
            |_| {
                pw_calls += 1;
                if pw_calls == 1 {
                    Err(PointProbeError::Ax("attribute batch", K_AX_ERROR_INVALID_UI_ELEMENT))
                } else {
                    Err(ActionEffect::refused(RefusalCode::PasswordField, "secure field").into())
                }
            },
            || Ok(()),
        );
        assert_eq!(pw_calls, 2);
        assert_eq!(pw_res.err().and_then(|e| e.refusal_code()), Some(RefusalCode::PasswordField));

        // A persistent mid-probe failure (invalid element or AX transport) stops after one retry and fails closed
        // as `StaleElement`, never as a password or chord refusal.
        for err in [K_AX_ERROR_INVALID_UI_ELEMENT, K_AX_ERROR_CANNOT_COMPLETE] {
            let mut persist_calls = 0;
            let persist_res = verify_point_with_recovery(
                |_| {
                    persist_calls += 1;
                    Err(PointProbeError::Ax("ancestor walk", err))
                },
                || Ok(()),
            );
            assert_eq!(persist_calls, 2);
            assert_eq!(persist_res.err().and_then(|e| e.refusal_code()), Some(RefusalCode::StaleElement));
        }
    }

    #[test]
    fn rebind_bounds_match_checks_overlap_shift_tolerance_and_rejects_distant_nodes() {
        let exp = Rect { x: 100.0, y: 200.0, width: 120.0, height: 30.0 };
        assert!(rebind_bounds_match(exp, Some(exp)));
        // A list row that slid by 40 points is still the one; a button 400 points away is not.
        assert!(rebind_bounds_match(exp, Some(Rect { y: 240.0, ..exp })));
        assert!(!rebind_bounds_match(exp, Some(Rect { x: 520.0, y: 600.0, ..exp })));
        assert!(!rebind_bounds_match(exp, None), "without a place it can't be proven");
    }

    #[test]
    fn rebind_label_matching_is_exact_and_never_confuses_opposites() {
        assert!(labels_match_exact("Save", "Save"));
        assert!(labels_match_exact("  Save  ", "save"));
        assert!(labels_match_exact("Open   read-only\tattachment", "open read-only attachment"));
        assert!(!labels_match_exact("Don't Save", "Save"));
        assert!(!labels_match_exact("Save", "Don't Save"));
        assert!(!labels_match_exact("Don't Allow", "Allow"));
        assert!(!labels_match_exact("Allow", "Don't Allow"));
        assert!(!labels_match_exact("Book", "OK"));
        assert!(!labels_match_exact("OK", "Book"));
        assert!(!labels_match_exact("", ""));
        // Truncated labels ending with `…` (>= 12 normalized chars before `…`) match full live labels.
        assert!(labels_match_exact(
            "Ione Pell Oct 10, 4:08 PM NAR-773 bench amplifier repair invoice",
            "Ione Pell Oct 10, 4:08 PM NAR-773 bench amplifier…"
        ));
        assert!(labels_match_exact("Project Plan Q4 draft", "project   plan\t…"));
        assert!(labels_match_exact("123456789012 trailing text", "123456789012…"));
        // Short prefixes (< 12 normalized chars before `…`) and non-matching prefixes are rejected.
        assert!(!labels_match_exact("12345678901 trailing text", "12345678901…"));
        assert!(!labels_match_exact("short label trailing text", "   short   …"));
        assert!(!labels_match_exact("Save changes now", "Save…"));
        assert!(!labels_match_exact("Don't Save changes", "Save…"));
        assert!(!labels_match_exact("Actual Prefix Text here", "Other Prefix Text…"));
        assert_eq!(rebind_search_query("Ione Pell Oct 10, 4:08 PM…"), "Ione Pell Oct 10, 4:08 PM");
        assert_eq!(rebind_short_search_query("Ione Pell Oct 10, 4:08 PM"), Some("Ione Pell".to_string()));
        assert_eq!(rebind_short_search_query("Ione Pell"), None);
    }

    #[test]
    fn menu_item_shortcut_matching_respects_modifiers_and_fn_bit() {
        assert!(menu_item_matches_shortcut("cmd+s", &key("S", 0, None)).is_some());
        assert!(menu_item_matches_shortcut("cmd+z", &key("Z", 0, None)).is_some());
        assert!(menu_item_matches_shortcut("shift+cmd+z", &key("Z", 1, None)).is_some());
        assert!(menu_item_matches_shortcut("cmd+s", &key("S", 1, None)).is_none());
        assert!(menu_item_matches_shortcut("cmd+s", &key("S", 1 << 3, None)).is_none());
        assert!(menu_item_matches_shortcut("cmd+c", &key("C", 1 << 4, None)).is_none());
    }

    #[test]
    fn detached_hit_requires_onscreen_bounds_and_no_covering_same_pid_window() {
        let win = Rect { x: 350.0, y: 150.0, width: 1180.0, height: 780.0 };
        let sibling_aside = WindowOverlayRecord {
            window_id: 88,
            owner_pid: 42,
            layer: 0,
            bounds: Rect { x: 1233.0, y: 193.0, width: 285.0, height: 89.0 },
        };
        let covering_dialog = WindowOverlayRecord {
            window_id: 99,
            owner_pid: 42,
            layer: 0,
            bounds: Rect { x: 500.0, y: 200.0, width: 400.0, height: 220.0 },
        };
        let tiny_tooltip = WindowOverlayRecord {
            window_id: 100,
            owner_pid: 42,
            layer: 3,
            bounds: Rect { x: 640.0, y: 250.0, width: 40.0, height: 20.0 },
        };
        let context_menu = WindowOverlayRecord {
            window_id: 101,
            owner_pid: 42,
            layer: 101,
            bounds: Rect { x: 640.0, y: 250.0, width: 180.0, height: 220.0 },
        };
        // Uncovered point inside on-screen window with non-overlapping sibling popup passes.
        assert!(detached_hit_belongs_to_unobscured_window(42, 62, (660.0, 268.0), Some(win), &[sibling_aside], false));
        // Tiny non-window tooltip does not falsely block.
        assert!(detached_hit_belongs_to_unobscured_window(42, 62, (660.0, 268.0), Some(win), &[tiny_tooltip], false));
        // Real same-PID dialog covering the point fails closed.
        assert!(!detached_hit_belongs_to_unobscured_window(
            42,
            62,
            (660.0, 268.0),
            Some(win),
            &[covering_dialog],
            false
        ));
        // Non-menu detached hit under a large same-PID layer>0 overlay still fails closed.
        assert!(!detached_hit_belongs_to_unobscured_window(42, 62, (660.0, 268.0), Some(win), &[context_menu], false));
        // Detached native context menu (`AXMenu -> AXApplication`) over its own layer=101 overlay is allowed,
        // while a layer=0 sibling window covering the point still fails closed.
        assert!(detached_hit_belongs_to_unobscured_window(42, 62, (660.0, 268.0), Some(win), &[context_menu], true));
        assert!(!detached_hit_belongs_to_unobscured_window(
            42,
            62,
            (660.0, 268.0),
            Some(win),
            &[covering_dialog, context_menu],
            true
        ));
        // Off-screen / inactive-Space window (`None` bounds) fails closed.
        assert!(!detached_hit_belongs_to_unobscured_window(42, 62, (660.0, 268.0), None, &[], false));
        assert!(!detached_hit_belongs_to_unobscured_window(42, 62, (660.0, 268.0), None, &[context_menu], true));
        // Point outside window bounds fails closed for non-menus.
        assert!(!detached_hit_belongs_to_unobscured_window(42, 62, (100.0, 100.0), Some(win), &[], false));
    }

    #[test]
    fn aria_menubar_inside_window_or_web_area_never_skips_window_isolation() {
        assert!(is_native_app_menubar(true, false, false, None));
        assert!(!is_native_app_menubar(false, false, false, None));
        assert!(!is_native_app_menubar(true, true, false, None));
        assert!(!is_native_app_menubar(true, false, true, None));
        assert!(!is_native_app_menubar(true, true, true, Some(200)));
        assert!(!is_native_app_menubar(true, false, false, Some(200)));
    }
}
