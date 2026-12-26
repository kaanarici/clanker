//! Hidden-window macOS correctness harness for typing (200-char string into native
//! `NSTextField` + WebKit `WKWebView`) via the driver's real `CGEvent` delivery path.
//!
//! Safety: uses `NSApplicationActivationPolicyProhibited`, `alphaValue = 0.0`, offscreen frame
//! `(-10000, -10000)`, `orderBack(nil)`, and dispatches built `CGEvent`s directly to the hidden
//! test window via `[NSWindow sendEvent:]` — never touching the user's screen, focus, or cursor.

#[allow(unsafe_code, reason = "isolated macOS AppKit/WebKit hidden test window harness")]
fn main() {
    if let Err(err) = macos_harness::run() {
        eprintln!("typing_and_click_harness FAILED: {err}");
        std::process::exit(1);
    }
}

#[allow(unsafe_code, reason = "isolated macOS AppKit/WebKit hidden test window harness")]
mod macos_harness {
    use std::ffi::{CString, c_char, c_void};
    use std::ptr;
    use std::time::{Duration, Instant};

    use computah::DeliveryMode;
    use computah::platform::macos::keyboard::deliver_text_events_for_test;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGPoint {
        x: f64,
        y: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGSize {
        width: f64,
        height: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGRect {
        origin: CGPoint,
        size: CGSize,
    }

    #[link(name = "objc", kind = "dylib")]
    unsafe extern "C" {
        fn objc_getClass(name: *const c_char) -> *mut c_void;
        fn sel_registerName(name: *const c_char) -> *mut c_void;
        fn objc_msgSend();
        fn objc_autoreleasePoolPush() -> *mut c_void;
        fn objc_autoreleasePoolPop(pool: *mut c_void);
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFStringCreateWithBytes(
            alloc: *const c_void,
            bytes: *const u8,
            num_bytes: isize,
            encoding: u32,
            is_external: u8,
        ) -> *mut c_void;
        fn CFStringGetLength(s: *const c_void) -> isize;
        fn CFStringGetBytes(
            s: *const c_void,
            range_loc: isize,
            range_len: isize,
            encoding: u32,
            loss_byte: u8,
            is_external: u8,
            buffer: *mut u8,
            max_buf_len: isize,
            used_buf_len: *mut isize,
        ) -> isize;
        fn CFRelease(cf: *const c_void);
    }

    const UTF8: u32 = 0x0800_0100;

    fn cls(name: &str) -> Result<*mut c_void, String> {
        let c = CString::new(name).map_err(|e| e.to_string())?;
        // SAFETY: `c` is a NUL-terminated Objective-C class name.
        let p = unsafe { objc_getClass(c.as_ptr()) };
        if p.is_null() { Err(format!("missing ObjC class {name}")) } else { Ok(p) }
    }

    fn sel(name: &str) -> Result<*mut c_void, String> {
        let c = CString::new(name).map_err(|e| e.to_string())?;
        // SAFETY: `c` is a NUL-terminated Objective-C selector name.
        let p = unsafe { sel_registerName(c.as_ptr()) };
        if p.is_null() { Err(format!("missing ObjC sel {name}")) } else { Ok(p) }
    }

    fn dlopen_framework(path: &str) -> Result<(), String> {
        let c = CString::new(path).map_err(|e| e.to_string())?;
        // SAFETY: Loads a system framework lazily.
        let h = unsafe { libc::dlopen(c.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) };
        if h.is_null() { Err(format!("dlopen failed for {path}")) } else { Ok(()) }
    }

    fn ns_string(s: &str) -> Result<*mut c_void, String> {
        // SAFETY: Creates an owned CFString/NSString from UTF-8 bytes.
        let raw = unsafe { CFStringCreateWithBytes(ptr::null(), s.as_ptr(), s.len() as isize, UTF8, 0) };
        if raw.is_null() { Err("CFStringCreateWithBytes failed".to_string()) } else { Ok(raw) }
    }

    fn ns_string_to_rust(ptr_str: *mut c_void) -> String {
        if ptr_str.is_null() {
            return String::new();
        }
        // SAFETY: `ptr_str` is a live NSString/CFString.
        unsafe {
            let len = CFStringGetLength(ptr_str);
            if len <= 0 {
                return String::new();
            }
            let mut needed: isize = 0;
            CFStringGetBytes(ptr_str, 0, len, UTF8, 0, 0, ptr::null_mut(), 0, &raw mut needed);
            if needed <= 0 {
                return String::new();
            }
            let mut buf = vec![0u8; needed as usize];
            let mut used: isize = 0;
            CFStringGetBytes(ptr_str, 0, len, UTF8, 0, 0, buf.as_mut_ptr(), needed, &raw mut used);
            buf.truncate(used.max(0) as usize);
            String::from_utf8_lossy(&buf).into_owned()
        }
    }

    unsafe fn msg0_ptr(obj: *mut c_void, s: *mut c_void) -> *mut c_void {
        // SAFETY: Caller ensures valid ObjC object and selector returning pointer.
        let f: extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
            unsafe { std::mem::transmute(objc_msgSend as *const c_void) };
        f(obj, s)
    }

    unsafe fn msg0_u8(obj: *mut c_void, s: *mut c_void) -> u8 {
        // SAFETY: Caller ensures valid ObjC object and selector returning BOOL.
        let f: extern "C" fn(*mut c_void, *mut c_void) -> u8 =
            unsafe { std::mem::transmute(objc_msgSend as *const c_void) };
        f(obj, s)
    }

    unsafe fn msg1_void_ptr(obj: *mut c_void, s: *mut c_void, a: *mut c_void) {
        // SAFETY: Caller ensures valid ObjC object, selector, and pointer arg.
        let f: extern "C" fn(*mut c_void, *mut c_void, *mut c_void) =
            unsafe { std::mem::transmute(objc_msgSend as *const c_void) };
        f(obj, s, a);
    }

    unsafe fn msg1_ptr_ptr(obj: *mut c_void, s: *mut c_void, a: *mut c_void) -> *mut c_void {
        // SAFETY: Caller ensures valid ObjC object, selector, and pointer arg.
        let f: extern "C" fn(*mut c_void, *mut c_void, *mut c_void) -> *mut c_void =
            unsafe { std::mem::transmute(objc_msgSend as *const c_void) };
        f(obj, s, a)
    }

    unsafe fn msg1_void_isize(obj: *mut c_void, s: *mut c_void, a: isize) {
        // SAFETY: Caller ensures valid ObjC object, selector, and integer arg.
        let f: extern "C" fn(*mut c_void, *mut c_void, isize) =
            unsafe { std::mem::transmute(objc_msgSend as *const c_void) };
        f(obj, s, a);
    }

    unsafe fn msg1_void_f64(obj: *mut c_void, s: *mut c_void, a: f64) {
        // SAFETY: Caller ensures valid ObjC object, selector, and f64 arg.
        let f: extern "C" fn(*mut c_void, *mut c_void, f64) =
            unsafe { std::mem::transmute(objc_msgSend as *const c_void) };
        f(obj, s, a);
    }

    fn pump_main_runloop(dur: Duration) -> Result<(), String> {
        let cls_rl = cls("NSRunLoop")?;
        let cls_date = cls("NSDate")?;
        let sel_main = sel("mainRunLoop")?;
        let sel_date = sel("dateWithTimeIntervalSinceNow:")?;
        let sel_run = sel("runUntilDate:")?;
        // SAFETY: Pumps NSRunLoop.mainRunLoop briefly on the main thread.
        unsafe {
            let rl = msg0_ptr(cls_rl, sel_main);
            let f_date: extern "C" fn(*mut c_void, *mut c_void, f64) -> *mut c_void =
                std::mem::transmute(objc_msgSend as *const c_void);
            let until = f_date(cls_date, sel_date, dur.as_secs_f64());
            msg1_void_ptr(rl, sel_run, until);
        }
        Ok(())
    }

    fn dispatch_cg_event_to_window(win: *mut c_void, cg: *mut c_void) -> Result<(), String> {
        let cls_ev = cls("NSEvent")?;
        let sel_from_cg = sel("eventWithCGEvent:")?;
        let sel_send = sel("sendEvent:")?;
        // SAFETY: Converts a live CGEventRef into an NSEvent and sends it directly to the hidden NSWindow.
        unsafe {
            let ns_ev = msg1_ptr_ptr(cls_ev, sel_from_cg, cg);
            if !ns_ev.is_null() {
                msg1_void_ptr(win, sel_send, ns_ev);
            }
        }
        Ok(())
    }

    pub fn run() -> Result<(), String> {
        dlopen_framework("/System/Library/Frameworks/AppKit.framework/AppKit")?;
        dlopen_framework("/System/Library/Frameworks/WebKit.framework/WebKit")?;

        // SAFETY: Standard autorelease pool on the main thread.
        let pool = unsafe { objc_autoreleasePoolPush() };
        let result = run_inner();
        // SAFETY: Releases autorelease pool.
        unsafe { objc_autoreleasePoolPop(pool) };
        result
    }

    fn run_inner() -> Result<(), String> {
        let cls_app = cls("NSApplication")?;
        let cls_win = cls("NSWindow")?;
        let cls_tf = cls("NSTextField")?;
        let cls_wv = cls("WKWebView")?;

        let sel_shared = sel("sharedApplication")?;
        let sel_policy = sel("setActivationPolicy:")?;
        let sel_alloc = sel("alloc")?;
        let sel_init_win = sel("initWithContentRect:styleMask:backing:defer:")?;
        let sel_init_frame = sel("initWithFrame:")?;
        let sel_set_alpha = sel("setAlphaValue:")?;
        let sel_content = sel("contentView")?;
        let sel_add_sub = sel("addSubview:")?;
        let sel_order_back = sel("orderBack:")?;
        let sel_make_fr = sel("makeFirstResponder:")?;
        let sel_str_val = sel("stringValue")?;
        let sel_set_str_val = sel("setStringValue:")?;
        let sel_load_html = sel("loadHTMLString:baseURL:")?;
        let sel_is_loading = sel("isLoading")?;
        let sel_title = sel("title")?;

        let win_rect =
            CGRect { origin: CGPoint { x: -10_000.0, y: -10_000.0 }, size: CGSize { width: 520.0, height: 420.0 } };
        let tf_rect = CGRect { origin: CGPoint { x: 10.0, y: 370.0 }, size: CGSize { width: 480.0, height: 30.0 } };
        let wv_rect = CGRect { origin: CGPoint { x: 10.0, y: 10.0 }, size: CGSize { width: 480.0, height: 300.0 } };

        // SAFETY: Initializes hidden offscreen AppKit NSWindow + NSTextField + WKWebView on main thread.
        let (win, tf, wv) = unsafe {
            let app = msg0_ptr(cls_app, sel_shared);
            // NSApplicationActivationPolicyProhibited = 2 (no Dock icon, no menu bar, never activates)
            msg1_void_isize(app, sel_policy, 2);

            let win_alloc = msg0_ptr(cls_win, sel_alloc);
            let f_init_win: extern "C" fn(*mut c_void, *mut c_void, CGRect, usize, usize, u8) -> *mut c_void =
                std::mem::transmute(objc_msgSend as *const c_void);
            let win = f_init_win(win_alloc, sel_init_win, win_rect, 1, 2, 0);
            msg1_void_f64(win, sel_set_alpha, 0.0);

            let f_init_frame: extern "C" fn(*mut c_void, *mut c_void, CGRect) -> *mut c_void =
                std::mem::transmute(objc_msgSend as *const c_void);
            let tf = f_init_frame(msg0_ptr(cls_tf, sel_alloc), sel_init_frame, tf_rect);
            let wv = f_init_frame(msg0_ptr(cls_wv, sel_alloc), sel_init_frame, wv_rect);

            let content = msg0_ptr(win, sel_content);
            msg1_void_ptr(content, sel_add_sub, tf);
            msg1_void_ptr(content, sel_add_sub, wv);
            msg1_void_ptr(win, sel_order_back, ptr::null_mut());
            (win, tf, wv)
        };

        // 200-character realistic payload (URL + query + punctuation + text)
        let base = "https://example.com/search?q=fast+driver+typing&page=12345&ref=safari_webkit_test_";
        let mut payload = String::new();
        while payload.len() < 200 {
            payload.push_str(base);
        }
        payload.truncate(200);
        assert_eq!(payload.chars().count(), 200);

        // 1. Native NSTextField typing via driver's CGEvent delivery path
        // SAFETY: Focuses hidden NSTextField and clears it.
        unsafe {
            let empty = ns_string("")?;
            msg1_void_ptr(tf, sel_set_str_val, empty);
            CFRelease(empty);
            let _ = msg1_ptr_ptr(win, sel_make_fr, tf);
        }
        let t_native = Instant::now();
        let native_pairs = deliver_text_events_for_test(&payload, DeliveryMode::Foreground, |down, up| {
            assert!(dispatch_cg_event_to_window(win, down).is_ok());
            assert!(dispatch_cg_event_to_window(win, up).is_ok());
        })
        .map_err(|e| format!("native typing failed: {e:?}"))?;
        let native_post_ms = t_native.elapsed().as_secs_f64() * 1000.0;
        pump_main_runloop(Duration::from_millis(10))?;
        // SAFETY: Reads NSTextField.stringValue.
        let native_got = unsafe { ns_string_to_rust(msg0_ptr(tf, sel_str_val)) };
        assert_eq!(native_got, payload, "native NSTextField text mismatch (len {} vs 200)", native_got.len());

        // 2. WebKit WKWebView <input type="text"> typing via driver's CGEvent delivery path
        let html = r#"<!doctype html><html><body>
<input id="inp" type="text" autofocus style="width:450px;height:30px" />
<script>
const el = document.getElementById("inp");
window.__inputs = 0;
el.addEventListener("input", () => {
  window.__inputs += 1;
  document.title = "CNT:" + window.__inputs + "|" + el.value;
});
el.focus();
document.title = "READY";
</script></body></html>"#;
        // SAFETY: Loads HTML into hidden WKWebView.
        unsafe {
            let ns_html = ns_string(html)?;
            let f_load: extern "C" fn(*mut c_void, *mut c_void, *mut c_void, *mut c_void) -> *mut c_void =
                std::mem::transmute(objc_msgSend as *const c_void);
            let _ = f_load(wv, sel_load_html, ns_html, ptr::null_mut());
            CFRelease(ns_html);
        }
        let load_deadline = Instant::now() + Duration::from_secs(5);
        loop {
            pump_main_runloop(Duration::from_millis(20))?;
            // SAFETY: Reads WKWebView loading state & document.title.
            let (loading, title) =
                unsafe { (msg0_u8(wv, sel_is_loading) != 0, ns_string_to_rust(msg0_ptr(wv, sel_title))) };
            if !loading && title == "READY" {
                break;
            }
            if Instant::now() >= load_deadline {
                return Err(format!("WKWebView did not finish loading (loading={loading}, title={title:?})"));
            }
        }
        // SAFETY: Focuses WKWebView in the hidden window.
        unsafe {
            let _ = msg1_ptr_ptr(win, sel_make_fr, wv);
        }
        let t_web = Instant::now();
        let web_pairs = deliver_text_events_for_test(&payload, DeliveryMode::Foreground, |down, up| {
            assert!(dispatch_cg_event_to_window(win, down).is_ok());
            assert!(dispatch_cg_event_to_window(win, up).is_ok());
        })
        .map_err(|e| format!("WebKit typing failed: {e:?}"))?;
        let web_post_ms = t_web.elapsed().as_secs_f64() * 1000.0;
        let expected_suffix = format!("|{payload}");
        let read_deadline = Instant::now() + Duration::from_secs(2);
        let web_title = loop {
            pump_main_runloop(Duration::from_millis(10))?;
            // SAFETY: Reads WKWebView.title updated by the DOM `input` event listener.
            let title = unsafe { ns_string_to_rust(msg0_ptr(wv, sel_title)) };
            if title.ends_with(&expected_suffix) || Instant::now() >= read_deadline {
                break title;
            }
        };
        let web_total_ms = t_web.elapsed().as_secs_f64() * 1000.0;
        let (cnt_part, web_got) = web_title
            .split_once('|')
            .ok_or_else(|| format!("WKWebView input event did not update title: {web_title:?}"))?;
        assert_eq!(web_got, payload, "WebKit <input> text mismatch (len {} vs 200)", web_got.len());

        eprintln!(
            "[harness] native_200c: post={native_post_ms:.2}ms pairs={native_pairs} exact=true | \
             webkit_200c: post={web_post_ms:.2}ms total={web_total_ms:.2}ms pairs={web_pairs} {cnt_part} exact=true"
        );
        assert!(
            native_pairs <= 12,
            "native typing must be batched (<=12 pairs), got {native_pairs} ({native_post_ms:.2}ms)"
        );
        assert!(web_pairs <= 12, "WebKit typing must be batched (<=12 pairs), got {web_pairs} ({web_post_ms:.2}ms)");
        Ok(())
    }
}
