//! Reading and writing accessibility attributes, one at a time or in batches, each call bounded by a timeout.

#![allow(unsafe_code, reason = "isolated macOS Accessibility attribute/hit-test FFI")]

use std::collections::HashMap;
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

use crate::platform::planner::is_sharing_indicator_children;
use crate::policy::plain_label;
use crate::protocol::Rect;
use crate::tree::MAX_LABEL_CHARS;

use super::cf_helpers::{
    ax_error_code, ax_value_point, ax_value_size, cf_array_from_refs, cf_bool, cf_is_null, cf_number_f64,
    cf_number_i64, cf_string, cf_string_to_rust,
};
use super::ffi::{
    AXUIElementCopyAttributeValue, AXUIElementCopyAttributeValues, AXUIElementCopyElementAtPosition,
    AXUIElementCopyMultipleAttributeValues, AXUIElementCreateApplication, AXUIElementGetAttributeValueCount,
    AXUIElementGetPid, AXUIElementGetTypeID, AXUIElementIsAttributeSettable, AXUIElementPerformAction, AXUIElementRef,
    AXUIElementSetAttributeValue, AXUIElementSetMessagingTimeout, CFArrayGetCount, CFArrayGetTypeID,
    CFArrayGetValueAtIndex, CFEqual, CFGetTypeID, CFHash, CFTypeRef, CfRef, K_AX_ERROR_ACTION_UNSUPPORTED,
    K_AX_ERROR_ATTRIBUTE_UNSUPPORTED, K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_FAILURE, K_AX_ERROR_ILLEGAL_ARGUMENT,
    K_AX_ERROR_NO_VALUE, K_AX_ERROR_NOT_IMPLEMENTED, K_AX_ERROR_SUCCESS, kCFBooleanTrue,
};

const PARENT_TIMEOUT_SECS: f32 = 0.1;

/// The accessibility element of the app `pid`, whose calls give up after `timeout_secs`.
pub(super) fn ax_app(pid: u32, timeout_secs: f32) -> Option<CfRef> {
    let pid = i32::try_from(pid).ok()?;
    // SAFETY: Returns an owned (+1) application element; nothing is asked of the app yet.
    let app = CfRef::from_owned(unsafe { AXUIElementCreateApplication(pid) })?;
    set_ax_timeout_secs(app.as_ptr(), timeout_secs);
    Some(app)
}

/// What the app says is at `pt`. `Ok(None)` when it says nothing is.
pub(super) fn ax_hit(scope: &CfRef, pt: (f64, f64)) -> Result<Option<CfRef>, i32> {
    let mut raw = ptr::null();
    // SAFETY: `scope` is a live AX element; `raw` receives one owned reference on success.
    match unsafe { AXUIElementCopyElementAtPosition(scope.as_ptr(), pt.0 as f32, pt.1 as f32, &mut raw) } {
        K_AX_ERROR_SUCCESS => CfRef::from_owned(raw).map(Some).ok_or(K_AX_ERROR_CANNOT_COMPLETE),
        K_AX_ERROR_NO_VALUE => Ok(None),
        err => Err(err),
    }
}

/// Writes an attribute and returns the `AXError`. Callers check the fence first.
pub(super) fn set_ax_attr(el: AXUIElementRef, attr: &str, value: CFTypeRef) -> i32 {
    let Some(attr) = cf_string(attr) else { return K_AX_ERROR_ATTRIBUTE_UNSUPPORTED };
    // SAFETY: `el`, `attr` and `value` are live CF objects.
    unsafe { AXUIElementSetAttributeValue(el, attr.as_ptr(), value) }
}

pub(super) fn set_ax_true(el: AXUIElementRef, attr: &str) -> i32 {
    // SAFETY: `kCFBooleanTrue` is a process-lifetime constant.
    set_ax_attr(el, attr, unsafe { kCFBooleanTrue })
}

/// Performs an accessibility action and returns the `AXError`. Callers check the fence first.
pub(super) fn ax_perform(el: AXUIElementRef, action: &str) -> i32 {
    let Some(action) = cf_string(action) else { return K_AX_ERROR_ACTION_UNSUPPORTED };
    // SAFETY: `el` and `action` are live CF objects.
    unsafe { AXUIElementPerformAction(el, action.as_ptr()) }
}

