//! CoreFoundation conversions, runtime `dlsym` optional SPI probes, and macOS Security pinning.

#![allow(unsafe_code, reason = "isolated macOS CoreFoundation/Security/dlsym FFI helpers")]

use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString, c_int, c_void};
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use super::ffi::{
    AXUIElementCopyAttributeValue, AXUIElementCreateSystemWide, AXUIElementGetPid, AXUIElementRef, AXValueCreate,
    AXValueGetType, AXValueGetTypeID, AXValueGetValue, CFArrayCreate, CFArrayGetCount, CFArrayGetTypeID, CFArrayRef,
    CFBooleanGetTypeID, CFBooleanGetValue, CFBundleCreate, CFBundleGetIdentifier, CFDataGetBytePtr, CFDataGetLength,
    CFDataGetTypeID, CFDataRef, CFDictionaryCreate, CFDictionaryGetTypeID, CFDictionaryGetValue, CFDictionaryRef,
    CFGetTypeID, CFNullGetTypeID, CFNumberCreate, CFNumberGetTypeID, CFNumberGetValue, CFRange,
    CFStringCreateWithBytes, CFStringGetBytes, CFStringGetCharacters, CFStringGetLength, CFStringGetTypeID, CFTypeRef,
    CFURLCreateFromFileSystemRepresentation, CGEventRef, CGImageRef, CGPoint, CGRect, CGSessionCopyCurrentDictionary,
    CGSize, CfRef, K_AX_ERROR_SUCCESS, K_AX_VALUE_AXERROR_TYPE, K_AX_VALUE_CFRANGE_TYPE, K_AX_VALUE_CGPOINT_TYPE,
    K_AX_VALUE_CGSIZE_TYPE, K_CF_NUMBER_FLOAT64_TYPE, K_CF_NUMBER_SINT32_TYPE, K_CF_NUMBER_SINT64_TYPE,
    K_CF_STRING_ENCODING_UTF8, K_CS_VALID, K_SEC_CS_DYNAMIC_INFORMATION, K_SEC_CS_SIGNING_INFORMATION,
    PROC_PIDTBSDINFO, ProcBsdInfo, ProcessSerialNumber, SecCodeCheckValidity, SecCodeCopyGuestWithAttributes,
    SecCodeCopySigningInformation, SecCodeRef, kCFTypeArrayCallBacks, kCFTypeDictionaryKeyCallBacks,
    kCFTypeDictionaryValueCallBacks, kSecCodeInfoIdentifier, kSecCodeInfoStatus, kSecCodeInfoTeamIdentifier,
    kSecCodeInfoUnique, kSecGuestAttributePid, proc_pidinfo, proc_pidpath,
};

use super::objc_rt::{AutoreleasePool, ensure_appkit_loaded, objc_class, objc_msgSend, objc_sel};

/// Runtime `dlsym`-gated optional private SPIs and dynamically loaded macOS symbols.
pub(super) struct OptionalSpis {
    pub ax_get_window: Option<unsafe extern "C" fn(AXUIElementRef, *mut u32) -> i32>,
    pub ax_create_with_remote_token: Option<unsafe extern "C" fn(CFDataRef) -> AXUIElementRef>,
    pub cg_event_set_window_location: Option<unsafe extern "C" fn(CGEventRef, CGPoint)>,
    pub cg_window_list_create_image: Option<unsafe extern "C" fn(CGRect, u32, u32, u32) -> CGImageRef>,
    pub cps_get_front_process: Option<unsafe extern "C" fn(*mut ProcessSerialNumber) -> i32>,
    pub get_process_pid: Option<unsafe extern "C" fn(*const ProcessSerialNumber, *mut i32) -> i32>,
    pub get_next_process: Option<unsafe extern "C" fn(*mut ProcessSerialNumber) -> i32>,
    pub set_front_process_with_options: Option<unsafe extern "C" fn(*const ProcessSerialNumber, u32) -> i32>,
    pub cps_release_key_focus: Option<unsafe extern "C" fn(*const ProcessSerialNumber) -> i32>,
    pub is_secure_event_input_enabled: Option<unsafe extern "C" fn() -> u8>,
    pub sls_main_connection_id: Option<unsafe extern "C" fn() -> u32>,
    pub sls_hw_capture_window_list: Option<unsafe extern "C" fn(u32, *const u32, i32, u32, CGRect) -> CFArrayRef>,
    pub sls_copy_spaces_for_windows: Option<unsafe extern "C" fn(u32, i32, CFArrayRef) -> CFArrayRef>,
    pub responsibility_get_pid: Option<unsafe extern "C" fn(c_int) -> c_int>,
}

// SAFETY: Loaded dylib function pointers remain valid for the entire process lifetime.
unsafe impl Send for OptionalSpis {}
// SAFETY: Function pointers are immutable after `OnceLock` initialization.
unsafe impl Sync for OptionalSpis {}

pub(super) fn optional_spis() -> &'static OptionalSpis {
    static SPIS: OnceLock<OptionalSpis> = OnceLock::new();
    SPIS.get_or_init(|| {
        let app_svc = dlopen_lazy("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices");
        let cg = dlopen_lazy("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics");
        let carbon = dlopen_lazy("/System/Library/Frameworks/Carbon.framework/Carbon");
        let skylight = dlopen_lazy("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight");
        let libsys = dlopen_lazy("/usr/lib/libSystem.B.dylib");

        // SAFETY: Each symbol is resolved by exact macOS C name and cast only to its verified ABI.
        unsafe {
            OptionalSpis {
                ax_get_window: dlsym_fn(app_svc, "_AXUIElementGetWindow"),
                ax_create_with_remote_token: dlsym_fn(app_svc, "_AXUIElementCreateWithRemoteToken"),
                cg_event_set_window_location: dlsym_fn(cg, "CGEventSetWindowLocation"),
                cg_window_list_create_image: dlsym_fn(cg, "CGWindowListCreateImage"),
                cps_get_front_process: dlsym_fn(app_svc, "CPSGetFrontProcess"),
                get_process_pid: dlsym_fn(app_svc, "GetProcessPID"),
                get_next_process: dlsym_fn(app_svc, "GetNextProcess"),
                set_front_process_with_options: dlsym_fn(app_svc, "SetFrontProcessWithOptions"),
                cps_release_key_focus: dlsym_fn(app_svc, "CPSReleaseKeyFocus"),
                is_secure_event_input_enabled: dlsym_fn(carbon, "IsSecureEventInputEnabled"),
                sls_main_connection_id: dlsym_fn(skylight, "SLSMainConnectionID"),
                sls_hw_capture_window_list: dlsym_fn(skylight, "SLSHWCaptureWindowListInRect"),
                sls_copy_spaces_for_windows: dlsym_fn(skylight, "SLSCopySpacesForWindows"),
                responsibility_get_pid: dlsym_fn(libsys, "responsibility_get_pid_responsible_for_pid"),
            }
        }
    })
}

