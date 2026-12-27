//! Bringing an app to the front, and proof of where the pointer and the keyboard would land before either is used. Every
//! change passes the fence first.

#![allow(unsafe_code, reason = "isolated macOS Accessibility & WindowServer verification FFI")]

use std::ffi::c_void;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use crate::platform::foreground_lease::{ForegroundNow, foreground_held};
use crate::platform::planner::is_same_pid_foreground_target;
use crate::protocol::DeliveryMode;
use crate::receipt::{ActionEffect, RefusalCode};

use super::ax::{
    APP_MESSAGING_TIMEOUT_SECS, attached_sheet_window_ids, copy_ax_string, element_window_id, find_ax_window,
};
use super::ax_actions::try_select_via_parent_selected_children;
use super::ax_filters::{
    ancestors, ax_app, ax_element_pid, ax_hit, ax_perform, copy_ax_ui_element, copy_ax_ui_element_checked, is_same,
    set_ax_timeout_secs, set_ax_true,
};
use super::ax_security::check_live_element;
use super::capture::{
    SystemBackdropKind, find_nonnegative_layer_window_by_id, foreground_window_hits, query_above_window_records,
};
use super::cf_helpers::{
    ax_window_id, bundle_identifier_for_path, bundle_root_from_exec, frontmost_application_pid, optional_spis,
    process_path, query_session_security, resolve_process_identity_from_exec,
};
use super::fence::check_fence;
use super::ffi::{AXUIElementCreateSystemWide, CfRef, K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_INVALID_UI_ELEMENT};
use super::objc_rt::{AutoreleasePool, ensure_appkit_loaded, objc_class, objc_msgSend, objc_sel};

/// `NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps`.
const NS_APP_ACTIVATE_ALL_AND_IGNORING_OTHERS: usize = (1 << 0) | (1 << 1);
const MAX_FOCUS_DESCENDANT_HOPS: usize = 24;

/// Request activation via AppKit `NSRunningApplication.activateWithOptions:` so non-native
/// cross-platform apps (and apps with no windows, such as Finder on the desktop) reliably become
/// frontmost even when `AXFrontmost` is ignored.
pub(super) fn activate_running_application(pid: i32, options: usize) -> bool {
    let _pool = AutoreleasePool::new();
    if !ensure_appkit_loaded() {
        return false;
    }
    // SAFETY: Invokes documented AppKit `+[NSRunningApplication runningApplicationWithProcessIdentifier:]`
    // and `-[NSRunningApplication activateWithOptions:]` inside an active autorelease pool.
    unsafe {
        let Some(cls) = objc_class("NSRunningApplication") else {
            return false;
        };
        let Some(sel_by_pid) = objc_sel("runningApplicationWithProcessIdentifier:") else {
            return false;
        };
        let Some(sel_activate) = objc_sel("activateWithOptions:") else {
            return false;
        };
        let get_app: extern "C" fn(*mut c_void, *mut c_void, i32) -> *mut c_void =
            std::mem::transmute(objc_msgSend as *const c_void);
        let app = get_app(cls, sel_by_pid, pid);
        if app.is_null() {
            return false;
        }
        let activate: extern "C" fn(*mut c_void, *mut c_void, usize) -> u8 =
            std::mem::transmute(objc_msgSend as *const c_void);
        activate(app, sel_activate, options) != 0
    }
}

/// Secondary fallback when `NSRunningApplication.activateWithOptions:` returns NO from an
/// `LSUIElement` helper process on macOS 14+: invoke `SetFrontProcessWithOptions`.
fn activate_via_set_front_process(pid: u32) {
    let Some(set_front) = optional_spis().set_front_process_with_options else {
        return;
    };
    if let Some(psn) = super::cf_helpers::process_serial_number(pid) {
        // SAFETY: `psn` is a verified Carbon PSN for `pid`; `SetFrontProcessWithOptions` activates it.
        unsafe {
            let _ = set_front(&psn, 0);
        }
    }
}

fn activate_app_and_raise_window_inner(pid: u32, window_id: Option<u64>, is_live: &dyn Fn() -> bool) {
    if !is_live() {
        return;
    }
    let Ok(pid_i32) = i32::try_from(pid) else {
        return;
    };
    activate_via_set_front_process(pid);
    if let Some(app) = ax_app(pid, APP_MESSAGING_TIMEOUT_SECS) {
        if !is_live() {
            return;
        }
        let _ = set_ax_true(app.as_ptr(), "AXFrontmost");
    }
    if let Some(window) = window_id.and_then(|wid| is_live().then(|| find_ax_window(pid, wid)).flatten()) {
        if !is_live() {
            return;
        }
        let _ = ax_perform(window.as_ptr(), "AXRaise");
    }
    // Off the main thread `activateWithOptions:` blocks for a second, so it is only for when the calls above did nothing.
    let deadline = Instant::now() + Duration::from_millis(100);
    while frontmost_application_pid() != Some(pid) {
        if !is_live() {
            return;
        }
        if Instant::now() >= deadline {
            if is_live() {
                activate_running_application(pid_i32, NS_APP_ACTIVATE_ALL_AND_IGNORING_OTHERS);
            }
            break;
        }
        thread::sleep(Duration::from_millis(5));
    }
}

fn activate_app_and_raise_window(pid: u32, window_id: u64) -> Result<(), ActionEffect> {
    let fence_live = || check_fence().is_ok();
    activate_app_and_raise_window_inner(pid, Some(window_id), &fence_live);
    check_fence()
}