pub(super) fn is_same(a: AXUIElementRef, b: AXUIElementRef) -> bool {
    // SAFETY: Both are live AX elements.
    unsafe { CFEqual(a, b) != 0 }
}

/// The elements a walk has been to.
#[derive(Default)]
pub(super) struct Visited(HashMap<usize, Vec<CfRef>>);

impl Visited {
    /// True the first time.
    pub(super) fn insert(&mut self, el: &CfRef) -> bool {
        // SAFETY: `el` is a live AX element.
        let bucket = self.0.entry(unsafe { CFHash(el.as_ptr()) }).or_default();
        let new = !bucket.iter().any(|seen| is_same(seen.as_ptr(), el.as_ptr()));
        if new {
            bucket.push(el.clone());
        }
        new
    }
}

/// `min(max_secs, time left)`, or `None` once out of time.
#[must_use]
pub(super) fn deadline_timeout(deadline: Instant, max_secs: f32) -> Option<f32> {
    let left = deadline.saturating_duration_since(Instant::now()).as_secs_f32();
    (left > 0.001).then(|| left.min(max_secs))
}

/// Read an AX attribute expected to hold an `AXUIElementRef`, returning `Ok(None)` when absent
/// and failing closed (`Err`) on any AX IPC error or non-`AXUIElement` type.
pub(super) fn copy_ax_ui_element_checked(el: AXUIElementRef, attr: &str) -> Result<Option<CfRef>, i32> {
    match copy_ax_raw(el, attr)? {
        None => Ok(None),
        Some(val) => {
            // SAFETY: `val` is a valid live CF object.
            if unsafe { CFGetTypeID(val.as_ptr()) == AXUIElementGetTypeID() } {
                Ok(Some(val))
            } else {
                Err(K_AX_ERROR_CANNOT_COMPLETE)
            }
        }
    }
}

/// Reads `AXParent` before `deadline`. `Ok(None)` is a real root.
pub(super) fn copy_ax_parent(el: AXUIElementRef, deadline: Instant) -> Result<Option<CfRef>, i32> {
    set_ax_timeout_secs(el, deadline_timeout(deadline, PARENT_TIMEOUT_SECS).ok_or(K_AX_ERROR_CANNOT_COMPLETE)?);
    let parent = copy_ax_raw(el, "AXParent")?;
    if let Some(p) = &parent {
        // SAFETY: `p` is an owned non-null CFTypeRef; verify it is an AXUIElement before calling AX FFI.
        if unsafe { CFGetTypeID(p.as_ptr()) != AXUIElementGetTypeID() } {
            return Ok(None);
        }
        set_ax_timeout_secs(
            p.as_ptr(),
            deadline_timeout(deadline, PARENT_TIMEOUT_SECS).ok_or(K_AX_ERROR_CANNOT_COMPLETE)?,
        );
    }
    Ok(parent)
}

/// What `el` is inside of, nearest first, as far as it can be read before `deadline`.
pub(super) fn ancestors(el: AXUIElementRef, deadline: Instant) -> impl Iterator<Item = CfRef> {
    let up = move |el: AXUIElementRef| copy_ax_parent(el, deadline).ok().flatten();
    std::iter::successors(up(el), move |cur| up(cur.as_ptr()))
}

/// Set an explicit per-element AX messaging timeout (used at dispatch time so late walk deadlines never linger).
pub(super) fn set_ax_timeout_secs(el: AXUIElementRef, secs: f32) {
    // SAFETY: `el` is a valid live AXUIElementRef.
    unsafe {
        let _ = AXUIElementSetMessagingTimeout(el, secs);
    }
}

/// Apply an adaptive timeout strictly bounded by remaining time before `deadline`, returning `false` once expired.
#[must_use]
pub(super) fn apply_deadline_timeout(el: AXUIElementRef, deadline: Instant) -> bool {
    let remaining = deadline.saturating_duration_since(Instant::now()).as_secs_f32();
    if remaining <= 0.001 {
        return false;
    }
    let clamped = (remaining * 0.25).clamp(0.001, 0.15).min(remaining);
    set_ax_timeout_secs(el, clamped);
    true
}