/// True when WindowServer places `window_id` on no Space at all: the app closed or ordered it out
/// but kept the window object. Minimized, hidden-app and other-Space windows all keep a Space.
/// `false` when the SPI is unavailable.
#[must_use]
pub(super) fn window_is_ordered_out(window_id: u64) -> bool {
    window_space_count(window_id, SPACES_ALL) == Some(0)
}

/// `SLSCopySpacesForWindows` selectors: the Spaces each display currently shows, the others, or all.
const SPACES_CURRENT: i32 = 5;
const SPACES_OTHER: i32 = 6;
const SPACES_ALL: i32 = 7;

/// True when `window_id` sits only on Spaces no display currently shows: another desktop or an
/// inactive full-screen Space. Minimized and hidden-app windows stay on a current Space, so they
/// don't count. `false` when the SPI is unavailable.
#[must_use]
pub(super) fn window_is_on_other_space(window_id: u64) -> bool {
    window_space_count(window_id, SPACES_CURRENT) == Some(0)
        && window_space_count(window_id, SPACES_OTHER).is_some_and(|n| n > 0)
}

/// How many Spaces matching `selector` WindowServer places `window_id` on (`None` when the SPI is unavailable).
#[must_use]
fn window_space_count(window_id: u64, selector: i32) -> Option<usize> {
    let spis = optional_spis();
    let (cid, copy) = (spis.sls_main_connection_id?, spis.sls_copy_spaces_for_windows?);
    let num = i64::try_from(window_id).ok().and_then(cf_number_from_i64)?;
    let ids = cf_array_from_refs(&[num.as_ptr()])?;
    // SAFETY: SkyLight SPI taking the main connection, a Space selector and a CFArray of CFNumber
    // window ids; returns an owned CFArray of Space ids or NULL.
    let spaces = CfRef::from_owned(unsafe { copy(cid(), selector, ids.as_ptr()) })?;
    // SAFETY: `spaces` is a live CFTypeRef; the count is read only once it is proven a CFArray.
    unsafe {
        (CFGetTypeID(spaces.as_ptr()) == CFArrayGetTypeID())
            .then(|| usize::try_from(CFArrayGetCount(spaces.as_ptr())).ok())
            .flatten()
    }
}

/// Query the kernel-recorded responsible PID for `pid` (used to verify XPC view services such as
/// `com.apple.appkit.xpc.openAndSavePanelService` acting on behalf of a leased host application).
#[must_use]
pub(super) fn responsible_pid_for(pid: u32) -> Option<u32> {
    let get_resp = optional_spis().responsibility_get_pid?;
    let pid_i32 = c_int::try_from(pid).ok()?;
    // SAFETY: Pure read-only kernel query taking a process ID.
    let responsible = unsafe { get_resp(pid_i32) };
    (responsible > 0).then(|| u32::try_from(responsible).ok()).flatten()
}

/// Kernel-verified check that macOS attributes TCC grants directly to this process (not a parent).
#[must_use]
pub(super) fn is_responsible_self() -> bool {
    responsible_pid_for(std::process::id()) == Some(std::process::id())
}

pub(super) fn dlopen_lazy(path: &str) -> *mut c_void {
    let Ok(cpath) = CString::new(path) else {
        return ptr::null_mut();
    };
    // SAFETY: `cpath` is a valid NUL-terminated path.
    unsafe { libc::dlopen(cpath.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) }
}

unsafe fn dlsym_fn<T: Copy>(handle: *mut c_void, symbol: &str) -> Option<T> {
    if handle.is_null() {
        return None;
    }
    let Ok(csym) = CString::new(symbol) else {
        return None;
    };
    // SAFETY: `handle` is non-null from `dlopen` and `csym` is NUL-terminated.
    let raw = unsafe { libc::dlsym(handle, csym.as_ptr()) };
    if raw.is_null() {
        return None;
    }
    // SAFETY: Caller guarantees `T` is a C function pointer matching `symbol`.
    Some(unsafe { std::mem::transmute_copy(&raw) })
}

/// Hot static CoreGraphics / Accessibility / ImageIO dictionary and attribute keys interned once
/// for the process lifetime so hot loops never allocate/release transient `CFString`s.
const INTERNED_CF_STRINGS: &[&str] = &[
    // CGWindowList & CGRect bounds dictionary keys
    "kCGWindowOwnerPID",
    "kCGWindowNumber",
    "kCGWindowLayer",
    "kCGWindowBounds",
    "kCGWindowName",
    "kCGWindowIsOnscreen",
    "kCGWindowAlpha",
    "kCGWindowOwnerName",
    "X",
    "Y",
    "Width",
    "Height",
    // CGSession security dictionary keys
    "CGSSessionScreenIsLocked",
    "kCGSSessionSecureInputPID",
    // ImageIO UTI
    "public.jpeg",
    // Hot Accessibility attribute / action / predicate keys
    "AXActivationPoint",
    "AXAnyTypeSearchKey",
    "AXChildren",
    "AXDescription",
    "AXDirection",
    "AXDirectionNext",
    "AXEnabled",
    "AXEnhancedUserInterface",
    "AXExpanded",
    "AXFocused",
    "AXFocusedApplication",
    "AXFocusedUIElement",
    "AXFocusedWindow",
    "AXFrontmost",
    "AXHelp",
    "AXHidden",
    "AXHorizontalScrollBar",
    "AXIdentifier",
    "AXImmediateDescendantsOnly",
    "AXLinkedUIElements",
    "AXMainWindow",
    "AXManualAccessibility",
    "AXMenuBar",
    "AXMenuItemCmdChar",
    "AXMenuItemCmdGlyph",
    "AXMenuItemCmdModifiers",
    "AXMenuItemCmdVirtualKey",
    "AXMinimized",
    "AXNumberOfCharacters",
    "AXParent",
    "AXPick",
    "AXPlaceholderValue",
    "AXPosition",
    "AXPress",
    "AXRaise",
    "AXResultsLimit",
    "AXRole",
    "AXRoleDescription",
    "AXSearchKey",
    "AXSelected",
    "AXSelectedChildren",
    "AXSelectedText",
    "AXSelectedTextRange",
    "AXSheets",
    "AXShowMenu",
    "AXSize",
    "AXStringForRange",
    "AXSubrole",
    "AXTitle",
    "AXTitleUIElement",
    "AXUIElementsForSearchPredicate",
    "AXURL",
    "AXValue",
    "AXVerticalScrollBar",
    "AXVisibleCharacterRange",
    "AXVisibleChildren",
    "AXVisibleRows",
    "AXWindow",
    "AXWindows",
    "ChromeAXNodeId",
];

