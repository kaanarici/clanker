//! Shared Objective-C runtime, autorelease pool and AppKit loading helpers.

#![allow(unsafe_code, reason = "isolated macOS Objective-C runtime bindings")]

use std::collections::HashMap;
use std::ffi::{CString, c_char, c_void};
use std::sync::{OnceLock, RwLock};

use super::ffi::{CGEventCreateCopy, CGEventRef, CfRef};

#[link(name = "objc", kind = "dylib")]
unsafe extern "C" {
    pub(super) fn objc_getClass(name: *const c_char) -> *mut c_void;
    pub(super) fn sel_registerName(name: *const c_char) -> *mut c_void;
    pub(super) fn objc_msgSend();
    pub(super) fn objc_autoreleasePoolPush() -> *mut c_void;
    pub(super) fn objc_autoreleasePoolPop(pool: *mut c_void);
}

/// RAII Objective-C autorelease pool guard preventing temporary ObjC objects from leaking.
pub(super) struct AutoreleasePool(*mut c_void);

impl AutoreleasePool {
    pub(super) fn new() -> Self {
        // SAFETY: Balanced with `objc_autoreleasePoolPop` on drop.
        Self(unsafe { objc_autoreleasePoolPush() })
    }
}

impl Drop for AutoreleasePool {
    fn drop(&mut self) {
        // SAFETY: Releases the pool pushed by `AutoreleasePool::new`.
        unsafe { objc_autoreleasePoolPop(self.0) };
    }
}

pub(super) fn ensure_framework_loaded(path: &str) -> bool {
    let Ok(cpath) = CString::new(path) else {
        return false;
    };
    // SAFETY: `cpath` is a valid NUL-terminated dynamic library path.
    !unsafe { libc::dlopen(cpath.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) }.is_null()
}

pub(super) fn ensure_appkit_loaded() -> bool {
    static LOADED: OnceLock<bool> = OnceLock::new();
    *LOADED.get_or_init(|| ensure_framework_loaded("/System/Library/Frameworks/AppKit.framework/AppKit"))
}

#[derive(Clone, Copy)]
struct CachedObjcPtr(*mut c_void);

// SAFETY: Resolved Objective-C `Class` and `SEL` pointers are immutable for the process lifetime.
unsafe impl Send for CachedObjcPtr {}
// SAFETY: Resolved Objective-C `Class` and `SEL` pointers are safe to share across threads.
unsafe impl Sync for CachedObjcPtr {}

pub(super) unsafe fn objc_class(name: &str) -> Option<*mut c_void> {
    static CACHE: OnceLock<RwLock<HashMap<Box<str>, CachedObjcPtr>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| RwLock::new(HashMap::new()));
    if let Ok(guard) = cache.read()
        && let Some(&cached) = guard.get(name)
    {
        return Some(cached.0);
    }
    let c = CString::new(name).ok()?;
    // SAFETY: `c` is a valid NUL-terminated class name.
    let ptr = unsafe { objc_getClass(c.as_ptr()) };
    if ptr.is_null() {
        // Never cache null: AppKit may be dlopened later.
        return None;
    }
    if let Ok(mut guard) = cache.write() {
        guard.insert(name.into(), CachedObjcPtr(ptr));
    }
    Some(ptr)
}

pub(super) unsafe fn objc_sel(name: &str) -> Option<*mut c_void> {
    static CACHE: OnceLock<RwLock<HashMap<Box<str>, CachedObjcPtr>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| RwLock::new(HashMap::new()));
    if let Ok(guard) = cache.read()
        && let Some(&cached) = guard.get(name)
    {
        return Some(cached.0);
    }
    let c = CString::new(name).ok()?;
    // SAFETY: `c` is a valid NUL-terminated selector name.
    let ptr = unsafe { sel_registerName(c.as_ptr()) };
    if ptr.is_null() {
        return None;
    }
    if let Ok(mut guard) = cache.write() {
        guard.insert(name.into(), CachedObjcPtr(ptr));
    }
    Some(ptr)
}

/// Query `NSProcessInfo.processInfo.systemUptime`, returning `0.0` if unavailable.
pub(super) unsafe fn system_uptime() -> f64 {
    // SAFETY: Standard read-only Foundation `+[NSProcessInfo processInfo]` and `-systemUptime`.
    unsafe {
        let Some(cls) = objc_class("NSProcessInfo") else {
            return 0.0;
        };
        let (Some(sel_info), Some(sel_uptime)) = (objc_sel("processInfo"), objc_sel("systemUptime")) else {
            return 0.0;
        };
        let send_id: extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
            std::mem::transmute(objc_msgSend as *const c_void);
        let send_f64: extern "C" fn(*mut c_void, *mut c_void) -> f64 =
            std::mem::transmute(objc_msgSend as *const c_void);
        let info = send_id(cls, sel_info);
        if info.is_null() { 0.0 } else { send_f64(info, sel_uptime) }
    }
}

/// Extract an owned `CGEventRef` copy from a non-null `NSEvent *` via `-[NSEvent CGEvent]`.
pub(super) unsafe fn nsevent_copy_cg(ns_ev: *mut c_void) -> Option<CfRef> {
    if ns_ev.is_null() {
        return None;
    }
    // SAFETY: Caller guarantees `ns_ev` is a live `NSEvent *` inside an active autorelease pool.
    unsafe {
        let sel_cg = objc_sel("CGEvent")?;
        let send_cg: extern "C" fn(*mut c_void, *mut c_void) -> CGEventRef =
            std::mem::transmute(objc_msgSend as *const c_void);
        let raw_cg = send_cg(ns_ev, sel_cg);
        if raw_cg.is_null() {
            return None;
        }
        CfRef::from_owned(CGEventCreateCopy(raw_cg).cast_const())
    }
}