/// Read the owning PID of an `AXUIElementRef`, surfacing the raw `AXError` code on failure.
pub(super) fn ax_element_pid_checked(el: AXUIElementRef) -> Result<u32, i32> {
    let mut pid: i32 = 0;
    // SAFETY: `el` is a valid AXUIElementRef.
    match unsafe { AXUIElementGetPid(el, &mut pid) } {
        K_AX_ERROR_SUCCESS => u32::try_from(pid).ok().filter(|&pid| pid != 0).ok_or(K_AX_ERROR_NO_VALUE),
        err => Err(err),
    }
}

/// Read the owning PID of an `AXUIElementRef`.
#[must_use]
pub(super) fn ax_element_pid(el: AXUIElementRef) -> Option<u32> {
    ax_element_pid_checked(el).ok()
}

/// True if `el` is the pill macOS shows on a shared window (`WindowSharingSessionButton`).
#[must_use]
pub(super) fn is_sharing_indicator(el: AXUIElementRef, deadline: Instant) -> bool {
    if !apply_deadline_timeout(el, deadline) {
        return false;
    }
    let children = copy_ax_element_array_paged(el, "AXChildren", 2);
    let [only] = children.as_slice() else { return false };
    apply_deadline_timeout(only.as_ptr(), deadline)
        && is_sharing_indicator_children(&[copy_ax_string(only.as_ptr(), "AXTitle").as_deref()])
}

const TITLEBAR_BAND_MAX_HEIGHT: f64 = 64.0;
const TRAFFIC_LIGHT_MARGIN: f64 = 4.0;
const TRAFFIC_LIGHT_CLEARANCE: f64 = 16.0;

fn read_rect(el: AXUIElementRef) -> Option<Rect> {
    read_element_bounds(el)
        .filter(|r| [r.x, r.y, r.width, r.height].iter().all(|v| v.is_finite()) && r.width > 0.0 && r.height > 0.0)
}

fn rect_in_titlebar_band(r: Rect, win_bounds: Rect) -> bool {
    r.width > 0.0
        && r.height > 0.0
        && r.x >= win_bounds.x - 1.0
        && r.x + r.width <= win_bounds.x + win_bounds.width + 1.0
        && r.y >= win_bounds.y - 1.0
        && r.y + r.height <= win_bounds.y + TITLEBAR_BAND_MAX_HEIGHT
}

fn hits_any_rect_with_margin(pt: (f64, f64), rects: &[Rect], margin: f64) -> bool {
    rects.iter().any(|r| {
        pt.0 >= r.x - margin
            && pt.0 <= r.x + r.width + margin
            && pt.1 >= r.y - margin
            && pt.1 <= r.y + r.height + margin
    })
}

#[derive(Debug, PartialEq)]
struct TitlebarActivationPlan {
    direct_title: Option<(f64, f64)>,
    strip_candidates: Vec<(f64, f64)>,
}

/// Pure titlebar activation-point planner used when macOS reports `AXActivationPoint` as unset
/// (`(-1, screenH + 1)` on Chromium, Electron, GTK3, and other cross-platform toolkits).
fn plan_titlebar_activation_points(
    win_bounds: Rect,
    title_el: Option<Rect>,
    traffic_lights: &[Rect],
) -> TitlebarActivationPlan {
    if win_bounds.width < 60.0 || win_bounds.height < 40.0 {
        return TitlebarActivationPlan { direct_title: None, strip_candidates: Vec::new() };
    }
    let valid_lights: Vec<Rect> =
        traffic_lights.iter().copied().filter(|&r| rect_in_titlebar_band(r, win_bounds)).collect();

    let direct_title = title_el.and_then(|tr| {
        if !rect_in_titlebar_band(tr, win_bounds) {
            return None;
        }
        let pt = tr.center();
        (win_bounds.contains(pt.0, pt.1) && !hits_any_rect_with_margin(pt, &valid_lights, TRAFFIC_LIGHT_MARGIN))
            .then_some(pt)
    });

    let mut strip_candidates = Vec::new();
    if !valid_lights.is_empty() {
        let sum_y: f64 = valid_lights.iter().map(|r| r.y + r.height * 0.5).sum();
        let ty = sum_y / (valid_lights.len() as f64);
        let max_light_right = valid_lights.iter().map(|r| r.x + r.width).fold(win_bounds.x, f64::max);
        let left_safe = max_light_right + TRAFFIC_LIGHT_CLEARANCE;
        let right_safe = win_bounds.x + win_bounds.width - TRAFFIC_LIGHT_CLEARANCE;
        if left_safe <= right_safe && win_bounds.contains(left_safe, ty) {
            for px in [win_bounds.x + win_bounds.width * 0.5, left_safe, right_safe] {
                if px >= left_safe
                    && px <= right_safe
                    && win_bounds.contains(px, ty)
                    && !hits_any_rect_with_margin((px, ty), &valid_lights, TRAFFIC_LIGHT_MARGIN)
                    && !strip_candidates.iter().any(|&(ex, _): &(f64, f64)| (ex - px).abs() < 4.0)
                {
                    strip_candidates.push((px, ty));
                }
            }
        }
    }
    TitlebarActivationPlan { direct_title, strip_candidates }
}