fn cf_string_alloc(s: &str) -> Option<CfRef> {
    let len = isize::try_from(s.len()).ok()?;
    // SAFETY: `s.as_ptr()` is valid UTF-8 for `len` bytes.
    let raw = unsafe { CFStringCreateWithBytes(ptr::null(), s.as_ptr(), len, K_CF_STRING_ENCODING_UTF8, 0) };
    CfRef::from_owned(raw)
}

/// Borrow a process-lifetime interned `CFStringRef` for known hot keys without locking or allocating.
#[must_use]
pub(super) fn interned_cf_string(s: &str) -> Option<CFTypeRef> {
    static INTERNED: OnceLock<HashMap<&'static str, CfRef>> = OnceLock::new();
    let map = INTERNED.get_or_init(|| {
        let mut table = HashMap::with_capacity(INTERNED_CF_STRINGS.len());
        for &key in INTERNED_CF_STRINGS {
            if let Some(cf) = cf_string_alloc(key) {
                table.insert(key, cf);
            }
        }
        table
    });
    map.get(s).map(CfRef::as_ptr)
}

#[must_use]
pub(super) fn cf_string(s: &str) -> Option<CfRef> {
    if let Some(cached) = interned_cf_string(s) {
        return CfRef::retain_borrowed(cached);
    }
    cf_string_alloc(s)
}

#[must_use]
pub(super) fn cf_string_to_rust(cf: CFTypeRef) -> Option<String> {
    if cf.is_null() {
        return None;
    }
    // SAFETY: Verifies CFString type ID before reading UTF-8 bytes.
    unsafe {
        if CFGetTypeID(cf) != CFStringGetTypeID() {
            return None;
        }
        let len = CFStringGetLength(cf);
        if len <= 0 {
            return Some(String::new());
        }
        let range = CFRange { location: 0, length: len };
        let mut needed: isize = 0;
        let converted = CFStringGetBytes(cf, range, K_CF_STRING_ENCODING_UTF8, 0, 0, ptr::null_mut(), 0, &mut needed);
        if converted == len && needed > 0 {
            let buf_len = usize::try_from(needed).ok()?;
            let mut buf = vec![0u8; buf_len];
            let mut written: isize = 0;
            let converted2 =
                CFStringGetBytes(cf, range, K_CF_STRING_ENCODING_UTF8, 0, 0, buf.as_mut_ptr(), needed, &mut written);
            if converted2 == len && written == needed {
                return String::from_utf8(buf).ok();
            }
        }
        // Fallback for strings containing unpaired UTF-16 surrogates (e.g. raw web DOM / window titles).
        let utf16_len = usize::try_from(len).ok()?;
        let mut units = vec![0u16; utf16_len];
        CFStringGetCharacters(cf, range, units.as_mut_ptr());
        Some(String::from_utf16_lossy(&units))
    }
}

#[must_use]
pub(super) fn cf_bool(cf: CFTypeRef) -> Option<bool> {
    if cf.is_null() {
        return None;
    }
    // SAFETY: Verifies CFBoolean type ID before dereferencing.
    unsafe { (CFGetTypeID(cf) == CFBooleanGetTypeID()).then(|| CFBooleanGetValue(cf) != 0) }
}

/// A `CFNumber` as `T`, which has to be what `kind` says.
fn cf_number<T: Default>(cf: CFTypeRef, kind: isize) -> Option<T> {
    let mut out = T::default();
    // SAFETY: The type is checked before the value is copied into `out`, which `kind` describes.
    let read = !cf.is_null()
        && unsafe { CFGetTypeID(cf) == CFNumberGetTypeID() && CFNumberGetValue(cf, kind, (&raw mut out).cast()) != 0 };
    read.then_some(out)
}

#[must_use]
pub(super) fn cf_number_i64(cf: CFTypeRef) -> Option<i64> {
    cf_number(cf, K_CF_NUMBER_SINT64_TYPE)
}

#[must_use]
pub(super) fn cf_number_f64(cf: CFTypeRef) -> Option<f64> {
    cf_number(cf, K_CF_NUMBER_FLOAT64_TYPE)
}

#[must_use]
pub(super) fn cf_number_from_i32(val: i32) -> Option<CfRef> {
    // SAFETY: `val` is a valid stack i32 matching K_CF_NUMBER_SINT32_TYPE.
    CfRef::from_owned(unsafe { CFNumberCreate(ptr::null(), K_CF_NUMBER_SINT32_TYPE, (&raw const val).cast()) })
}

#[must_use]
pub(super) fn cf_number_from_i64(val: i64) -> Option<CfRef> {
    // SAFETY: `val` is a valid stack i64 matching K_CF_NUMBER_SINT64_TYPE.
    CfRef::from_owned(unsafe { CFNumberCreate(ptr::null(), K_CF_NUMBER_SINT64_TYPE, (&raw const val).cast()) })
}

#[must_use]
pub(super) fn cf_number_from_f64(val: f64) -> Option<CfRef> {
    // SAFETY: `val` is a valid stack f64 matching K_CF_NUMBER_FLOAT64_TYPE.
    CfRef::from_owned(unsafe { CFNumberCreate(ptr::null(), K_CF_NUMBER_FLOAT64_TYPE, (&raw const val).cast()) })
}

#[must_use]
pub(super) fn cf_dict_get(dict: CFDictionaryRef, key: &str) -> CFTypeRef {
    if dict.is_null() {
        return ptr::null();
    }
    // SAFETY: Verifies `dict` is a live CFDictionaryRef before looking up `key`.
    if unsafe { CFGetTypeID(dict) != CFDictionaryGetTypeID() } {
        return ptr::null();
    }
    if let Some(cf_key) = interned_cf_string(key) {
        // SAFETY: `dict` is a verified CFDictionaryRef and `cf_key` is a static process-lifetime CFString.
        return unsafe { CFDictionaryGetValue(dict, cf_key) };
    }
    let Some(cf_key) = cf_string_alloc(key) else {
        return ptr::null();
    };
    // SAFETY: `dict` is a verified CFDictionaryRef and `cf_key` is a live CFString.
    unsafe { CFDictionaryGetValue(dict, cf_key.as_ptr()) }
}