/// Final fallback when macOS 14+ Cooperative Activation ignores `NSRunningApplication` /
/// `SetFrontProcessWithOptions` from an `LSUIElement` helper: activate the already-running bundle
/// through LaunchServices (`/usr/bin/open -b <bundle_id>` or `<bundle_path>`) with a bounded wait.
fn activate_via_launch_services(pid: u32, is_live: &dyn Fn() -> bool) {
    if !is_live() {
        return;
    }
    let Some(exec_path) = process_path(pid) else {
        return;
    };
    let Some(bundle_path) = bundle_root_from_exec(&exec_path) else {
        return;
    };
    let mut cmd = Command::new("/usr/bin/open");
    if let Some(bundle_id) = bundle_identifier_for_path(&bundle_path) {
        cmd.args(["-b", &bundle_id]);
    } else {
        cmd.arg(&bundle_path);
    }
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    let Ok(mut child) = cmd.spawn() else {
        return;
    };
    let reap = |child: &mut std::process::Child| {
        let reap_deadline = Instant::now() + Duration::from_millis(40);
        loop {
            match child.try_wait() {
                Ok(Some(_)) | Err(_) => return,
                Ok(None) if Instant::now() >= reap_deadline => {
                    drop(child.kill());
                    drop(child.wait());
                    return;
                }
                Ok(None) => thread::sleep(Duration::from_millis(5)),
            }
        }
    };
    let deadline = Instant::now() + Duration::from_millis(300);
    loop {
        if frontmost_application_pid() == Some(pid) || !is_live() {
            reap(&mut child);
            break;
        }
        if let Ok(Some(_)) = child.try_wait() {
            break;
        }
        if Instant::now() >= deadline {
            drop(child.kill());
            drop(child.wait());
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// Shared activation/retry helper for foreground transitions: polls `is_ready()` across
/// `max_attempts` slices of `poll_interval`, checking `should_continue()` every iteration so a
/// revoked fence or ended foreground lock always aborts promptly, and escalating via LaunchServices
/// at `launch_services_at` if `pid` is still not frontmost.
#[allow(clippy::too_many_arguments)]
fn retry_foreground_activation(
    pid: u32,
    window_id: Option<u64>,
    max_attempts: usize,
    poll_interval: Duration,
    set_front_at: Option<usize>,
    launch_services_at: usize,
    mut is_ready: impl FnMut() -> bool,
    check_continue: &dyn Fn() -> Result<(), ActionEffect>,
) -> Result<bool, ActionEffect> {
    let still_live = || check_continue().is_ok();
    for attempt in 0..max_attempts {
        check_continue()?;
        if is_ready() {
            return Ok(true);
        }
        let not_front = frontmost_application_pid() != Some(pid);
        if set_front_at == Some(attempt) && not_front {
            activate_via_set_front_process(pid);
            check_continue()?;
            activate_app_and_raise_window_inner(pid, window_id, &still_live);
            check_continue()?;
        } else if attempt == launch_services_at && not_front {
            activate_via_launch_services(pid, &still_live);
            check_continue()?;
            activate_app_and_raise_window_inner(pid, window_id, &still_live);
            check_continue()?;
            if is_ready() {
                return Ok(true);
            }
        }
        thread::sleep(poll_interval);
    }
    check_continue()?;
    Ok(is_ready())
}

/// Activate the leased app/window immediately upon entering foreground mode and wait briefly for
/// WindowServer to report it frontmost so subsequent foreground clicks/keys succeed without stall.
/// Checks `is_live` before activating and before every retry so a concurrent Stop or `end_foreground`
/// can never be overtaken by a late activation or window raise. False unless the app holds the front.
pub(super) fn activate_foreground_app(pid: u32, window_id: Option<u64>, is_live: &dyn Fn() -> bool) -> bool {
    if !is_live() {
        return true;
    }
    if frontmost_application_pid() == Some(pid) {
        if let Some(window) = window_id.and_then(|wid| find_ax_window(pid, wid))
            && is_live()
        {
            let _ = ax_perform(window.as_ptr(), "AXRaise");
        }
        return true;
    }
    activate_app_and_raise_window_inner(pid, window_id, is_live);
    if retry_foreground_activation(
        pid,
        window_id,
        25,
        Duration::from_millis(8),
        Some(3),
        7,
        || frontmost_application_pid() == Some(pid),
        &|| if is_live() { Ok(()) } else { Err(ActionEffect::refused(RefusalCode::LeaseRevoked, "ended")) },
    )
    .is_err()
    {
        return true;
    }
    !is_live()
        || foreground_held(6, Duration::from_millis(3), || match frontmost_application_pid() {
            Some(front) if front == pid && is_live() => ForegroundNow::Target,
            None if is_live() => ForegroundNow::Nobody,
            _ => ForegroundNow::Other,
        }) == Some(true)
}

/// Before EVERY foreground mouse/scroll/drag event: activate target app/window, verify frontmost
/// PID equals leased PID, and verify the topmost window at `(x, y)` in z-order IS the leased
/// window or a verified same-PID overlay/sheet stacked above it (never another app or unrelated
/// sibling window).
fn foreground_mouse_hit(pid: u32, window_id: u64, pt: (f64, f64)) -> (Option<(u32, u64)>, bool) {
    let target_hit = |top: Option<(u32, u64)>| -> bool {
        let Some((top_pid, top_wid)) = top else {
            return false;
        };
        if top_pid != pid {
            return false;
        }
        if top_wid == window_id {
            return true;
        }
        let above = u32::try_from(window_id).ok().map(query_above_window_records).unwrap_or_default();
        if is_same_pid_foreground_target(pid, window_id, top, &above, &[]) {
            return true;
        }
        let sheets = attached_sheet_window_ids(pid, window_id);
        is_same_pid_foreground_target(pid, window_id, top, &above, &sheets)
            || super::popup_host::popup_host_window(pid, top_wid, Instant::now() + super::popup_host::PROBE_BUDGET)
                == Some(window_id)
    };
    let (top, below_backdrop, backdrop_kind) = foreground_window_hits(pt.0, pt.1, pid, window_id);
    if target_hit(top) {
        return (top, true);
    }
    // WindowServer can place display-sized click-through system backdrops (Dock,
    // NotificationCenter, ControlCenter, WindowManager) or click-through floating HUDs
    // (`ignoresMouseEvents`, layer > 0) above uncovered apps. Skip them only when the window
    // immediately underneath is our target and global AX hit-testing confirms no real UI
    // intercepts `pt`.
    if let Some((backdrop_pid, _)) = top
        && let Some(below) = below_backdrop
        && let Some(kind) = backdrop_kind
        && target_hit(Some(below))
        && should_skip_system_backdrop(pid, backdrop_pid, kind, system_ax_hit_pid(pt))
    {
        (Some(below), true)
    } else {
        (top, false)
    }
}

/// Read-only single check (no activation, raising, or retries) used to screen optional points like drag overshoot.
pub(super) fn is_foreground_mouse_target_clear(pid: u32, window_id: u64, pt: (f64, f64)) -> bool {
    frontmost_application_pid() == Some(pid) && foreground_mouse_hit(pid, window_id, pt).1
}

/// Verify that `pid` is frontmost and `(pid, window_id)` owns screen point `pt`, activating and
/// raising the window if needed.
pub(super) fn ensure_foreground_mouse_target(pid: u32, window_id: u64, pt: (f64, f64)) -> Result<(), ActionEffect> {
    let is_clear = || is_foreground_mouse_target_clear(pid, window_id, pt);
    if is_clear() {
        return Ok(());
    }
    activate_app_and_raise_window(pid, window_id)?;
    let max_attempts = if frontmost_application_pid() == Some(pid) { 6 } else { 14 };
    if retry_foreground_activation(
        pid,
        Some(window_id),
        max_attempts,
        Duration::from_millis(6),
        None,
        4,
        is_clear,
        &check_fence,
    )? {
        return Ok(());
    }
    let front_pid = frontmost_application_pid();
    if front_pid != Some(pid) {
        return Err(ActionEffect::refused(
            RefusalCode::CoveredTarget,
            format!("leased app pid {pid} is not frontmost (frontmost={front_pid:?}); refusing foreground mouse input"),
        ));
    }
    let (top, is_target) = foreground_mouse_hit(pid, window_id, pt);
    if !is_target {
        // Scope `covering_window_id` strictly to same-PID windows so foreign or blocked apps are
        // never leaked in refusal metadata or auto-retargeted by callers.
        let same_app_wid = top.filter(|&(top_pid, _)| top_pid == pid).map(|(_, wid)| wid);
        let detail = match same_app_wid {
            Some(wid) => format!(
                "point ({:.1}, {:.1}) is covered by same-app window {wid} instead of leased ({pid}, {window_id})",
                pt.0, pt.1
            ),
            None => format!(
                "point ({:.1}, {:.1}) is covered by another application's window instead of leased ({pid}, {window_id})",
                pt.0, pt.1
            ),
        };
        return Err(ActionEffect::refused_covered(detail, same_app_wid));
    }
    Ok(())
}

fn should_skip_system_backdrop(
    target_pid: u32,
    backdrop_pid: u32,
    kind: SystemBackdropKind,
    ax_hit_pid: Option<u32>,
) -> bool {
    match kind {
        SystemBackdropKind::Dock => {
            !matches!(ax_hit_pid, Some(hit_pid) if hit_pid != target_pid && hit_pid != backdrop_pid)
        }
        SystemBackdropKind::TransparentOverlay => !matches!(ax_hit_pid, Some(hit_pid) if hit_pid != target_pid),
        SystemBackdropKind::ClickThroughFloatingOverlay => ax_hit_pid == Some(target_pid),
    }
}

/// The system-wide accessibility element, answering within the usual timeout.
fn system_wide() -> Option<CfRef> {
    // SAFETY: Returns an owned (+1) system-wide AX element.
    let system = CfRef::from_owned(unsafe { AXUIElementCreateSystemWide() })?;
    set_ax_timeout_secs(system.as_ptr(), APP_MESSAGING_TIMEOUT_SECS);
    Some(system)
}

fn system_ax_hit_pid(pt: (f64, f64)) -> Option<u32> {
    ax_element_pid(ax_hit(&system_wide()?, pt).ok()??.as_ptr())
}

pub(super) struct VerifiedFocus {
    pub(super) element: CfRef,
    pub(super) role: String,
}

/// Before EVERY foreground keyboard event: activate the leased app/window, then verify frontmost
/// PID, and either verify the focused element (and optional `target_el`) or verify that the leased
/// window is the app's focused/main window for untargeted window-level shortcuts when no
/// `AXFocusedUIElement` is exposed (e.g. virtualized grids, canvases).
pub(super) fn ensure_foreground_keyboard_target(
    pid: u32,
    window_id: u64,
    target_el: Option<&CfRef>,
) -> Result<Option<VerifiedFocus>, ActionEffect> {
    if frontmost_application_pid() != Some(pid) {
        activate_app_and_raise_window(pid, window_id)?;
        let _ = retry_foreground_activation(
            pid,
            Some(window_id),
            18,
            Duration::from_millis(15),
            None,
            6,
            || frontmost_application_pid() == Some(pid),
            &check_fence,
        )?;
    }
    let front_pid = frontmost_application_pid();
    if front_pid != Some(pid) {
        return Err(ActionEffect::refused(
            RefusalCode::CoveredTarget,
            format!(
                "leased app pid {pid} is not frontmost (frontmost={front_pid:?}); refusing foreground keyboard input"
            ),
        ));
    }
    verify_focused_or_window_keyboard_target(pid, window_id, target_el, DeliveryMode::Foreground)
}

/// Before background typing/keys (`CGEventPostToPid`), after activation: verify the app's `AXFocusedUIElement` (PID,
/// window, fail-closed secure classification), or window-level focus when it exposes none. A `target_el`, only ever in a
/// window on another desktop, is given the focus first and has to hold it; no click can help there.
pub(super) fn ensure_background_keyboard_target(
    pid: u32,
    window_id: u64,
    target_el: Option<&CfRef>,
) -> Result<Option<VerifiedFocus>, ActionEffect> {
    let Some(expected) = target_el else {
        return verify_focused_or_window_keyboard_target(pid, window_id, None, DeliveryMode::Background);
    };
    let holds_focus = || {
        app_focused_element_checked(pid).ok().flatten().is_some_and(|f| element_matches_or_descends_from(&f, expected))
    };
    if !holds_focus() {
        focus_element(expected)?;
        thread::sleep(Duration::from_millis(15));
        if !holds_focus() {
            check_live_element(expected.as_ptr(), DeliveryMode::Background)?;
            if !try_select_via_parent_selected_children(expected.as_ptr(), &["AXTable", "AXOutline", "AXList"])? {
                return Err(ActionEffect::refused(
                    RefusalCode::OffSpace,
                    "that field does not take the keyboard while its window is on another desktop; open the app first",
                ));
            }
            thread::sleep(Duration::from_millis(15));
        }
    }
    let focused = match app_focused_element_checked(pid) {
        Ok(Some(el)) => el,
        Ok(None) => {
            return Err(ActionEffect::refused(
                RefusalCode::BackgroundUnavailable,
                "no AXFocusedUIElement exists in target app for targeted background keyboard delivery",
            ));
        }
        Err(rc) => {
            return Err(ActionEffect::refused(
                RefusalCode::CoveredTarget,
                format!(
                    "AXFocusedUIElement query failed (AXError {rc}); refusing targeted background keyboard delivery"
                ),
            ));
        }
    };
    let role = verify_focused_element(pid, window_id, &focused, Some(expected), DeliveryMode::Background)?;
    Ok(Some(VerifiedFocus { element: focused, role }))
}

/// Verify keyboard focus (with optional `target_el`), retrying up to 2 times after a 25 ms settle
/// when `keyboard_focus_checked` returns a transient inline editor destroyed mid-transition
/// (`kAXErrorInvalidUIElement / -25202`) or transient AX timeout (`kAXErrorCannotComplete / -25204`).
/// AX errors and targeted (`target_el.is_some()`) calls NEVER fall through to window-level approval.
fn verify_focused_or_window_keyboard_target(
    pid: u32,
    window_id: u64,
    target_el: Option<&CfRef>,
    mode: DeliveryMode,
) -> Result<Option<VerifiedFocus>, ActionEffect> {
    for attempt in 0..3 {
        if attempt > 0 {
            thread::sleep(Duration::from_millis(25));
            check_fence()?;
        }
        let (res, transient_ax_err) = match keyboard_focus_checked(pid, mode) {
            Ok(Some(focused_el)) => {
                let verified = verify_focused_element(pid, window_id, &focused_el, target_el, mode)
                    .map(|role| Some(VerifiedFocus { element: focused_el, role }));
                (verified, false)
            }
            Ok(None) => {
                if target_el.is_none() {
                    (verify_window_level_keyboard_focus(pid, window_id, None).map(|()| None), false)
                } else {
                    (
                        Err(ActionEffect::refused(
                            RefusalCode::CoveredTarget,
                            "no AXFocusedUIElement exists for targeted keyboard delivery",
                        )),
                        true,
                    )
                }
            }
            Err(rc) => (
                Err(ActionEffect::refused(
                    RefusalCode::CoveredTarget,
                    format!("AXFocusedUIElement query failed (AXError {rc}); refusing keyboard input fail-closed"),
                )),
                matches!(rc, K_AX_ERROR_CANNOT_COMPLETE | K_AX_ERROR_INVALID_UI_ELEMENT),
            ),
        };
        match res {
            Ok(verified) => return Ok(verified),
            Err(eff)
                if attempt < 2
                    && (transient_ax_err
                        || eff.refusal_code() == Some(RefusalCode::StaleElement)
                        || (mode == DeliveryMode::Foreground
                            && eff.refusal_code() == Some(RefusalCode::CoveredTarget)
                            && super::ax::ax_focused_window_id(pid) == Some(window_id))) => {}
            Err(eff) => return Err(eff),
        }
    }
    Err(ActionEffect::refused(RefusalCode::CoveredTarget, "keyboard focus could not be verified"))
}

/// Read-only recheck between keyboard chunks: never activates or focuses anything, only proves
/// the keyboard recipient is still the leased PID/window/(optional element) and still non-secure.
/// Retries after a brief settle when an app transiently replaces its inline editor AX object
/// (`StaleElement` or transient AX timeout) mid-typing. AX errors never fall back to window-level approval.
pub(super) fn recheck_keyboard_recipient(
    pid: u32,
    window_id: u64,
    background: bool,
    target_el: Option<&CfRef>,
) -> Result<Option<CfRef>, ActionEffect> {
    let mode = if background { DeliveryMode::Background } else { DeliveryMode::Foreground };
    for attempt in 0..3 {
        if attempt > 0 {
            thread::sleep(Duration::from_millis(25));
        }
        check_fence()?;
        if !background && frontmost_application_pid() != Some(pid) {
            return Err(ActionEffect::refused(
                RefusalCode::CoveredTarget,
                format!("leased app pid {pid} lost frontmost status mid-typing"),
            ));
        }
        match keyboard_focus_checked(pid, mode) {
            Ok(Some(focused)) => match verify_focused_element(pid, window_id, &focused, target_el, mode) {
                Ok(_) => return Ok(Some(focused)),
                Err(eff) if attempt == 0 && eff.refusal_code() == Some(RefusalCode::StaleElement) => {
                    continue;
                }
                Err(eff) => return Err(eff),
            },
            Ok(None) => {
                if target_el.is_none() {
                    verify_window_level_keyboard_focus(pid, window_id, None)?;
                    return Ok(None);
                }
            }
            Err(rc) => {
                if attempt < 2 && matches!(rc, K_AX_ERROR_CANNOT_COMPLETE | K_AX_ERROR_INVALID_UI_ELEMENT) {
                    continue;
                }
                return Err(ActionEffect::refused(
                    RefusalCode::CoveredTarget,
                    format!("AXFocusedUIElement query failed mid-typing (AXError {rc}); refusing keyboard input"),
                ));
            }
        }
    }
    Err(ActionEffect::refused(RefusalCode::CoveredTarget, "keyboard recipient could not be re-verified mid-typing"))
}

fn keyboard_focus_checked(pid: u32, mode: DeliveryMode) -> Result<Option<CfRef>, i32> {
    if mode == DeliveryMode::Background {
        app_focused_element_checked(pid)
    } else {
        match system_focused_element_checked()? {
            Some(el) => Ok(Some(el)),
            None => app_focused_element_checked(pid),
        }
    }
}

fn app_focused_element_checked(pid: u32) -> Result<Option<CfRef>, i32> {
    let app = ax_app(pid, APP_MESSAGING_TIMEOUT_SECS).ok_or(K_AX_ERROR_CANNOT_COMPLETE)?;
    copy_ax_ui_element_checked(app.as_ptr(), "AXFocusedUIElement")
}

/// A sheet can have a distinct CG window while AX focus stays on its document.
/// Never infer that relationship from overlap or a shared PID alone.
pub(super) fn focused_parent_owns_sheet(pid: u32, leased: u64) -> bool {
    focused_sheet_needs_foreground(pid, leased, false)
}

/// Check in one `AXFocusedUIElement` query whether focus sits on a parent owning sheet `leased`,
/// or (when `check_remote_sheet` is true) on an out-of-process Open/Save sheet attached to `leased`.
pub(super) fn focused_sheet_needs_foreground(pid: u32, leased: u64, check_remote_sheet: bool) -> bool {
    let Ok(Some(focused)) = app_focused_element_checked(pid) else {
        return false;
    };
    if let Some(parent) = element_window_id(focused.as_ptr())
        && owns_sheet(parent, leased, || attached_sheet_window_ids(pid, parent))
    {
        return true;
    }
    check_remote_sheet
        && super::ax_security::on_remote_sheet(&focused, pid, leased, Instant::now() + Duration::from_millis(250))
}

fn owns_sheet(parent: u64, leased: u64, sheets: impl FnOnce() -> Vec<u64>) -> bool {
    parent != 0 && leased != 0 && parent != leased && sheets().contains(&leased)
}

fn window_matches_or_overlays(pid: u32, leased_window_id: u64, candidate_wid: u64) -> bool {
    if candidate_wid == leased_window_id {
        return true;
    }
    let above = u32::try_from(leased_window_id).ok().map(query_above_window_records).unwrap_or_default();
    let sheets = attached_sheet_window_ids(pid, leased_window_id);
    if is_same_pid_foreground_target(pid, leased_window_id, Some((pid, candidate_wid)), &above, &sheets) {
        return true;
    }
    // Also allow same-PID auxiliary/popup/dialog windows stacked directly above and overlapping
    // the leased window (e.g., LibreOffice Name Box/Find dialogs or GTK3 popups at layer 0),
    // while keeping non-overlapping sibling document windows strictly isolated.
    if let Ok(Some(leased_win)) = find_nonnegative_layer_window_by_id(pid, leased_window_id)
        && above.iter().any(|w| {
            u64::from(w.window_id) == candidate_wid
                && w.owner_pid == pid
                && w.layer >= 0
                && w.bounds.intersects(&leased_win.bounds)
        })
    {
        return true;
    }
    false
}

/// Verify window-level keyboard ownership when an app exposes no `AXFocusedUIElement` (or an
/// element omits `AXWindow`): secure input must be off and `AXFocusedWindow`/`AXMainWindow` (when
/// exposed) must match the leased window or an attached sheet/overlay.
fn verify_window_level_keyboard_focus(pid: u32, window_id: u64, target: Option<&CfRef>) -> Result<(), ActionEffect> {
    if query_session_security().1 {
        return Err(ActionEffect::refused(
            RefusalCode::SecureInput,
            "OS Secure Event Input is active; keyboard input refused",
        ));
    }
    let Some(app_el) = ax_app(pid, APP_MESSAGING_TIMEOUT_SECS) else {
        return Err(ActionEffect::refused(RefusalCode::CoveredTarget, "failed to open AX app handle"));
    };
    for attr in ["AXFocusedWindow", "AXMainWindow"] {
        match copy_ax_ui_element_checked(app_el.as_ptr(), attr) {
            Err(rc) => {
                return Err(ActionEffect::refused(
                    RefusalCode::CoveredTarget,
                    format!("{attr} query failed (AXError {rc}); refusing window-level keyboard delivery"),
                ));
            }
            Ok(Some(win)) => {
                let Some(id) = ax_window_id(win.as_ptr()) else {
                    return Err(ActionEffect::refused(
                        RefusalCode::CoveredTarget,
                        format!("{attr} has no verifiable CGWindowID; refusing window-level keyboard delivery"),
                    ));
                };
                if let Some(expected) = target {
                    return verify_target_window(pid, window_id, id, expected);
                }
                if window_matches_or_overlays(pid, window_id, id) {
                    return Ok(());
                }
                return Err(ActionEffect::refused(
                    RefusalCode::CoveredTarget,
                    format!("{attr} is {id}, not leased window {window_id}"),
                ));
            }
            Ok(None) => {}
        }
    }
    if matches!(find_nonnegative_layer_window_by_id(pid, window_id), Ok(Some(_))) {
        return Ok(());
    }
    Err(ActionEffect::refused(
        RefusalCode::CoveredTarget,
        format!("could not verify leased window {window_id} for window-level keyboard delivery"),
    ))
}

pub(super) fn is_panel_child(element: &CfRef, pid: u32, host_id: u64, proxy: u64, owner: Option<u32>) -> bool {
    proxy != host_id
        && super::capture::panel_service_pid(pid, host_id, proxy)
            .is_some_and(|service| owner == Some(pid) || owner == Some(service))
        && find_ax_window(pid, host_id).is_some_and(|host| element_matches_or_descends_from(element, &host))
}

fn verify_target_window(pid: u32, leased: u64, focused: u64, expected: &CfRef) -> Result<(), ActionEffect> {
    let target = element_window_id(expected.as_ptr()).unwrap_or(leased);
    if focused == target && window_matches_or_overlays(pid, leased, target) {
        return Ok(());
    }
    Err(ActionEffect::refused(
        RefusalCode::CoveredTarget,
        format!("Window {focused} has keyboard focus. Target window {target}, leased window {leased}."),
    ))
}

/// True when `pid` resolves to a blocked app, password manager, or auth/TCC prompt (or when its
/// executable path cannot be resolved — fails closed). Shared across app inventory, attended
/// keystrokes, and floating-overlay hit-testing.
pub(super) fn is_pid_blocked(pid: u32) -> bool {
    let Some(exec_path) = process_path(pid) else {
        return true;
    };
    resolve_process_identity_from_exec(pid, Some(&exec_path)).is_blocked(pid)
}

/// Attended cross-app keystrokes: the focused app must not be blocked and the focused element must
/// pass the same live security check as any target (no secure/password or sensitive fields).
fn attended_keystroke_target_role(focused_pid: u32, focused: &CfRef) -> Option<String> {
    if is_pid_blocked(focused_pid) {
        return None;
    }
    check_live_element(focused.as_ptr(), DeliveryMode::Foreground).ok()
}

fn verify_focused_element(
    pid: u32,
    window_id: u64,
    focused: &CfRef,
    target_el: Option<&CfRef>,
    mode: DeliveryMode,
) -> Result<String, ActionEffect> {
    if super::cf_helpers::query_session_security().1 {
        return Err(ActionEffect::refused(
            RefusalCode::SecureInput,
            "OS Secure Event Input is active; finish the password prompt before keyboard input",
        ));
    }
    let focused_pid = ax_element_pid(focused.as_ptr());
    let focused_window = element_window_id(focused.as_ptr());
    let is_remote_panel = mode == DeliveryMode::Foreground
        && focused_window.is_some_and(|proxy| is_panel_child(focused, pid, window_id, proxy, focused_pid));

    if focused_pid != Some(pid)
        && !is_remote_panel
        && target_el.is_none()
        && mode == DeliveryMode::Foreground
        && crate::policy::attended()
        && let Some(role) = focused_pid.and_then(|fp| attended_keystroke_target_role(fp, focused))
    {
        // Attended: keystrokes go where the user's focus is (e.g. a system search panel owned by
        // another process), still never into secure fields or blocked apps.
        return Ok(role);
    }
    if focused_pid != Some(pid) && !is_remote_panel {
        return Err(ActionEffect::refused(
            RefusalCode::CoveredTarget,
            format!("AXFocusedUIElement belongs to pid {focused_pid:?}, not leased pid {pid}"),
        ));
    }
    if !is_remote_panel {
        match (focused_window, target_el) {
            (Some(fwid), Some(expected)) => verify_target_window(pid, window_id, fwid, expected)?,
            (Some(fwid), None)
                if window_matches_or_overlays(pid, window_id, fwid)
                    || super::ax_security::on_remote_sheet(
                        focused,
                        pid,
                        window_id,
                        Instant::now() + Duration::from_millis(250),
                    ) => {}
            // Attended foreground keystrokes go wherever this app's focus is; the app (pid) already matched.
            (Some(_), None) if mode == DeliveryMode::Foreground && crate::policy::attended() => {}
            (Some(fwid), None) => {
                // Non-Cocoa toolkits (e.g. GTK3/Quartz) often leave `AXFocusedUIElement` pointing
                // at the bare parent `AXWindow` even after opening and focusing a child dialog whose
                // `AXFocusedWindow` already equals `window_id`. Allow window-level keystrokes ONLY
                // when `AXFocusedWindow == window_id` and the lagging `AXFocusedUIElement` is a
                // bare `AXWindow` (never a real input control or password field in another window).
                let bare_parent_lag = copy_ax_string(focused.as_ptr(), "AXRole").as_deref() == Some("AXWindow")
                    && verify_window_level_keyboard_focus(pid, window_id, None).is_ok();
                if !bare_parent_lag {
                    return Err(ActionEffect::refused_covered(
                        format!("AXFocusedUIElement belongs to window {fwid}, not leased window {window_id}"),
                        Some(fwid),
                    ));
                }
            }
            (None, _) => verify_window_level_keyboard_focus(pid, window_id, target_el)?,
        }
    }
    let target_role = if let Some(expected) = target_el {
        if !focused_matches_target(focused, expected) {
            return Err(ActionEffect::refused(
                RefusalCode::CoveredTarget,
                "AXFocusedUIElement does not match the requested target element or its descendants",
            ));
        }
        Some(check_live_element(expected.as_ptr(), mode)?)
    } else {
        None
    };
    let focused_role = check_live_element(focused.as_ptr(), mode)?;
    Ok(target_role.unwrap_or(focused_role))
}

/// Container roles that retain `AXFocusedUIElement` on macOS while managing virtual child selection
/// internally (e.g. spreadsheet `AXTable` -> child `AXTextField`, AppKit `AXOutline` / `AXList`,
/// ARIA `AXGrid`). Deliberately excludes `AXWebArea`, `AXWindow`, and `AXApplication` so
/// an unfocused web document (`document.body` -> `AXWebArea`) or window never satisfies
/// `focused_matches_target` for descendants (targeting the `AXWebArea` itself still matches via
/// direct `CFEqual`).
#[must_use]
pub(crate) fn is_virtual_focus_container_role(role: &str) -> bool {
    matches!(role, "AXTable" | "AXOutline" | "AXGrid" | "AXList" | "AXCell" | "AXRow")
}

/// True when `focused` matches `expected`, descends from `expected` (e.g. `AXComboBox` -> inner
/// `AXTextField`), OR is a virtualized focus container (`AXTable`, `AXOutline`, `AXGrid`, etc.)
/// that contains `expected`.
fn focused_matches_target(focused: &CfRef, expected: &CfRef) -> bool {
    if element_matches_or_descends_from(focused, expected) {
        return true;
    }
    let Some(role) = copy_ax_string(focused.as_ptr(), "AXRole") else {
        return false;
    };
    is_virtual_focus_container_role(&role) && element_matches_or_descends_from(expected, focused)
}

pub(super) fn element_inside_virtual_table(expected: &CfRef) -> bool {
    if copy_ax_string(expected.as_ptr(), "AXRole").as_deref() == Some("AXTextArea") {
        return false;
    }
    let deadline = Instant::now() + Duration::from_millis(50);
    ancestors(expected.as_ptr(), deadline)
        .take(2)
        .any(|up| matches!(copy_ax_string(up.as_ptr(), "AXRole").as_deref(), Some("AXTable" | "AXOutline" | "AXGrid")))
}

/// Returns true when `focused` equals `expected` OR is a descendant of `expected` within
/// `MAX_FOCUS_DESCENDANT_HOPS` `AXParent` steps (handles `AXComboBox` -> inner `AXTextField`,
/// `AXSearchField`, `AXWebArea` child focus, etc.).
pub(super) fn element_matches_or_descends_from(focused: &CfRef, expected: &CfRef) -> bool {
    let is_it = |el: &CfRef| is_same(el.as_ptr(), expected.as_ptr());
    if is_it(focused) {
        return true;
    }
    set_ax_timeout_secs(focused.as_ptr(), 0.35);
    copy_ax_ui_element(focused.as_ptr(), "AXWindow").is_some_and(|window| is_it(&window))
        || ancestors(focused.as_ptr(), Instant::now() + Duration::from_millis(500))
            .take(MAX_FOCUS_DESCENDANT_HOPS)
            .any(|up| is_it(&up))
}

fn focus_element(el: &CfRef) -> Result<(), ActionEffect> {
    check_fence()?;
    if set_ax_true(el.as_ptr(), "AXFocused") == K_AX_ERROR_INVALID_UI_ELEMENT {
        return Err(ActionEffect::refused(RefusalCode::StaleElement, "the field was replaced before it got the focus"));
    }
    Ok(())
}

fn system_focused_element_checked() -> Result<Option<CfRef>, i32> {
    let sys = system_wide().ok_or(K_AX_ERROR_CANNOT_COMPLETE)?;
    copy_ax_ui_element_checked(sys.as_ptr(), "AXFocusedUIElement")
}

/// True when `observed` is a standard app-reformatted form of `expected` (whitespace, leading
/// spreadsheet text-prefix apostrophe `'11:00` → `11:00`, numeric/currency, or clock time).
#[must_use]
pub(super) fn values_format_equivalent(expected: &str, observed: &str) -> bool {
    let (raw_exp, obs) = (expected.trim(), observed.trim());
    if raw_exp.is_empty() || obs.is_empty() {
        return raw_exp == obs;
    }
    let exp = if !obs.starts_with('\'')
        && let Some(stripped) = raw_exp.strip_prefix('\'')
        && !stripped.is_empty()
    {
        stripped
    } else {
        raw_exp
    };
    if exp == obs || exp.split_whitespace().eq(obs.split_whitespace()) {
        return true;
    }
    if let (Some(a), Some(b)) = (parse_formatted_number(exp), parse_formatted_number(obs)) {
        return (a - b).abs() <= 1e-6 * a.abs().max(b.abs()).max(1.0);
    }
    parse_time_seconds(exp).zip(parse_time_seconds(obs)).is_some_and(|(a, b)| a == b)
}

fn parse_formatted_number(raw: &str) -> Option<f64> {
    let is_cur = |c: char| matches!(c, '$' | '€' | '£' | '¥' | '₹' | '₩');
    let (mut s, mut neg) = raw
        .trim()
        .strip_prefix('(')
        .and_then(|v| v.strip_suffix(')'))
        .map_or((raw.trim(), false), |v| (v.trim(), true));
    s = s.trim_end_matches(|c: char| c == '%' || is_cur(c) || c.is_whitespace());
    let mut seen_sign = false;
    loop {
        s = s.trim_start();
        if let Some(r) = s.strip_prefix(['-', '−']) {
            if seen_sign {
                return None;
            }
            seen_sign = true;
            neg = !neg;
            s = r;
        } else if let Some(r) = s.strip_prefix('+') {
            if seen_sign {
                return None;
            }
            seen_sign = true;
            s = r;
        } else if let Some(r) = s.strip_prefix(is_cur) {
            s = r;
        } else {
            break;
        }
    }
    let mut cleaned = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '0'..='9' | '.' => cleaned.push(ch),
            ',' | ' ' | '\u{00A0}' | '\u{202F}' => {}
            _ => return None,
        }
    }
    let val: f64 = cleaned.parse().ok()?;
    val.is_finite().then_some(if neg { -val } else { val })
}

fn parse_time_seconds(raw: &str) -> Option<u32> {
    let lower = raw.trim().to_ascii_lowercase();
    let (body, pm) = lower
        .strip_suffix("am")
        .or_else(|| lower.strip_suffix("a.m."))
        .map(|r| (r.trim_end(), Some(false)))
        .or_else(|| lower.strip_suffix("pm").or_else(|| lower.strip_suffix("p.m.")).map(|r| (r.trim_end(), Some(true))))
        .unwrap_or((lower.as_str(), None));
    let parts: Vec<&str> = body.split(':').collect();
    if !(2..=3).contains(&parts.len())
        || !parts.iter().all(|p| !p.is_empty() && p.len() <= 2 && p.bytes().all(|b| b.is_ascii_digit()))
    {
        return None;
    }
    let (mut h, m, sec): (u32, u32, u32) =
        (parts[0].parse().ok()?, parts[1].parse().ok()?, parts.get(2).map_or(Ok(0), |s| s.parse()).ok()?);
    if m >= 60 || sec >= 60 {
        return None;
    }
    match pm {
        Some(is_pm) if (1..=12).contains(&h) => h = (h % 12) + if is_pm { 12 } else { 0 },
        None if h < 24 => {}
        _ => return None,
    }
    Some(h * 3600 + m * 60 + sec)
}

#[cfg(test)]
mod tests {
    #[test]
    fn sheet_requires_a_distinct_child_of_the_focused_parent() {
        assert!(super::owns_sheet(10, 20, || vec![20]));
        assert!(!super::owns_sheet(10, 20, || vec![21]));
        assert!(!super::owns_sheet(10, 20, Vec::new));
        assert!(!super::owns_sheet(10, 10, || panic!("ordinary focus needs no sheet lookup")));
        assert!(!super::owns_sheet(0, 20, || vec![20]));
    }

    use super::super::capture::SystemBackdropKind;
    use super::{is_virtual_focus_container_role, should_skip_system_backdrop, values_format_equivalent};

    #[test]
    fn format_equivalence_matches_reformatted_numbers_times_and_rejects_mismatches() {
        assert!(values_format_equivalent("1248.6", "1,248.60"));
        assert!(values_format_equivalent("1248.6", "$1,248.60"));
        assert!(values_format_equivalent("-42.5", "($42.50)"));
        assert!(values_format_equivalent("50%", "50.00%"));
        assert!(values_format_equivalent("11:00", "11:00:00 AM"));
        assert!(values_format_equivalent("14:30", "2:30:00 PM"));
        assert!(values_format_equivalent("00:15", "12:15 AM"));
        assert!(values_format_equivalent("12:00", "12:00:00 PM"));
        assert!(values_format_equivalent("'11:00", "11:00"));
        assert!(values_format_equivalent("'11:00", "11:00:00 AM"));
        assert!(values_format_equivalent("'00123", "00123"));
        assert!(!values_format_equivalent("11:00", "'11:00"));
        assert!(!values_format_equivalent("'11:00", "12:00"));
        assert!(values_format_equivalent("  foo   bar ", "foo bar"));
        assert!(!values_format_equivalent("1248.6", "1,248.70"));
        assert!(!values_format_equivalent("11:00", "11:00:00 PM"));
        assert!(!values_format_equivalent("11:00", "11:05:00 AM"));
        assert!(!values_format_equivalent("hello", "hel"));
    }

    #[test]
    fn system_backdrop_skip_allows_click_through_but_blocks_visible_notification_banners() {
        let app_pid = 1000;
        let dock_pid = 200;
        let nc_pid = 435;
        let other_pid = 999;

        // Full-display NotificationCenter backdrop over Chrome: global AX hits Chrome -> skip.
        assert!(should_skip_system_backdrop(app_pid, nc_pid, SystemBackdropKind::TransparentOverlay, Some(app_pid)));
        assert!(should_skip_system_backdrop(app_pid, nc_pid, SystemBackdropKind::TransparentOverlay, None));
        // Point lands on an actual NotificationCenter toast banner: global AX hits NotificationCenter -> refuse!
        assert!(!should_skip_system_backdrop(app_pid, nc_pid, SystemBackdropKind::TransparentOverlay, Some(nc_pid)));
        // Point covered by another app -> refuse!
        assert!(!should_skip_system_backdrop(app_pid, nc_pid, SystemBackdropKind::TransparentOverlay, Some(other_pid)));

        // Full-display Dock backdrop behaves identically to before.
        assert!(should_skip_system_backdrop(app_pid, dock_pid, SystemBackdropKind::Dock, Some(app_pid)));
        assert!(should_skip_system_backdrop(app_pid, dock_pid, SystemBackdropKind::Dock, Some(dock_pid)));
        assert!(!should_skip_system_backdrop(app_pid, dock_pid, SystemBackdropKind::Dock, Some(other_pid)));

        // Non-Apple floating overlay (layer > 0): click-through ONLY when global AX affirmatively hits target.
        let hud_pid = 32172;
        assert!(should_skip_system_backdrop(
            app_pid,
            hud_pid,
            SystemBackdropKind::ClickThroughFloatingOverlay,
            Some(app_pid)
        ));
        assert!(!should_skip_system_backdrop(app_pid, hud_pid, SystemBackdropKind::ClickThroughFloatingOverlay, None));
        assert!(!should_skip_system_backdrop(
            app_pid,
            hud_pid,
            SystemBackdropKind::ClickThroughFloatingOverlay,
            Some(hud_pid)
        ));
        assert!(!should_skip_system_backdrop(
            app_pid,
            hud_pid,
            SystemBackdropKind::ClickThroughFloatingOverlay,
            Some(other_pid)
        ));
    }

    #[test]
    fn virtual_focus_container_roles_allow_grids_and_exclude_web_areas_and_windows() {
        for role in ["AXTable", "AXOutline", "AXGrid", "AXList", "AXCell", "AXRow"] {
            assert!(is_virtual_focus_container_role(role), "{role} should be accepted as a virtual focus container");
        }
        for role in ["AXWebArea", "AXWindow", "AXApplication", "AXTextField", "AXTextArea", "AXGroup", "AXButton", ""] {
            assert!(
                !is_virtual_focus_container_role(role),
                "{role} must not match unrelated descendants as a virtual focus container"
            );
        }
    }

    #[test]
    fn attended_keystroke_blocks_password_managers_and_auth_extensions_by_bundle_and_signing_id() {
        use super::super::cf_helpers::ProcessIdentity;

        let make = |exe: &str,
                    bundle_name: &str,
                    bundle_path: Option<&str>,
                    bundle_id: Option<&str>,
                    enclosing: Vec<(&str, Option<&str>)>,
                    signing_id: Option<&str>,
                    code_identity: Option<&str>| {
            ProcessIdentity {
                exec_path_present: true,
                exe_name: exe.into(),
                bundle_path: bundle_path.map(str::to_string),
                bundle_name: bundle_name.into(),
                bundle_id: bundle_id.map(str::to_string),
                enclosing_bundles: enclosing.into_iter().map(|(s, b)| (s.into(), b.map(str::to_string))).collect(),
                signing_id: signing_id.map(str::to_string),
                code_identity: code_identity.map(str::to_string),
            }
        };

        // Blocked via bundle ID even with a generic executable/app stem.
        for (pid, exe, bid) in [
            (100, "App", "com.apple.keychainaccess"),
            (101, "ProtonPass", "me.proton.pass.electron"),
            (102, "App", "com.nordpass.macos"),
            (103, "App", "com.mcguill.strongbox.mac"),
            (104, "App", "com.agilebits.onepassword7"),
        ] {
            assert!(make(exe, "App", Some("/Applications/App.app"), Some(bid), vec![], None, None).is_blocked(pid));
        }
        // Blocked via code-signing identity (`team:signing_id:cdhash`) even without a `.app` bundle or matching exe name.
        assert!(
            make("HelperXPC", "", None, None, vec![], None, Some("APPLE:com.apple.SecurityAgent:deadbeef"))
                .is_blocked(105)
        );
        // Blocked when nested inside a blocked outer `.app` OR when a benign outer `.app` wraps a blocked `.appex`.
        assert!(
            make(
                "Helper",
                "Helper",
                None,
                Some("com.example.helper"),
                vec![("Helper", Some("com.example.helper")), ("1Password", Some("com.1password.1password"))],
                None,
                None
            )
            .is_blocked(107)
        );
        // Missing exec path fails closed.
        let missing = ProcessIdentity {
            exec_path_present: false,
            exe_name: String::new(),
            bundle_path: None,
            bundle_name: String::new(),
            bundle_id: None,
            enclosing_bundles: vec![],
            signing_id: None,
            code_identity: None,
        };
        assert!(missing.is_blocked(108));
        // Ordinary non-sensitive apps (e.g. Notes, Spotlight) stay allowed in attended mode.
        assert!(
            !make(
                "Notes",
                "Notes",
                Some("/System/Applications/Notes.app"),
                Some("com.apple.Notes"),
                vec![("Notes", Some("com.apple.Notes"))],
                Some("com.apple.Notes"),
                Some("APPLE:com.apple.Notes:0123456789abcdef")
            )
            .is_blocked(106)
        );
    }
}