fn is_inert_titlebar_hit_role(role: &str) -> bool {
    matches!(role, "AXWindow" | "AXStaticText" | "AXToolbar")
}

/// Resolve a safe, verified titlebar activation point for `make_key` on `(pid, win_el)`:
/// 1. `AXActivationPoint` when finite and inside `win_bounds`.
/// 2. `AXTitleUIElement` center when inside the top titlebar band away from traffic lights.
/// 3. An AX-hit-tested inert chrome point along the verified traffic-light titlebar strip.
///
/// Returns `None` on borderless panels or when no safe inert point can be verified.
#[must_use]
pub(super) fn read_activation_point(pid: u32, win_el: AXUIElementRef, win_bounds: Rect) -> Option<(f64, f64)> {
    if let Some(val) = copy_ax_element(win_el, "AXActivationPoint")
        && let Some(pt) = ax_value_point(val.as_ptr())
        && pt.x.is_finite()
        && pt.y.is_finite()
        && win_bounds.contains(pt.x, pt.y)
    {
        return Some((pt.x, pt.y));
    }

    let title_rect = copy_ax_ui_element(win_el, "AXTitleUIElement").and_then(|el| read_rect(el.as_ptr()));
    let mut lights = Vec::new();
    for attr in ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"] {
        if let Some(btn) = copy_ax_ui_element(win_el, attr)
            && let Some(r) = read_rect(btn.as_ptr())
        {
            lights.push(r);
        }
    }
    let plan = plan_titlebar_activation_points(win_bounds, title_rect, &lights);
    if let Some(pt) = plan.direct_title {
        return Some(pt);
    }
    if plan.strip_candidates.is_empty() {
        return None;
    }
    let app = ax_app(pid, 0.08)?;
    plan.strip_candidates.into_iter().find(|&pt| {
        ax_hit(&app, pt).ok().flatten().is_some_and(|hit| {
            copy_ax_string(hit.as_ptr(), "AXRole").as_deref().is_some_and(is_inert_titlebar_hit_role)
        })
    })
}

pub(super) fn cf_array_to_ax_elements(arr: CFTypeRef) -> Vec<CfRef> {
    if arr.is_null() {
        return Vec::new();
    }
    // SAFETY: Checks CFArray type ID and each item's AXUIElement type ID before retaining.
    unsafe {
        if CFGetTypeID(arr) != CFArrayGetTypeID() {
            return Vec::new();
        }
        let count = CFArrayGetCount(arr);
        let ax_tid = AXUIElementGetTypeID();
        let mut out = Vec::with_capacity(usize::try_from(count.max(0)).unwrap_or(0));
        for i in 0..count {
            let item = CFArrayGetValueAtIndex(arr, i);
            if !item.is_null()
                && CFGetTypeID(item) == ax_tid
                && let Some(retained) = CfRef::retain_borrowed(item)
            {
                out.push(retained);
            }
        }
        out
    }
}

pub(super) fn copy_ax_string(el: AXUIElementRef, attr: &str) -> Option<String> {
    copy_ax_element(el, attr).and_then(|val| cf_string_to_rust(val.as_ptr()))
}

/// Copy a string attribute distinguishing absence (`Ok(None)`) from AX/type errors (`Err(rc)`).
pub(super) fn copy_ax_string_checked(el: AXUIElementRef, attr: &str) -> Result<Option<String>, i32> {
    match copy_ax_raw(el, attr)? {
        None => Ok(None),
        Some(val) => cf_string_to_rust(val.as_ptr()).map(Some).ok_or(-1),
    }
}