#[must_use]
pub(super) fn cf_array_from_refs(items: &[CFTypeRef]) -> Option<CfRef> {
    let len = isize::try_from(items.len()).ok()?;
    // SAFETY: `items` holds `len` valid CFTypeRef pointers.
    CfRef::from_owned(unsafe { CFArrayCreate(ptr::null(), items.as_ptr(), len, &raw const kCFTypeArrayCallBacks) })
}

#[must_use]
pub(super) fn cf_is_null(cf: CFTypeRef) -> bool {
    if cf.is_null() {
        return true;
    }
    // SAFETY: `cf` is non-null.
    unsafe { CFGetTypeID(cf) == CFNullGetTypeID() }
}

/// What an `AXValue` of `kind` holds, as the `T` that kind describes.
fn ax_value<T: Default>(cf: CFTypeRef, kind: u32) -> Option<T> {
    let mut out = T::default();
    // SAFETY: Type and kind are checked before the value is copied into `out`, which `kind` describes.
    let read = !cf.is_null()
        && unsafe {
            CFGetTypeID(cf) == AXValueGetTypeID()
                && AXValueGetType(cf) == kind
                && AXValueGetValue(cf, kind, (&raw mut out).cast()) != 0
        };
    read.then_some(out)
}

/// The `AXError` a batched read put where a value would be.
#[must_use]
pub(super) fn ax_error_code(cf: CFTypeRef) -> Option<i32> {
    ax_value(cf, K_AX_VALUE_AXERROR_TYPE)
}

#[must_use]
pub(super) fn ax_value_point(cf: CFTypeRef) -> Option<CGPoint> {
    ax_value(cf, K_AX_VALUE_CGPOINT_TYPE)
}

#[must_use]
pub(super) fn ax_value_size(cf: CFTypeRef) -> Option<CGSize> {
    ax_value(cf, K_AX_VALUE_CGSIZE_TYPE)
}

#[must_use]
pub(super) fn ax_value_range(cf: CFTypeRef) -> Option<CFRange> {
    ax_value(cf, K_AX_VALUE_CFRANGE_TYPE)
}

#[must_use]
pub(super) fn ax_create_range(range: CFRange) -> Option<CfRef> {
    // SAFETY: `range` is a valid stack CFRange matching K_AX_VALUE_CFRANGE_TYPE.
    CfRef::from_owned(unsafe { AXValueCreate(K_AX_VALUE_CFRANGE_TYPE, (&raw const range).cast()) })
}

/// Look up the Carbon `ProcessSerialNumber` for `pid`, returning `None` when not registered.
#[must_use]
pub(super) fn process_serial_number(pid: u32) -> Option<ProcessSerialNumber> {
    let pid_i32 = i32::try_from(pid).ok()?;
    let mut psn = ProcessSerialNumber::default();
    // SAFETY: `psn` is a writable stack struct for `GetProcessForPID`.
    let rc = unsafe { super::ffi::GetProcessForPID(pid_i32, &raw mut psn) };
    (rc == 0 && (psn.high_long_of_psn != 0 || psn.low_long_of_psn != 0)).then_some(psn)
}

fn workspace_frontmost_pid() -> Option<u32> {
    let _pool = AutoreleasePool::new();
    if !ensure_appkit_loaded() {
        return None;
    }
    // SAFETY: Pure read-only AppKit query inside an active autorelease pool.
    unsafe {
        let cls = objc_class("NSWorkspace")?;
        let sel_shared = objc_sel("sharedWorkspace")?;
        let sel_front = objc_sel("frontmostApplication")?;
        let sel_pid = objc_sel("processIdentifier")?;
        let send_id: extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
            std::mem::transmute(objc_msgSend as *const c_void);
        let send_i32: extern "C" fn(*mut c_void, *mut c_void) -> i32 =
            std::mem::transmute(objc_msgSend as *const c_void);
        let ws = send_id(cls, sel_shared);
        let app = send_id(ws, sel_front);
        u32::try_from(send_i32(app, sel_pid)).ok().filter(|&pid| pid != 0)
    }
}

pub(super) fn workspace_regular_pids() -> Option<Vec<u32>> {
    let _pool = AutoreleasePool::new();
    if !ensure_appkit_loaded() {
        return None;
    }
    // SAFETY: Pure read-only AppKit / Carbon process walk inside an active autorelease pool.
    unsafe {
        let spis = optional_spis();
        let (next, get_pid) = (spis.get_next_process?, spis.get_process_pid?);
        let running = objc_class("NSRunningApplication")?;
        let lookup = objc_sel("runningApplicationWithProcessIdentifier:")?;
        let find: extern "C" fn(*mut c_void, *mut c_void, i32) -> *mut c_void =
            std::mem::transmute(objc_msgSend as *const c_void);
        let policy = objc_sel("activationPolicy")?;
        let send_policy: extern "C" fn(*mut c_void, *mut c_void) -> isize =
            std::mem::transmute(objc_msgSend as *const c_void);
        let mut psn = ProcessSerialNumber::default();
        let mut pids = Vec::new();
        for _ in 0..2048 {
            if next(&mut psn) != 0 {
                break;
            }
            let mut raw = 0;
            if get_pid(&psn, &mut raw) != 0 || raw <= 0 {
                continue;
            }
            let app = find(running, lookup, raw);
            if !app.is_null() && send_policy(app, policy) == 0 {
                pids.push(raw as u32);
            }
        }
        Some(pids)
    }
}

/// Read the frontmost application's live PID directly from WindowServer (`CPSGetFrontProcess` +
/// `GetProcessPID`) first, then system-wide `AXFocusedApplication`, falling back to
/// `NSWorkspace.sharedWorkspace.frontmostApplication` only if both live IPC queries return `None`.
///
/// Crucially, `NSWorkspace.frontmostApplication` MUST NOT be queried first: in a headless helper
/// daemon without a ticking main `NSRunLoop`, AppKit caches the first observed frontmost app
/// forever and never processes `NSWorkspaceDidActivateApplicationNotification`, causing every
/// foreground input check after an app switch to see a stale PID.
#[must_use]
pub(super) fn frontmost_application_pid() -> Option<u32> {
    let spis = optional_spis();
    if let (Some(get_front), Some(get_pid)) = (spis.cps_get_front_process, spis.get_process_pid) {
        let mut psn = ProcessSerialNumber::default();
        // SAFETY: Pure read-only CoreProcessServer query into stack `ProcessSerialNumber`.
        if unsafe { get_front(&mut psn) } == 0 && (psn.high_long_of_psn != 0 || psn.low_long_of_psn != 0) {
            let mut pid: i32 = 0;
            // SAFETY: Translates the returned live PSN to its Unix PID.
            if unsafe { get_pid(&psn, &mut pid) } == 0 && pid > 0 {
                return u32::try_from(pid).ok();
            }
        }
    }
    if let Some(pid) = system_wide_pid("AXFocusedApplication") {
        return Some(pid);
    }
    workspace_frontmost_pid()
}

