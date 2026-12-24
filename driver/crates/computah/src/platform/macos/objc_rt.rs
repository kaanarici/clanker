//! Shared Objective-C runtime, autorelease pool and AppKit loading helpers.

#![allow(unsafe_code, reason = "isolated macOS Objective-C runtime bindings")]

use std::collections::HashMap;
use std::ffi::{CString, c_char, c_void};
use std::sync::{OnceLock, RwLock};

use super::ffi::CGRect;

#[link(name = "objc", kind = "dylib")]
unsafe extern "C" {
    pub(super) fn objc_getClass(name: *const c_char) -> *mut c_void;
    pub(super) fn sel_registerName(name: *const c_char) -> *mut c_void;
    pub(super) fn objc_msgSend();
    pub(super) fn objc_allocateClassPair(
        superclass: *mut c_void,
        name: *const c_char,
        extra_bytes: usize,
    ) -> *mut c_void;
    pub(super) fn objc_registerClassPair(cls: *mut c_void);
    pub(super) fn class_addMethod(cls: *mut c_void, sel: *mut c_void, imp: *const c_void, types: *const c_char) -> u8;
    pub(super) fn objc_getProtocol(name: *const c_char) -> *mut c_void;
    pub(super) fn class_addProtocol(cls: *mut c_void, protocol: *mut c_void) -> u8;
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

/// Declare conformance to a runtime protocol (e.g. `NSPasteboardItemDataProvider`) on a class being built.
pub(super) unsafe fn add_protocol(cls: *mut c_void, name: &str) -> bool {
    let Ok(c) = CString::new(name) else {
        return false;
    };
    // SAFETY: `cls` is an unregistered class pair; `c` is a valid NUL-terminated protocol name.
    unsafe {
        let proto = objc_getProtocol(c.as_ptr());
        !proto.is_null() && class_addProtocol(cls, proto) != 0
    }
}

/// Send a 0-argument Objective-C message returning `CGRect`.
#[inline]
pub(super) unsafe fn msg_send_rect(obj: *mut c_void, sel: *mut c_void) -> CGRect {
    // SAFETY: `CGRect` is returned by value via `objc_msgSend` on arm64.
    let f: unsafe extern "C" fn(*mut c_void, *mut c_void) -> CGRect =
        unsafe { std::mem::transmute(objc_msgSend as *const ()) };
    // SAFETY: Caller guarantees `obj` is a valid ObjC object and `sel` returns `CGRect`.
    unsafe { f(obj, sel) }
}