/// Copy an attribute distinguishing "absent" (`Ok(None)`: no value / unsupported) from AX failures
/// such as timeouts or a dead element (`Err(rc)`).
pub(super) fn copy_ax_raw(el: AXUIElementRef, attr: &str) -> Result<Option<CfRef>, i32> {
    let cf_attr = cf_string(attr).ok_or(K_AX_ERROR_NO_VALUE)?;
    let mut out: CFTypeRef = ptr::null();
    // SAFETY: `el` and `cf_attr` are valid live CF objects.
    let rc = unsafe { AXUIElementCopyAttributeValue(el, cf_attr.as_ptr(), &mut out) };
    match rc {
        K_AX_ERROR_SUCCESS => Ok(CfRef::from_owned(out)),
        K_AX_ERROR_NO_VALUE | K_AX_ERROR_ATTRIBUTE_UNSUPPORTED => Ok(None),
        err => Err(err),
    }
}

/// Exact three-state checkbox value decoding: preserves Chromium/AppKit mixed (`2`) instead of collapsing it to `true`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum CheckedState {
    Unchecked,
    Checked,
    Mixed,
}

pub(super) fn copy_ax_checked_state(el: AXUIElementRef) -> Option<CheckedState> {
    let val = copy_ax_element(el, "AXValue")?;
    match cf_bool(val.as_ptr()).map(i64::from).or_else(|| cf_number_i64(val.as_ptr()))? {
        0 => Some(CheckedState::Unchecked),
        1 => Some(CheckedState::Checked),
        2 => Some(CheckedState::Mixed),
        _ => None,
    }
}

pub(super) fn copy_ax_bool_or_int(el: AXUIElementRef, attr: &str) -> Option<bool> {
    let val = copy_ax_element(el, attr)?;
    cf_bool(val.as_ptr()).or_else(|| cf_number_i64(val.as_ptr()).map(|n| n != 0))
}

pub(super) fn copy_ax_f64(el: AXUIElementRef, attr: &str) -> Option<f64> {
    let val = copy_ax_element(el, attr)?;
    cf_number_f64(val.as_ptr()).or_else(|| cf_number_i64(val.as_ptr()).map(|n| n as f64))
}

pub(super) fn copy_ax_element(el: AXUIElementRef, attr: &str) -> Option<CfRef> {
    copy_ax_raw(el, attr).ok().flatten()
}

/// Copy an attribute strictly verified to be a CoreFoundation `AXUIElementRef` (`AXUIElementGetTypeID()`).
pub(super) fn copy_ax_ui_element(el: AXUIElementRef, attr: &str) -> Option<CfRef> {
    let val = copy_ax_element(el, attr)?;
    // SAFETY: `val` is a valid live CF object.
    unsafe { (CFGetTypeID(val.as_ptr()) == AXUIElementGetTypeID()).then_some(val) }
}

/// Page up to `max_items` `AXUIElementRef` items from an AX array attribute, distinguishing
/// absence (`Ok(vec![])`) from AX errors such as timeouts or IPC failures (`Err(rc)`).
pub(super) fn copy_ax_element_array_paged_checked(
    el: AXUIElementRef,
    attr: &str,
    max_items: usize,
) -> Result<Vec<CfRef>, i32> {
    let cf_attr = cf_string(attr).ok_or(K_AX_ERROR_NO_VALUE)?;
    let limit = isize::try_from(max_items).map_err(|_| K_AX_ERROR_NO_VALUE)?;
    let mut out: CFTypeRef = ptr::null();
    // SAFETY: `el` and `cf_attr` are valid live CF objects; `out` receives an owned CFArrayRef.
    let rc = unsafe { AXUIElementCopyAttributeValues(el, cf_attr.as_ptr(), 0, limit, &mut out) };
    match rc {
        K_AX_ERROR_SUCCESS => {
            Ok(CfRef::from_owned(out).map(|arr| cf_array_to_ax_elements(arr.as_ptr())).unwrap_or_default())
        }
        K_AX_ERROR_NO_VALUE | K_AX_ERROR_ATTRIBUTE_UNSUPPORTED => Ok(Vec::new()),
        // AppKit can reject index zero on an empty array. Only a successful count
        // of zero distinguishes that case from a failed policy lookup.
        K_AX_ERROR_ILLEGAL_ARGUMENT | K_AX_ERROR_FAILURE if limit > 0 => {
            let mut count = -1;
            // SAFETY: Same live element and attribute as above, with writable count storage.
            let status = unsafe { AXUIElementGetAttributeValueCount(el, cf_attr.as_ptr(), &mut count) };
            if status == K_AX_ERROR_SUCCESS && count == 0 { Ok(Vec::new()) } else { Err(rc) }
        }
        err => Err(err),
    }
}