/// The process owning the element the whole system names under `attr`.
fn system_wide_pid(attr: &str) -> Option<u32> {
    let attr = cf_string(attr)?;
    let mut raw: CFTypeRef = ptr::null();
    let mut pid: i32 = 0;
    // SAFETY: The system-wide element and `attr` are live, and on success `raw` receives one owned AX element.
    unsafe {
        let system = CfRef::from_owned(AXUIElementCreateSystemWide())?;
        if AXUIElementCopyAttributeValue(system.as_ptr(), attr.as_ptr(), &mut raw) != K_AX_ERROR_SUCCESS {
            return None;
        }
        let found = CfRef::from_owned(raw)?;
        (AXUIElementGetPid(found.as_ptr(), &mut pid) == K_AX_ERROR_SUCCESS)
            .then(|| u32::try_from(pid).ok())
            .flatten()
            .filter(|&pid| pid != 0)
    }
}

/// Whose element has the keyboard right now.
#[must_use]
pub(super) fn focused_element_pid() -> Option<u32> {
    system_wide_pid("AXFocusedUIElement")
}

/// Read the kernel-recorded start timestamp `(sec, usec)` of `pid` to key caches safely against PID reuse.
#[must_use]
pub(super) fn process_start_time(pid: u32) -> Option<(u64, u64)> {
    let pid_i32 = c_int::try_from(pid).ok()?;
    let mut info = ProcBsdInfo { _head: [0u8; 120], pbi_start_tvsec: 0, pbi_start_tvusec: 0 };
    let size = c_int::try_from(std::mem::size_of::<ProcBsdInfo>()).ok()?;
    // SAFETY: `info` matches `struct proc_bsdinfo` (136 bytes) for `PROC_PIDTBSDINFO`.
    let rc = unsafe { proc_pidinfo(pid_i32, PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size) };
    (rc == size).then_some((info.pbi_start_tvsec, info.pbi_start_tvusec))
}

#[must_use]
pub(super) fn ax_window_id(el: AXUIElementRef) -> Option<u64> {
    let func = optional_spis().ax_get_window?;
    let mut wid: u32 = 0;
    // SAFETY: `_AXUIElementGetWindow` writes CGWindowID for a live AXUIElementRef.
    let rc = unsafe { func(el, &mut wid) };
    (rc == K_AX_ERROR_SUCCESS && wid != 0).then_some(u64::from(wid))
}