/// Page up to `max_items` `AXUIElementRef` items from an AX array attribute without bulk-copying.
pub(super) fn copy_ax_element_array_paged(el: AXUIElementRef, attr: &str, max_items: usize) -> Vec<CfRef> {
    copy_ax_element_array_paged_checked(el, attr, max_items).unwrap_or_default()
}

const GEOMETRY_ATTRS: &[&str] = &["AXPosition", "AXSize"];

pub(super) fn read_element_bounds(el: AXUIElementRef) -> Option<Rect> {
    let batch = copy_attrs(el, GEOMETRY_ATTRS).ok()?;
    let p = ax_value_point(batch_ref(&batch, 0)?)?;
    let s = ax_value_size(batch_ref(&batch, 1)?)?;
    Some(Rect { x: p.x, y: p.y, width: s.width, height: s.height })
}

pub(super) fn is_attr_settable(el: AXUIElementRef, attr: &str) -> bool {
    let Some(cf_attr) = cf_string(attr) else {
        return false;
    };
    let mut settable: u8 = 0;
    // SAFETY: `el` and `cf_attr` are live CF objects; `settable` is writable stack u8.
    let rc = unsafe { AXUIElementIsAttributeSettable(el, cf_attr.as_ptr(), &mut settable) };
    rc == K_AX_ERROR_SUCCESS && settable != 0
}

/// A `CFArray` of attribute names.
pub(super) fn attr_array(names: &[&str]) -> Option<CfRef> {
    let owned: Vec<CfRef> = names.iter().map(|name| cf_string(name)).collect::<Option<_>>()?;
    let refs: Vec<CFTypeRef> = owned.iter().map(CfRef::as_ptr).collect();
    cf_array_from_refs(&refs)
}

/// Reads all of `names` in one call. The array of names is cached by static slice pointer+len.
pub(super) fn copy_attrs(el: AXUIElementRef, names: &'static [&'static str]) -> Result<CfRef, i32> {
    static ARRAYS: OnceLock<Mutex<HashMap<(usize, usize), CfRef>>> = OnceLock::new();
    let key = (names.as_ptr() as usize, names.len());
    let made = || {
        let mut arrays = ARRAYS.get_or_init(Mutex::default).lock().ok()?;
        if let Some(known) = arrays.get(&key) {
            return Some(known.clone());
        }
        let array = attr_array(names)?;
        arrays.insert(key, array.clone());
        Some(array)
    };
    copy_batch(el, &made().ok_or(K_AX_ERROR_CANNOT_COMPLETE)?)
}

pub(super) fn copy_batch(el: AXUIElementRef, attrs: &CfRef) -> Result<CfRef, i32> {
    let mut out: CFTypeRef = ptr::null();
    // SAFETY: `el` and `attrs` are live CF objects; `out` receives an owned CFArrayRef on success.
    match unsafe { AXUIElementCopyMultipleAttributeValues(el, attrs.as_ptr(), 0, &mut out) } {
        K_AX_ERROR_SUCCESS => CfRef::from_owned(out).ok_or(K_AX_ERROR_CANNOT_COMPLETE),
        err => Err(err),
    }
}

pub(super) fn batch_ref(batch: &CfRef, idx: isize) -> Option<CFTypeRef> {
    batch_ref_checked(batch, idx, false).ok().flatten()
}

/// Distinguish benignly absent batch attributes (`kCFNull` / `kAXErrorNoValue` / `kAXErrorAttributeUnsupported`)
/// from AX IPC failures or malformed values (`Err`) so security classification fails closed.
fn batch_ref_checked(batch: &CfRef, idx: isize, allow_appkit_label_absence: bool) -> Result<Option<CFTypeRef>, i32> {
    // SAFETY: `batch` is a CFArray returned by AXUIElementCopyMultipleAttributeValues.
    unsafe {
        if CFGetTypeID(batch.as_ptr()) != CFArrayGetTypeID() || idx < 0 || idx >= CFArrayGetCount(batch.as_ptr()) {
            return Err(-1);
        }
        let val = CFArrayGetValueAtIndex(batch.as_ptr(), idx);
        if cf_is_null(val) {
            return Ok(None);
        }
        if let Some(code) = ax_error_code(val) {
            return if is_benign_batch_absence(code, allow_appkit_label_absence) { Ok(None) } else { Err(code) };
        }
        Ok(Some(val))
    }
}

#[must_use]
fn is_benign_batch_absence(code: i32, allow_appkit_label_absence: bool) -> bool {
    if code == K_AX_ERROR_NO_VALUE || code == K_AX_ERROR_ATTRIBUTE_UNSUPPORTED {
        return true;
    }
    // AppKit `NSTextView` (TextEdit, Notes, etc.) routinely returns `kAXErrorFailure (-25200)` or
    // `kAXErrorNotImplemented (-25208)` for optional label attributes like `AXDescription`, and
    // macOS 27 AppKit `AXToolbar` `AXButton`s return `-25200` for `AXSubrole`, even while `AXRole`
    // succeeds cleanly in the same IPC batch. Keep `AXRole` and text/value/unclassified `AXSubrole`
    // strict, and always fail closed on IPC/element errors (`CannotComplete`, `InvalidUIElement`, etc.).
    allow_appkit_label_absence && matches!(code, K_AX_ERROR_FAILURE | K_AX_ERROR_NOT_IMPLEMENTED)
}

/// Non-text action/chrome roles that cannot be macOS secure text inputs (`AXSecureTextField`),
/// where AppKit (e.g. macOS 27 `AXToolbar` `AXButton`s) can return `kAXErrorFailure (-25200)` or
/// `kAXErrorNotImplemented (-25208)` for `AXSubrole` even while `AXRole` succeeds cleanly.
#[must_use]
fn allows_appkit_subrole_absence(role: &str) -> bool {
    matches!(
        role,
        "AXButton"
            | "AXCheckBox"
            | "AXRadioButton"
            | "AXDisclosureTriangle"
            | "AXToolbar"
            | "AXMenuButton"
            | "AXLink"
            | "AXTab"
    )
}

pub(super) fn batch_string_checked(batch: &CfRef, idx: isize) -> Result<Option<String>, i32> {
    batch_ref_checked(batch, idx, false)?.map(|val| cf_string_to_rust(val).ok_or(-1)).transpose()
}

/// Read `AXSubrole` with role-aware AppKit absence tolerance: text/value-bearing, web, container,
/// and unclassified roles stay strictly fail-closed on every error code, while verified non-text
/// action/chrome roles tolerate AppKit `kAXErrorFailure`/`kAXErrorNotImplemented` (still failing
/// closed on IPC/element errors like `CannotComplete`/`InvalidUIElement` and non-string values).
pub(super) fn batch_subrole_checked(
    batch: &CfRef,
    idx: isize,
    verified_role: Option<&str>,
) -> Result<Option<String>, i32> {
    let allow_appkit = verified_role.is_some_and(allows_appkit_subrole_absence);
    batch_ref_checked(batch, idx, allow_appkit)?.map(|val| cf_string_to_rust(val).ok_or(-1)).transpose()
}

pub(super) fn batch_optional_label_checked(batch: &CfRef, idx: isize) -> Result<Option<String>, i32> {
    batch_ref_checked(batch, idx, true)?.map(|val| cf_string_to_rust(val).ok_or(-1)).transpose()
}

pub(super) fn batch_bool(batch: &CfRef, idx: isize) -> Option<bool> {
    batch_ref(batch, idx).and_then(cf_bool)
}

/// Distinguish absent boolean batch attributes from IPC failures or malformed non-boolean values.
pub(super) fn batch_bool_checked(batch: &CfRef, idx: isize) -> Result<Option<bool>, i32> {
    batch_ref_checked(batch, idx, false)?
        .map(|val| {
            cf_bool(val)
                .or_else(|| match cf_number_i64(val) {
                    Some(0) => Some(false),
                    Some(1) => Some(true),
                    _ => None,
                })
                .ok_or(-1)
        })
        .transpose()
}