#[must_use]
pub(super) fn process_path(pid: u32) -> Option<String> {
    let pid_i32 = c_int::try_from(pid).ok()?;
    let mut buf = [0u8; 4096];
    // SAFETY: `buf` is 4096 writable bytes; `proc_pidpath` respects `buffersize`.
    let ret = unsafe { proc_pidpath(pid_i32, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if ret <= 0 {
        return None;
    }
    CStr::from_bytes_until_nul(&buf).ok().and_then(|s| s.to_str().ok()).map(ToString::to_string)
}

/// Innermost `.app` bundle root enclosing `exec_path`, unless `exec_path` runs inside a nested
/// `.xpc`/`.appex` helper bundle (in which case it is not a standalone `.app`).
#[must_use]
pub(super) fn bundle_root_from_exec(exec_path: &str) -> Option<String> {
    let idx = exec_path.rfind(".app/")?;
    let tail = &exec_path[idx + 5..];
    if tail.contains(".xpc/") || tail.contains(".appex/") {
        return None;
    }
    Some(exec_path[..idx + 4].to_string())
}

/// Every enclosing `.app`, `.appex`, and `.xpc` bundle root along `exec_path`, innermost first.
/// Checking all of them ensures both nested blocked apps/extensions (e.g. `Host.app/.../Auth.appex`)
/// and helpers nested inside blocked apps (e.g. `1Password.app/.../Helper.app`) are caught.
#[must_use]
pub(super) fn enclosing_bundle_roots(exec_path: &str) -> Vec<String> {
    let mut positions: Vec<usize> = Vec::new();
    for suffix in [".app/", ".appex/", ".xpc/"] {
        let mut offset = 0;
        while let Some(pos) = exec_path[offset..].find(suffix) {
            let end = offset + pos + suffix.len() - 1;
            positions.push(end);
            offset = end + 1;
        }
    }
    positions.sort_unstable_by(|a, b| b.cmp(a));
    positions.dedup();
    positions.into_iter().map(|end| exec_path[..end].to_string()).collect()
}

#[derive(Hash, PartialEq, Eq)]
struct BundleCacheKey {
    path: String,
    dev: u64,
    ino: u64,
    mtime: i64,
    mtime_nsec: i64,
    size: u64,
}

fn bundle_cache_key(bundle_path: &str) -> Option<BundleCacheKey> {
    use std::os::unix::fs::MetadataExt;
    let root = std::path::Path::new(bundle_path);
    let meta = std::fs::metadata(root.join("Contents/Info.plist"))
        .or_else(|_| std::fs::metadata(root.join("Info.plist")))
        .or_else(|_| std::fs::metadata(root))
        .ok()?;
    Some(BundleCacheKey {
        path: bundle_path.to_string(),
        dev: meta.dev(),
        ino: meta.ino(),
        mtime: meta.mtime(),
        mtime_nsec: meta.mtime_nsec(),
        size: meta.size(),
    })
}

#[must_use]
pub(super) fn bundle_identifier_for_path(bundle_path: &str) -> Option<String> {
    static CACHE: OnceLock<Mutex<HashMap<BundleCacheKey, String>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let key = bundle_cache_key(bundle_path);
    if let Some(ref k) = key
        && let Ok(guard) = cache.lock()
        && let Some(hit) = guard.get(k)
    {
        return Some(hit.clone());
    }
    let resolved = (|| {
        let bytes = bundle_path.as_bytes();
        let len = isize::try_from(bytes.len()).ok()?;
        // SAFETY: `bytes` is valid for `len` bytes.
        let url =
            CfRef::from_owned(unsafe { CFURLCreateFromFileSystemRepresentation(ptr::null(), bytes.as_ptr(), len, 1) })?;
        // SAFETY: `url` is a live CFURLRef.
        let bundle = CfRef::from_owned(unsafe { CFBundleCreate(ptr::null(), url.as_ptr()) })?;
        // SAFETY: `bundle` is a live CFBundleRef.
        cf_string_to_rust(unsafe { CFBundleGetIdentifier(bundle.as_ptr()) })
    })();
    if let (Some(k), Some(id)) = (key, &resolved)
        && let Ok(mut guard) = cache.lock()
    {
        if guard.len() > 256 {
            guard.clear();
        }
        guard.insert(k, id.clone());
    }
    resolved
}

/// Validated running-process code signing identity & signing identifier.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct PidCodeIdentity {
    pub signing_id: String,
    pub code_identity: String,
}

/// Resolved macOS process identity combining executable path, all enclosing `.app`/`.appex`/`.xpc`
/// bundle metadata, and live kernel code-signing identity. Shared by app inventory, attended
/// keystroke gating, and overlay hit-testing so every security gate sees the exact same identity.
pub(super) struct ProcessIdentity {
    pub exec_path_present: bool,
    pub exe_name: String,
    pub bundle_path: Option<String>,
    pub bundle_name: String,
    pub bundle_id: Option<String>,
    pub enclosing_bundles: Vec<(String, Option<String>)>,
    pub signing_id: Option<String>,
    pub code_identity: Option<String>,
}

impl ProcessIdentity {
    #[must_use]
    pub(super) fn into_app_info(self, pid: u32, active: bool, hidden: bool) -> crate::protocol::AppInfo {
        let fallback_name = if self.exe_name.is_empty() { "unknown".to_string() } else { self.exe_name };
        let app_id = self.bundle_id.or(self.signing_id).unwrap_or_else(|| fallback_name.clone());
        let name = if self.bundle_name.is_empty() { fallback_name } else { self.bundle_name };
        crate::protocol::AppInfo {
            app_id,
            name,
            pid,
            bundle_path: self.bundle_path,
            code_identity: self.code_identity,
            active,
            hidden,
        }
    }

    /// True when this process matches any blocklist rule outside `AppInfo` (unresolvable path,
    /// shadowed executable name, or nested `.app`/`.appex`/`.xpc` bundle stem/ID).
    #[must_use]
    pub(super) fn is_blocked_by_ancestry(&self) -> bool {
        if !self.exec_path_present {
            return true;
        }
        if crate::policy::blocked_app_reason(&self.exe_name).is_some()
            || crate::policy::blocked_app_reason(&self.bundle_name).is_some()
        {
            return true;
        }
        for (stem, bid) in &self.enclosing_bundles {
            if crate::policy::blocked_app_reason(stem).is_some()
                || bid.as_deref().and_then(crate::policy::blocked_app_reason).is_some()
            {
                return true;
            }
        }
        false
    }

    /// True when this process matches any app/security blocklist rule by executable name, any
    /// enclosing `.app`/`.appex`/`.xpc` bundle stem or bundle ID, signing ID, or code identity
    /// (fails closed when the executable path could not be resolved).
    #[must_use]
    pub(super) fn is_blocked(&self, pid: u32) -> bool {
        if self.is_blocked_by_ancestry() {
            return true;
        }
        let fallback_name = if self.exe_name.is_empty() { "unknown" } else { self.exe_name.as_str() };
        let app_id = self.bundle_id.as_deref().or(self.signing_id.as_deref()).unwrap_or(fallback_name);
        let name = if self.bundle_name.is_empty() { fallback_name } else { self.bundle_name.as_str() };
        let app = crate::protocol::AppInfo {
            app_id: app_id.to_string(),
            name: name.to_string(),
            pid,
            bundle_path: self.bundle_path.clone(),
            code_identity: self.code_identity.clone(),
            active: true,
            hidden: false,
        };
        crate::policy::blocked_app_info_reason(&app).is_some()
    }
}

/// Process-wide non-zero monotonic millisecond clock shared across macOS focus/tap/observer subsystems.
#[must_use]
pub(super) fn monotonic_ms() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    u64::try_from(START.get_or_init(Instant::now).elapsed().as_millis()).unwrap_or(u64::MAX - 1).saturating_add(1)
}

#[must_use]
pub(super) fn resolve_process_identity_from_exec(pid: u32, exec_path: Option<&str>) -> ProcessIdentity {
    let exe_name = exec_path
        .and_then(|p| std::path::Path::new(p).file_name())
        .and_then(|n| n.to_str())
        .unwrap_or_default()
        .to_string();
    let roots = exec_path.map(enclosing_bundle_roots).unwrap_or_default();
    let enclosing_bundles: Vec<(String, Option<String>)> = roots
        .iter()
        .map(|root| {
            let stem = std::path::Path::new(root).file_stem().and_then(|s| s.to_str()).unwrap_or_default().to_string();
            let bid = bundle_identifier_for_path(root);
            (stem, bid)
        })
        .collect();
    let bundle_path = exec_path.and_then(bundle_root_from_exec);
    let primary_root = bundle_path.as_deref().or_else(|| roots.first().map(String::as_str));
    let primary_idx = primary_root.and_then(|p| roots.iter().position(|r| r == p));
    let bundle_name = primary_idx.map(|i| enclosing_bundles[i].0.clone()).unwrap_or_default();
    let bundle_id = primary_idx.and_then(|i| enclosing_bundles[i].1.clone());
    let code_info = exec_path.and_then(|exec| pid_code_identity_with_exec(pid, exec));
    let signing_id = code_info.as_ref().filter(|c| !c.signing_id.is_empty()).map(|c| c.signing_id.clone());
    let code_identity = code_info.map(|c| c.code_identity);
    ProcessIdentity {
        exec_path_present: exec_path.is_some(),
        exe_name,
        bundle_path,
        bundle_name,
        bundle_id,
        enclosing_bundles,
        signing_id,
        code_identity,
    }
}

const PID_IDENTITY_CACHE_TTL: Duration = Duration::from_secs(2);
type PidIdentityKey = (u32, u64, u64, String);
type PidIdentityCache = Mutex<HashMap<PidIdentityKey, (Instant, PidCodeIdentity)>>;

/// Look up or compute a validated code identity keyed by `(pid, start_sec, start_usec, exec_path)`
/// with a bounded TTL so `execve()` and post-launch `CS_VALID` invalidation cannot stay cached.
///
/// Only positive `Some(identity)` results are inserted into the cache; transient `None` failures
/// (e.g. during cold app launch before `SecCodeCopyGuestWithAttributes` succeeds) are never
/// negatively cached and will be re-queried on the next call.
fn cached_pid_code_identity(
    cache: &PidIdentityCache,
    key: PidIdentityKey,
    now: Instant,
    compute: impl FnOnce() -> Option<PidCodeIdentity>,
) -> Option<PidCodeIdentity> {
    if let Ok(guard) = cache.lock()
        && let Some((at, hit)) = guard.get(&key)
        && now.saturating_duration_since(*at) < PID_IDENTITY_CACHE_TTL
    {
        return Some(hit.clone());
    }
    let computed = compute()?;
    if let Ok(mut guard) = cache.lock() {
        if guard.len() > 512 {
            guard.clear();
        }
        guard.insert(key, (now, computed.clone()));
    }
    Some(computed)
}