pub(super) fn batch_i64(batch: &CfRef, idx: isize) -> Option<i64> {
    batch_ref(batch, idx).and_then(cf_number_i64)
}

/// Distinguish absent numeric batch attributes from IPC failures or malformed non-number values.
pub(super) fn batch_i64_checked(batch: &CfRef, idx: isize) -> Result<Option<i64>, i32> {
    batch_ref_checked(batch, idx, false)?.map(|val| cf_number_i64(val).ok_or(-1)).transpose()
}

/// The children to walk into: only the visible ones of a list or table, which can hold thousands.
pub(super) fn extract_batch_children(el: AXUIElementRef, batch: &CfRef, role: &str) -> Vec<CfRef> {
    let visible: &[&str] = match role {
        "AXOutline" | "AXTable" => &["AXVisibleRows", "AXVisibleChildren"],
        "AXScrollArea" | "AXList" | "AXGrid" | "AXCollectionView" => &["AXVisibleChildren"],
        _ => &[],
    };
    visible
        .iter()
        .map(|attr| copy_ax_element_array_paged(el, attr, 512))
        .find(|found| !found.is_empty())
        .unwrap_or_else(|| batch_ref(batch, 7).map(cf_array_to_ax_elements).unwrap_or_default())
}

pub(super) fn choose_label(
    title: Option<&str>,
    desc: Option<&str>,
    help: Option<&str>,
    placeholder: Option<&str>,
) -> String {
    for candidate in [title, desc, help, placeholder].into_iter().flatten() {
        if !candidate.trim().is_empty() {
            return plain_label(candidate, MAX_LABEL_CHARS);
        }
    }
    String::new()
}

#[cfg(test)]
mod tests {
    use super::{is_inert_titlebar_hit_role, plan_titlebar_activation_points};
    use crate::protocol::Rect;

    #[test]
    fn titlebar_activation_prefers_title_element_and_avoids_traffic_lights() {
        let win = Rect { x: 100.0, y: 40.0, width: 1150.0, height: 800.0 };
        let close = Rect { x: 112.0, y: 52.0, width: 16.0, height: 16.0 };
        let title = Rect { x: 450.0, y: 48.0, width: 250.0, height: 22.0 };
        let plan = plan_titlebar_activation_points(win, Some(title), &[close]);
        assert_eq!(plan.direct_title, Some((575.0, 59.0)));
        assert!(!plan.strip_candidates.is_empty());
        assert!(plan.strip_candidates.iter().all(|&(x, _)| x >= close.x + close.width + 16.0));
    }

    #[test]
    fn titlebar_activation_generates_verified_strip_for_chrome_and_skips_borderless_panels() {
        let chrome = Rect { x: 262.0, y: 39.0, width: 1200.0, height: 1086.0 };
        let close = Rect { x: 274.0, y: 51.5, width: 16.0, height: 16.0 };
        let plan = plan_titlebar_activation_points(chrome, None, &[close]);
        assert_eq!(plan.direct_title, None);
        assert_eq!(plan.strip_candidates.len(), 3);
        assert!((plan.strip_candidates[0].1 - 59.5).abs() < 1e-6);
        assert!(plan.strip_candidates.iter().all(|&(x, _)| (306.0..=1446.0).contains(&x)));

        // Borderless floating panel (no title element, no traffic lights): never guess!
        let panel = Rect { x: 16.0, y: 100.0, width: 300.0, height: 200.0 };
        let empty = plan_titlebar_activation_points(panel, None, &[]);
        assert_eq!(empty.direct_title, None);
        assert!(empty.strip_candidates.is_empty());

        assert!(is_inert_titlebar_hit_role("AXWindow"));
        assert!(is_inert_titlebar_hit_role("AXStaticText"));
        assert!(is_inert_titlebar_hit_role("AXToolbar"));
        assert!(!is_inert_titlebar_hit_role("AXButton"));
        assert!(!is_inert_titlebar_hit_role("AXRadioButton"));
        assert!(!is_inert_titlebar_hit_role("AXWebArea"));
    }
}