/// Fast PID-based dynamic code signing lookup cached briefly per `(pid, start_time, exec_path)`.
///
/// Checks live kernel `CS_VALID` dynamic status via `SecCodeCopyGuestWithAttributes` +
/// `SecCodeCopySigningInformation(kSecCSSigningInformation | kSecCSDynamicInformation)` without
/// scanning bundle disk resources, and fails closed (`None`) if invalid (without negative caching).
fn pid_code_identity_with_exec(pid: u32, exec: &str) -> Option<PidCodeIdentity> {
    static CACHE: OnceLock<PidIdentityCache> = OnceLock::new();
    let start = process_start_time(pid)?;
    let key = (pid, start.0, start.1, exec.to_string());
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    cached_pid_code_identity(cache, key, Instant::now(), || query_pid_code_identity_uncached(pid))
}

/// Strict PID-based dynamic validity check (`SecCodeCheckValidity`).
///
/// Always queries live kernel `CS_VALID` + `cdhash` first (catching `execve()` and post-launch
/// dynamic signature invalidation immediately), and caches only the expensive disk
/// `SecCodeCheckValidity` proof per `(pid, start_time, exec_path, code_identity)` — reusing the
/// same `SecCodeRef` guest on a cache miss instead of querying Security.framework twice.
#[must_use]
pub(super) fn verify_pid_code_identity(pid: u32) -> Option<PidCodeIdentity> {
    type VerifiedDiskKey = (u32, u64, u64, String, String);
    static VERIFIED_DISK_CACHE: OnceLock<Mutex<HashSet<VerifiedDiskKey>>> = OnceLock::new();
    let start = process_start_time(pid)?;
    let exec = process_path(pid)?;
    let guest = copy_guest_sec_code(pid)?;
    let live = query_guest_code_identity(&guest)?;
    let key = (pid, start.0, start.1, exec, live.code_identity.clone());
    let cache = VERIFIED_DISK_CACHE.get_or_init(|| Mutex::new(HashSet::new()));
    if cache.lock().is_ok_and(|g| g.contains(&key)) {
        return Some(live);
    }
    // SAFETY: `guest` is a live owned SecCodeRef for `pid`.
    if unsafe { SecCodeCheckValidity(guest.as_ptr(), 0, ptr::null()) } != 0 {
        return None;
    }
    if let Ok(mut guard) = cache.lock() {
        if guard.len() > 512 {
            guard.clear();
        }
        guard.insert(key);
    }
    Some(live)
}

fn copy_guest_sec_code(pid: u32) -> Option<CfRef> {
    let pid_i32 = i32::try_from(pid).ok()?;
    let pid_num = cf_number_from_i32(pid_i32)?;
    // SAFETY: Constructs a 1-entry CFDictionary `{ kSecGuestAttributePid: pid_num }` and queries the running guest code object.
    unsafe {
        let keys = [kSecGuestAttributePid];
        let vals = [pid_num.as_ptr()];
        let attrs = CfRef::from_owned(CFDictionaryCreate(
            ptr::null(),
            keys.as_ptr(),
            vals.as_ptr(),
            1,
            &raw const kCFTypeDictionaryKeyCallBacks,
            &raw const kCFTypeDictionaryValueCallBacks,
        ))?;
        let mut guest_raw: SecCodeRef = ptr::null();
        if SecCodeCopyGuestWithAttributes(ptr::null(), attrs.as_ptr(), 0, &mut guest_raw) != 0 {
            return None;
        }
        CfRef::from_owned(guest_raw)
    }
}

fn query_pid_code_identity_uncached(pid: u32) -> Option<PidCodeIdentity> {
    let guest = copy_guest_sec_code(pid)?;
    query_guest_code_identity(&guest)
}

fn query_guest_code_identity(guest: &CfRef) -> Option<PidCodeIdentity> {
    // SAFETY: Queries dynamic signing information from a live owned SecCodeRef.
    unsafe {
        let mut info_ptr: CFDictionaryRef = ptr::null();
        let flags = K_SEC_CS_SIGNING_INFORMATION | K_SEC_CS_DYNAMIC_INFORMATION;
        if SecCodeCopySigningInformation(guest.as_ptr(), flags, &mut info_ptr) != 0 {
            return None;
        }
        let info = CfRef::from_owned(info_ptr)?;
        let cs_status = cf_number_i64(CFDictionaryGetValue(info.as_ptr(), kSecCodeInfoStatus))?;
        if (cs_status & K_CS_VALID) == 0 {
            return None;
        }
        let team = cf_string_to_rust(CFDictionaryGetValue(info.as_ptr(), kSecCodeInfoTeamIdentifier))
            .unwrap_or_else(|| "apple-or-adhoc".to_string());
        let signing_id =
            cf_string_to_rust(CFDictionaryGetValue(info.as_ptr(), kSecCodeInfoIdentifier)).unwrap_or_default();
        let cdhash = cf_data_hex(CFDictionaryGetValue(info.as_ptr(), kSecCodeInfoUnique)).unwrap_or_default();
        if signing_id.is_empty() && cdhash.is_empty() {
            return None;
        }
        let code_identity = format!("{team}:{signing_id}:{cdhash}");
        Some(PidCodeIdentity { signing_id, code_identity })
    }
}

fn cf_data_hex(cf: CFTypeRef) -> Option<String> {
    if cf.is_null() {
        return None;
    }
    // SAFETY: Checks CFData type ID before creating byte slice.
    unsafe {
        if CFGetTypeID(cf) != CFDataGetTypeID() {
            return None;
        }
        let len = usize::try_from(CFDataGetLength(cf)).ok()?;
        let ptr = CFDataGetBytePtr(cf);
        if ptr.is_null() || len == 0 {
            return None;
        }
        let slice = std::slice::from_raw_parts(ptr, len.min(32));
        let mut hex = String::with_capacity(slice.len() * 2);
        for b in slice {
            hex.push_str(&format!("{b:02x}"));
        }
        Some(hex)
    }
}

/// Fast direct query for macOS Secure Event Input (`IsSecureEventInputEnabled()`), falling back
/// to `query_session_security().1` only if the Carbon symbol is unavailable.
#[must_use]
pub(super) fn is_secure_event_input_enabled() -> bool {
    if let Some(func) = optional_spis().is_secure_event_input_enabled {
        // SAFETY: `IsSecureEventInputEnabled` takes no parameters and returns a Boolean (u8).
        return unsafe { func() != 0 };
    }
    query_session_security().1
}

#[must_use]
pub(super) fn query_session_security() -> (bool, bool) {
    let mut locked = false;
    let mut secure_input = false;
    // SAFETY: CGSessionCopyCurrentDictionary returns an owned CFDictionaryRef or NULL.
    if let Some(dict) = CfRef::from_owned(unsafe { CGSessionCopyCurrentDictionary() }) {
        if let Some(is_locked) = cf_bool(cf_dict_get(dict.as_ptr(), "CGSSessionScreenIsLocked")) {
            locked = is_locked;
        }
        if let Some(sec_pid) = cf_number_i64(cf_dict_get(dict.as_ptr(), "kCGSSessionSecureInputPID"))
            && sec_pid > 0
        {
            secure_input = true;
        }
    }
    if let Some(func) = optional_spis().is_secure_event_input_enabled {
        // SAFETY: `IsSecureEventInputEnabled` takes no parameters.
        if unsafe { func() != 0 } {
            secure_input = true;
        }
    }
    (locked, secure_input)
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::collections::HashMap;
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    use super::{
        PidCodeIdentity, bundle_root_from_exec, cached_pid_code_identity, enclosing_bundle_roots,
        frontmost_application_pid, optional_spis,
    };

    #[test]
    fn code_identity_cache_never_caches_none_and_invalidates_on_exec_or_ttl() -> Result<(), &'static str> {
        let cache = Mutex::new(HashMap::new());
        let key = (4242, 1_700_000_000, 123_456, "/Applications/Notes.app/Contents/MacOS/Notes".to_string());
        let calls = Cell::new(0);
        let t0 = Instant::now();

        // Transient cold-launch failure returns None and must NOT populate the cache.
        let first = cached_pid_code_identity(&cache, key.clone(), t0, || {
            calls.set(calls.get() + 1);
            None
        });
        assert_eq!(first, None);
        assert_eq!(calls.get(), 1);
        assert!(cache.lock().map_err(|_| "cache lock")?.is_empty());

        // Second lookup for the same (pid, start_time, exec) re-queries and caches Some(id).
        let expected = PidCodeIdentity {
            signing_id: "com.example.App".to_string(),
            code_identity: "TEAM123:com.example.App:deadbeef".to_string(),
        };
        let second = cached_pid_code_identity(&cache, key.clone(), t0, || {
            calls.set(calls.get() + 1);
            Some(expected.clone())
        });
        assert_eq!(second, Some(expected.clone()));
        assert_eq!(calls.get(), 2);

        // Third lookup within TTL hits the positive cache without re-querying.
        let third = cached_pid_code_identity(&cache, key.clone(), t0 + Duration::from_millis(500), || {
            calls.set(calls.get() + 1);
            None
        });
        assert_eq!(third, Some(expected));
        assert_eq!(calls.get(), 2);

        // Past TTL or after execve() into another binary misses the cache.
        let expired = cached_pid_code_identity(&cache, key.clone(), t0 + Duration::from_secs(3), || {
            calls.set(calls.get() + 1);
            None
        });
        assert_eq!(expired, None);
        assert_eq!(calls.get(), 3);

        let exec_changed = (4242, 1_700_000_000, 123_456, "/Applications/Other.app/Contents/MacOS/Other".to_string());
        let fourth = cached_pid_code_identity(&cache, exec_changed, t0, || {
            calls.set(calls.get() + 1);
            None
        });
        assert_eq!(fourth, None);
        assert_eq!(calls.get(), 4);
        Ok(())
    }

    #[test]
    fn bundle_root_picks_innermost_app_and_collects_nested_enclosing_bundles() {
        let nested_app = "/Users/alice/foo.app/KeePassXC.app/Contents/MacOS/KeePassXC";
        assert_eq!(bundle_root_from_exec(nested_app).as_deref(), Some("/Users/alice/foo.app/KeePassXC.app"));
        assert_eq!(
            enclosing_bundle_roots(nested_app),
            vec!["/Users/alice/foo.app/KeePassXC.app".to_string(), "/Users/alice/foo.app".to_string()]
        );

        let ext = "/Applications/Host.app/Contents/PlugIns/Auth.appex/Contents/MacOS/Auth";
        assert_eq!(bundle_root_from_exec(ext), None, ".appex helper must not inherit outer .app as standalone app");
        assert_eq!(
            enclosing_bundle_roots(ext),
            vec![
                "/Applications/Host.app/Contents/PlugIns/Auth.appex".to_string(),
                "/Applications/Host.app".to_string()
            ]
        );
    }

    #[test]
    fn frontmost_pid_queries_and_cps_spis_resolve_cleanly() {
        let spis = optional_spis();
        assert!(spis.cps_get_front_process.is_some(), "CPSGetFrontProcess should resolve on macOS");
        assert!(spis.get_process_pid.is_some(), "GetProcessPID should resolve on macOS");
        // Pure read-only query; in headless SSH without a GUI session it may be None, otherwise positive PID.
        if let Some(pid) = frontmost_application_pid() {
            assert!(pid > 0);
        }
    }

    #[test]
    fn cf_string_to_rust_handles_unpaired_utf16_surrogates_lossily() -> Result<(), &'static str> {
        use std::ptr;

        use super::super::ffi::{CFTypeRef, CfRef};
        use super::cf_string_to_rust;

        #[link(name = "CoreFoundation", kind = "framework")]
        unsafe extern "C" {
            fn CFStringCreateWithCharacters(alloc: CFTypeRef, chars: *const u16, num_chars: isize) -> CFTypeRef;
        }
        // "A" + unpaired high surrogate 0xD800 + "Z"
        let units: [u16; 3] = [0x0041, 0xD800, 0x005A];
        // SAFETY: `units` is a live 3-element UTF-16 buffer.
        let cf = CfRef::from_owned(unsafe { CFStringCreateWithCharacters(ptr::null(), units.as_ptr(), 3) })
            .ok_or("CFStringCreateWithCharacters returned null")?;
        let decoded = cf_string_to_rust(cf.as_ptr()).ok_or("lossy fallback must decode unpaired surrogate")?;
        assert_eq!(decoded, "A\u{FFFD}Z");
        Ok(())
    }
}
