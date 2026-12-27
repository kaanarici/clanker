//! Reads a window's accessibility tree: the nodes of one `observe`, each with an id that stays the same from look to look.
//!
//! Many attributes are read per call, long texts only where they show, and the whole walk has a budget of time, nodes
//! and characters. Chromium apps get their accessibility switched on for the lease and off again after it.

#![allow(unsafe_code, reason = "isolated macOS Accessibility framework FFI")]

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::driver::{DriverError, TreeRequest};
use crate::policy::{is_menu_role, is_password_node, is_sensitive_field_label, is_text_input_role, plain_label};
use crate::protocol::{Rect, RootKind, WindowInfo};
use crate::receipt::RefusalCode;
use crate::tree::{AxFlags, AxNode, AxTree, MAX_LABEL_CHARS};

use super::ax_filters::{
    CheckedState, Visited, apply_deadline_timeout, attr_array, ax_app, ax_element_pid_checked, batch_bool, batch_i64,
    batch_optional_label_checked, batch_ref, batch_string_checked, batch_subrole_checked, cf_array_to_ax_elements,
    choose_label, copy_attrs, copy_ax_checked_state, copy_ax_element_array_paged, copy_ax_ui_element, copy_batch,
    extract_batch_children, is_same, is_sharing_indicator, set_ax_attr, set_ax_true,
};
pub(super) use super::ax_filters::{
    copy_ax_bool_or_int, copy_ax_element, copy_ax_string, is_attr_settable, read_element_bounds, set_ax_timeout_secs,
};
use super::ax_security::{MENU_SHORTCUT_ATTRS, MenuKey, is_blocked_menubar_labels, select_menu_shortcut};
pub(super) use super::ax_security::{check_live_point_target, check_live_point_target_hit};
use super::capture::find_nonnegative_layer_window_by_id;
use super::cf_helpers::{
    ax_create_range, ax_value_point, ax_value_range, ax_value_size, ax_window_id, bundle_root_from_exec,
    cf_number_from_i32, cf_string, cf_string_to_rust, process_path, process_start_time,
};
use super::ffi::{
    AXUIElementCopyParameterizedAttributeValue, AXUIElementCreateSystemWide, AXUIElementGetTypeID, AXUIElementRef,
    AXUIElementSetMessagingTimeout, CFDictionaryCreate, CFGetTypeID, CFHash, CFRange, CFTypeRef, CfRef,
    K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_SUCCESS, kCFBooleanFalse, kCFBooleanTrue, kCFTypeDictionaryKeyCallBacks,
    kCFTypeDictionaryValueCallBacks,
};
use super::open_menu::open_menubar_menu;

pub const APP_MESSAGING_TIMEOUT_SECS: f32 = 0.25;

/// Set `APP_MESSAGING_TIMEOUT_SECS` (0.25 s) as the process-wide default AX messaging timeout on
/// the system-wide AX element so every element created by this process — including child elements
/// without an explicit per-element timeout — bounds blocked IPC instead of waiting macOS's 6 s default.
pub fn install_system_wide_ax_timeout() -> i32 {
    static INSTALLED: OnceLock<i32> = OnceLock::new();
    *INSTALLED.get_or_init(|| {
        // SAFETY: Creates an owned system-wide AX handle and sets the process-wide default timeout.
        let Some(sys) = CfRef::from_owned(unsafe { AXUIElementCreateSystemWide() }) else {
            return K_AX_ERROR_CANNOT_COMPLETE;
        };
        // SAFETY: `sys` is a live `AXUIElementRef`.
        unsafe { AXUIElementSetMessagingTimeout(sys.as_ptr(), APP_MESSAGING_TIMEOUT_SECS) }
    })
}

/// True when an AX call failed by waiting out most of its timeout (at least 50 ms): the app's main thread has hung.
/// An app that is still launching, or has no accessibility, fails at once instead.
pub(super) fn waited_out_timeout(error: i32, waited: Duration, timeout_secs: f32) -> bool {
    if error != K_AX_ERROR_CANNOT_COMPLETE || !timeout_secs.is_finite() || timeout_secs <= 0.0 {
        return false;
    }
    let threshold = Duration::from_secs_f32((timeout_secs * 0.8).max(0.05));
    waited >= threshold
}

/// Timed `AXUIElementRef` read on `app_el` that distinguishes a hung application (which waited out
/// the messaging timeout) from a normal missing attribute so callers fail fast instead of retrying.
fn copy_app_ax_window_checked(
    pid: u32,
    app_el: AXUIElementRef,
    attr: &str,
    deadline: Instant,
) -> Result<Option<CfRef>, DriverError> {
    let remaining = deadline.saturating_duration_since(Instant::now()).as_secs_f32();
    if remaining <= 0.001 {
        return Err(DriverError::new("observe deadline exceeded before inspecting windows"));
    }
    let timeout = (remaining * 0.25).clamp(0.001, 0.15).min(remaining);
    set_ax_timeout_secs(app_el, timeout);
    let started = Instant::now();
    match super::ax_filters::copy_ax_raw(app_el, attr) {
        // SAFETY: `val` is a live CF object.
        Ok(val) => Ok(val.filter(|val| unsafe { CFGetTypeID(val.as_ptr()) == AXUIElementGetTypeID() })),
        Err(rc) if waited_out_timeout(rc, started.elapsed(), timeout) => Err(DriverError::new(format!(
            "app_unresponsive: pid {pid} stopped answering accessibility requests (timed out after {}ms)",
            started.elapsed().as_millis()
        ))),
        Err(_) => Ok(None),
    }
}
pub const DEFAULT_WALK_DEADLINE_SECS: f64 = 1.5;
pub const WHOLE_WALK_DEADLINE_SECS: f64 = 3.0;
pub const MAX_WALK_NODES: usize = 1_500;
/// The walk stops once roles, labels and values come to about this many characters.
pub const MAX_WALK_CHARS: usize = 32_768;
pub const WHOLE_MAX_WALK_CHARS: usize = 65_536;
pub const MAX_WALK_DEPTH: usize = 48;
pub const LONG_TEXT_THRESHOLD: i64 = 4_096;
pub const MAX_WEB_PREDICATE_RESULTS: i32 = 2_500;
const MAX_PERSISTENT_IDS_PER_WINDOW: usize = 1_500;

/// The id each element of a window has had since it was first seen, so it keeps it from look to look.
pub(super) struct WindowElementIdTable {
    next_id: u32,
    by_hash: HashMap<usize, Vec<(CfRef, u32)>>,
    total_entries: usize,
}

impl Default for WindowElementIdTable {
    fn default() -> Self {
        Self { next_id: 1, by_hash: HashMap::new(), total_entries: 0 }
    }
}

impl WindowElementIdTable {
    fn id_for(&mut self, el: &CfRef, used_in_walk: &mut HashSet<u32>) -> u32 {
        // SAFETY: `el` is a live AX element.
        let bucket = self.by_hash.entry(unsafe { CFHash(el.as_ptr()) }).or_default();
        for (known, id) in bucket.iter() {
            if is_same(known.as_ptr(), el.as_ptr()) && used_in_walk.insert(*id) {
                return *id;
            }
        }
        let mut id = self.next_id;
        while id == 0 || !used_in_walk.insert(id) {
            id = id.wrapping_add(1).max(1);
        }
        self.next_id = id.wrapping_add(1).max(1);
        bucket.push((el.clone(), id));
        self.total_entries += 1;
        id
    }

    /// Once the table is large, forgets every element neither this walk nor a kept snapshot has.
    fn prune_after_walk(&mut self, live_ids: &HashSet<u32>, retained_ids: &HashSet<u32>) {
        if self.total_entries <= MAX_PERSISTENT_IDS_PER_WINDOW {
            return;
        }
        self.by_hash.retain(|_, bucket| {
            bucket.retain(|(_, id)| live_ids.contains(id) || retained_ids.contains(id));
            !bucket.is_empty()
        });
        self.total_entries = self.by_hash.values().map(Vec::len).sum();
    }
}

/// Read for every element. `AXValue` is not among them: a text can be megabytes, so its length is asked for first.
const BASE_ATTRS: &[&str] = &[
    "AXRole",        // 0
    "AXSubrole",     // 1
    "AXTitle",       // 2
    "AXDescription", // 3
    "AXEnabled",     // 4
    "AXFocused",     // 5
    "AXSelected",    // 6
    "AXChildren",    // 7
    "AXHelp",        // 8
];

/// Read only for what holds text or a value.
const TEXT_ATTRS: &[&str] = &["AXPlaceholderValue", "AXNumberOfCharacters"];

/// Read only when the whole window is asked for.
const GEOMETRY_ATTRS: &[&str] = &["AXPosition", "AXSize"];

#[derive(Clone)]
pub(super) struct RetainedElement {
    pub handle: CfRef,
    pub table_stamp: Option<u64>,
}

pub(super) fn text_stamp(value: &str) -> u64 {
    use std::hash::{BuildHasher, RandomState};
    static KEY: OnceLock<RandomState> = OnceLock::new();
    KEY.get_or_init(RandomState::new).hash_one(value)
}

pub(super) struct WalkOutcome {
    pub tree: AxTree,
    pub elements: HashMap<u32, RetainedElement>,
}

type ChromiumPidCache = Mutex<HashMap<(u32, u64, u64), bool>>;

/// Detect whether `pid` is a Chromium/Electron/CEF bundle that needs manual AX activation,
/// cached per `(pid, start_sec, start_usec)` so repeated `observe()` walks skip filesystem scans.
fn is_chromium_or_electron_pid(pid: u32) -> bool {
    static CACHE: OnceLock<ChromiumPidCache> = OnceLock::new();
    let Some((start_sec, start_usec)) = process_start_time(pid) else {
        return false;
    };
    let key = (pid, start_sec, start_usec);
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock()
        && let Some(&hit) = guard.get(&key)
    {
        return hit;
    }

    let computed = is_chromium_or_electron_pid_uncached(pid);
    if let Ok(mut guard) = cache.lock() {
        if guard.len() > 512 {
            guard.clear();
        }
        guard.insert(key, computed);
    }
    computed
}

fn is_chromium_or_electron_pid_uncached(pid: u32) -> bool {
    let Some(exec) = process_path(pid) else {
        return false;
    };
    if exec.contains("Electron") || exec.contains("Chromium") || exec.contains("Chrome") {
        return true;
    }
    let Some(bundle) = bundle_root_from_exec(&exec) else {
        return false;
    };
    let fw = Path::new(&bundle).join("Contents").join("Frameworks");
    if fw.join("Electron Framework.framework").exists()
        || fw.join("Chromium Embedded Framework.framework").exists()
        || fw.join("Google Chrome Framework.framework").exists()
    {
        return true;
    }
    std::fs::read_dir(&fw).ok().is_some_and(|entries| {
        entries.flatten().any(|entry| {
            let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
            name.ends_with(".framework")
                && (name.contains("electron") || name.contains("chromium") || name.contains("chrome"))
        })
    })
}

/// Force-enable Chromium/Electron manual accessibility attributes on `app_el` if not already set,
/// checking `is_live` before every mutation so a revoked/unleased observe never re-enables AX.
fn enable_chromium_ax_attrs(
    app_el: AXUIElementRef,
    deadline: Instant,
    is_live: &dyn Fn() -> bool,
    on_enabled: &mut dyn FnMut(&'static str),
) {
    for attr in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
        if !is_live() || !apply_deadline_timeout(app_el, deadline) {
            return;
        }
        if copy_ax_bool_or_int(app_el, attr) == Some(true) {
            continue;
        }
        if !is_live() || !apply_deadline_timeout(app_el, deadline) {
            return;
        }
        if set_ax_true(app_el, attr) == K_AX_ERROR_SUCCESS {
            on_enabled(attr);
        }
    }
}

/// Revert only the Chromium/Electron AX attributes that we actually enabled when all leases on `pid` stop.
pub(super) fn revert_chromium_ax(pid: u32, attrs: &[&'static str]) {
    let Some(app) = ax_app(pid, APP_MESSAGING_TIMEOUT_SECS) else { return };
    for attr in attrs {
        // SAFETY: `kCFBooleanFalse` is a process-lifetime constant.
        let _ = set_ax_attr(app.as_ptr(), attr, unsafe { kCFBooleanFalse });
    }
}

/// Walk the accessibility tree of the window `(pid, window_id)`, or of the menu-bar menu open over it.
pub(super) fn walk_window(
    &TreeRequest { pid, window_id, whole, .. }: &TreeRequest<'_>,
    check_open_menu: bool,
    is_live: &dyn Fn() -> bool,
    mut take_id_table: impl FnMut((u32, u64)) -> Result<WindowElementIdTable, DriverError>,
    mut retained_ids_for_window: impl FnMut((u32, u64)) -> HashSet<u32>,
    mut put_id_table: impl FnMut((u32, u64), WindowElementIdTable) -> Result<(), DriverError>,
    mut on_chromium_ax: impl FnMut(&'static str),
) -> Result<WalkOutcome, DriverError> {
    let _ = install_system_wide_ax_timeout();
    if !is_live() {
        return Err(DriverError::refused(RefusalCode::LeaseRevoked, "lease revoked before AX walk started"));
    }
    let Some(window_id) = window_id else {
        return Err(DriverError::refused(RefusalCode::SurfaceIdentityUnproven, "a look has to name its window"));
    };
    let app_el = ax_app(pid, APP_MESSAGING_TIMEOUT_SECS)
        .ok_or_else(|| DriverError::new("failed to create AX application handle"))?;

    let deadline_secs = if whole { WHOLE_WALK_DEADLINE_SECS } else { DEFAULT_WALK_DEADLINE_SECS };
    let deadline = Instant::now() + Duration::from_secs_f64(deadline_secs);

    let (win_el, window_id, prechecked_info) = select_target_window(pid, app_el.as_ptr(), window_id, deadline)?;
    if !is_live() {
        return Err(DriverError::refused(RefusalCode::LeaseRevoked, "lease revoked during window selection"));
    }
    let chromium_ax_enabled = is_chromium_or_electron_pid(pid);
    if chromium_ax_enabled {
        enable_chromium_ax_attrs(app_el.as_ptr(), deadline, is_live, &mut on_chromium_ax);
    }

    let live_info = prechecked_info.or_else(|| find_nonnegative_layer_window_by_id(pid, window_id).ok().flatten());
    let win_title = live_info
        .as_ref()
        .map(|w| w.title.clone())
        .filter(|t| !t.trim().is_empty())
        .or_else(|| {
            apply_deadline_timeout(win_el.as_ptr(), deadline)
                .then(|| copy_ax_string(win_el.as_ptr(), "AXTitle"))
                .flatten()
        })
        .unwrap_or_default();
    let bounds = live_info
        .map(|w| w.bounds)
        .or_else(|| {
            apply_deadline_timeout(win_el.as_ptr(), deadline).then(|| read_element_bounds(win_el.as_ptr())).flatten()
        })
        .unwrap_or_default();
    let open_menu = check_open_menu.then(|| open_menubar_menu(pid, app_el.as_ptr(), deadline)).flatten();
    let (root, root_kind, title) = match open_menu {
        Some((menu, title)) => (menu, RootKind::Menu, title),
        None => (win_el, RootKind::Window, win_title),
    };

    let window_root = root_kind == RootKind::Window;
    let include_menu_shortcuts = root_kind == RootKind::Menu;
    let menu_attrs = if include_menu_shortcuts { MENU_SHORTCUT_ATTRS } else { &[] };
    let geometry_attrs = if whole { GEOMETRY_ATTRS } else { &[] };
    let batch_keys = attr_array(&[BASE_ATTRS, menu_attrs, geometry_attrs].concat())
        .ok_or_else(|| DriverError::new("failed to allocate AX attribute batch array"))?;

    let table_key = (pid, window_id);
    let mut id_table = take_id_table(table_key)?;
    let mut used_ids = HashSet::with_capacity(256);

    let mut walker = AxWalker {
        app_el: app_el.as_ptr(),
        chromium_ax_enabled,
        is_live,
        on_chromium_ax: &mut on_chromium_ax,
        deadline,
        max_nodes: MAX_WALK_NODES,
        max_chars: if whole { WHOLE_MAX_WALK_CHARS } else { MAX_WALK_CHARS },
        estimated_chars: 0,
        whole,
        id_table: &mut id_table,
        used_ids: &mut used_ids,
        nodes: Vec::with_capacity(256),
        node_index_by_id: HashMap::with_capacity(256),
        elements: HashMap::with_capacity(256),
        visited: Visited::default(),
        exhausted: false,
        include_menu_shortcuts,
        menubar_top_level_only: false,
        batch_keys,
    };

    walker.visit(&root);

    // Same-PID popups, tooltips and floating panels stacked over the window are part of what the
    // user sees there; a window read that skips them hides their controls from `find`.
    if window_root {
        for overlay in same_pid_overlays(pid, app_el.as_ptr(), window_id, bounds, deadline) {
            if walker.exhausted {
                break;
            }
            walker.visit(&overlay);
        }
    }

    // Append the app's top-level native AXMenuBar (plus any currently open dropdown menu) to
    // standard window reads so all apps — including bare GTK3/Quartz/Canvas windows — expose
    // native menu items inline (~8 nodes, <1 ms when closed).
    if window_root
        && !walker.exhausted
        && walker.nodes.len() + 24 < walker.max_nodes
        && walker.estimated_chars + 512 < walker.max_chars
        && apply_deadline_timeout(app_el.as_ptr(), deadline)
        && let Some(bar) = copy_ax_ui_element(app_el.as_ptr(), "AXMenuBar")
        && ax_element_pid_checked(bar.as_ptr()) == Ok(pid)
    {
        walker.menubar_top_level_only = true;
        walker.visit(&bar);
        walker.menubar_top_level_only = false;
    }

    let AxWalker { mut nodes, elements, exhausted, .. } = walker;
    let mut focused = nodes.iter().filter(|node| node.flags.focused);
    if focused.nth(1).is_some()
        && let Some(focused_id) = apply_deadline_timeout(app_el.as_ptr(), deadline)
            .then(|| copy_ax_ui_element(app_el.as_ptr(), "AXFocusedUIElement"))
            .flatten()
            .and_then(|target| {
                elements.iter().find_map(|(&id, item)| is_same(target.as_ptr(), item.handle.as_ptr()).then_some(id))
            })
    {
        for node in &mut nodes {
            node.flags.focused = node.id == focused_id;
        }
    }
    if !is_live() {
        return Err(DriverError::refused(
            RefusalCode::LeaseRevoked,
            "lease revoked mid-observe; discarding walk results without mutating ID tables",
        ));
    }

    let retained_ids = retained_ids_for_window(table_key);
    id_table.prune_after_walk(&used_ids, &retained_ids);
    put_id_table(table_key, id_table)?;

    Ok(WalkOutcome {
        tree: AxTree {
            root_kind,
            window_id,
            title: plain_label(&title, MAX_LABEL_CHARS),
            bounds,
            nodes,
            truncated: exhausted,
        },
        elements,
    })
}

/// On-screen same-PID windows above `window_id` at a raised level (`layer > 0`) that overlap it,
/// front to back, as AX windows (sharing indicators excluded).
fn same_pid_overlays(pid: u32, app_el: AXUIElementRef, window_id: u64, bounds: Rect, deadline: Instant) -> Vec<CfRef> {
    let Ok(wid) = u32::try_from(window_id) else {
        return Vec::new();
    };
    let wanted: Vec<u64> = super::capture::query_above_window_records(wid)
        .into_iter()
        .filter(|r| r.owner_pid == pid && r.layer > 0 && r.window_id != wid && r.bounds.intersects(&bounds))
        .map(|r| u64::from(r.window_id))
        .collect();
    if wanted.is_empty() || !apply_deadline_timeout(app_el, deadline) {
        return Vec::new();
    }
    let mut found: Vec<(u64, CfRef)> = Vec::new();
    for attr in ["AXWindows", "AXChildren"] {
        for win in copy_ax_element_array_paged(app_el, attr, 64) {
            if !apply_deadline_timeout(win.as_ptr(), deadline) {
                break;
            }
            if let Some(id) = ax_window_id(win.as_ptr())
                && wanted.contains(&id)
                && !found.iter().any(|(f, _)| *f == id)
                && !is_sharing_indicator(win.as_ptr(), deadline)
            {
                found.push((id, win));
            }
        }
    }
    found.sort_by_key(|(id, _)| wanted.iter().position(|w| w == id));
    found.into_iter().map(|(_, w)| w).collect()
}

/// Locate the exact `AXWindow` handle for `(pid, window_id)` via `_AXUIElementGetWindow`.
pub(super) fn find_ax_window(pid: u32, window_id: u64) -> Option<CfRef> {
    let _ = install_system_wide_ax_timeout();
    let app = ax_app(pid, APP_MESSAGING_TIMEOUT_SECS)?;
    let deadline = Instant::now() + Duration::from_millis(500);
    select_target_window(pid, app.as_ptr(), window_id, deadline).ok().map(|(win, _, _)| win)
}

/// Return the verifiable `CGWindowID`s of any same-PID `AXSheets` attached to `(pid, window_id)`.
#[must_use]
pub(super) fn attached_sheet_window_ids(pid: u32, window_id: u64) -> Vec<u64> {
    let Some(win_el) = find_ax_window(pid, window_id) else {
        return Vec::new();
    };
    set_ax_timeout_secs(win_el.as_ptr(), 0.15);
    copy_ax_element_array_paged(win_el.as_ptr(), "AXSheets", 4)
        .into_iter()
        .filter(|s| super::ax_filters::ax_element_pid(s.as_ptr()) == Some(pid))
        .filter_map(|s| element_window_id(s.as_ptr()))
        .collect()
}

/// The app's `AXFocusedWindow` id, bounded by a short AX timeout.
pub(super) fn ax_focused_window_id(pid: u32) -> Option<u64> {
    let _ = install_system_wide_ax_timeout();
    let app = ax_app(pid, APP_MESSAGING_TIMEOUT_SECS)?;
    copy_ax_ui_element(app.as_ptr(), "AXFocusedWindow").and_then(|win| ax_window_id(win.as_ptr()))
}

type FoundWindow = (CfRef, u64, Option<WindowInfo>);

/// The `AXWindow` with id `window_id`. A window on another Space is missing from `AXWindows`; it is reached through
/// `off_space::resolve`, which proves its identity and returns its record with `off_space` set.
fn select_target_window(
    pid: u32,
    app_el: AXUIElementRef,
    window_id: u64,
    deadline: Instant,
) -> Result<FoundWindow, DriverError> {
    match select_target_window_on_space(pid, app_el, window_id, deadline) {
        Ok(found) => {
            super::off_space::remember(pid, found.1, &found.0);
            Ok(found)
        }
        Err(err) if err.refusal == Some(RefusalCode::SurfaceIdentityUnproven) => {
            super::off_space::resolve(pid, window_id).map(|(win, info)| (win, window_id, Some(info))).ok_or(err)
        }
        Err(err) => Err(err),
    }
}

/// The app's window with id `window_id`: the focused or main one if that is it, or else one from its lists.
fn window_with_id(
    pid: u32,
    app_el: AXUIElementRef,
    window_id: u64,
    deadline: Instant,
) -> Result<Option<CfRef>, DriverError> {
    let is_it =
        |win: &CfRef| apply_deadline_timeout(win.as_ptr(), deadline) && ax_window_id(win.as_ptr()) == Some(window_id);
    for attr in ["AXFocusedWindow", "AXMainWindow"] {
        if let Some(win) = copy_app_ax_window_checked(pid, app_el, attr, deadline)?.filter(is_it) {
            return Ok(Some(win));
        }
    }
    for attr in ["AXWindows", "AXChildren"] {
        if !apply_deadline_timeout(app_el, deadline) {
            break;
        }
        if let Some(win) = copy_ax_element_array_paged(app_el, attr, 64).into_iter().find(is_it) {
            return Ok(Some(win));
        }
    }
    Ok(None)
}

fn select_target_window_on_space(
    pid: u32,
    app_el: AXUIElementRef,
    window_id: u64,
    deadline: Instant,
) -> Result<FoundWindow, DriverError> {
    if let Some(win) = window_with_id(pid, app_el, window_id, deadline)? {
        return Ok((win, window_id, None));
    }
    // Chromium's menus and popovers have a window id of their own and no `AXWindow`; they hang under their host's.
    // Check this and off-space status before sleeping 60 ms so popups and off-space windows never stall.
    if let Some(host) = super::popup_host::popup_host_window(pid, window_id, deadline)
        && let Some(win) = window_with_id(pid, app_el, host, deadline)?
    {
        return Ok((win, host, find_nonnegative_layer_window_by_id(pid, host).ok().flatten()));
    }
    if find_nonnegative_layer_window_by_id(pid, window_id).is_ok_and(|info| info.is_some_and(|w| !w.on_screen))
        && super::cf_helpers::window_is_on_other_space(window_id)
    {
        return Err(DriverError::refused(
            RefusalCode::SurfaceIdentityUnproven,
            format!("window {window_id} is on another desktop or hidden and could not be reached there"),
        ));
    }
    if Instant::now() + Duration::from_millis(80) < deadline {
        std::thread::sleep(Duration::from_millis(60));
        if let Some(win) = window_with_id(pid, app_el, window_id, deadline)? {
            return Ok((win, window_id, None));
        }
        if let Some(host) = super::popup_host::popup_host_window(pid, window_id, deadline)
            && let Some(win) = window_with_id(pid, app_el, host, deadline)?
        {
            return Ok((win, host, find_nonnegative_layer_window_by_id(pid, host).ok().flatten()));
        }
    }
    Err(DriverError::refused(
        RefusalCode::WindowMoved,
        format!("requested window {window_id} is not present in accessible windows"),
    ))
}

struct AxWalker<'a> {
    app_el: AXUIElementRef,
    chromium_ax_enabled: bool,
    is_live: &'a dyn Fn() -> bool,
    on_chromium_ax: &'a mut dyn FnMut(&'static str),
    deadline: Instant,
    max_nodes: usize,
    max_chars: usize,
    estimated_chars: usize,
    whole: bool,
    id_table: &'a mut WindowElementIdTable,
    used_ids: &'a mut HashSet<u32>,
    nodes: Vec<AxNode>,
    node_index_by_id: HashMap<u32, usize>,
    elements: HashMap<u32, RetainedElement>,
    visited: Visited,
    exhausted: bool,
    include_menu_shortcuts: bool,
    menubar_top_level_only: bool,
    batch_keys: CfRef,
}

impl AxWalker<'_> {
    fn visit(&mut self, el: &CfRef) {
        self.visit_into(el, None, 0, 0, false, false, None);
    }

    fn web_area_nodes(&self, web_area: &CfRef, limit: i32) -> Vec<CfRef> {
        if self.whole {
            web_area_search_predicate(web_area.as_ptr(), limit, false, None)
        } else {
            select_web_area_nodes(web_area.as_ptr(), limit)
        }
    }

    #[allow(clippy::too_many_arguments, reason = "internal recursive AX walker state")]
    fn visit_into(
        &mut self,
        el: &CfRef,
        parent_id: Option<u32>,
        depth: usize,
        raw_depth: usize,
        parent_is_menubar: bool,
        in_web_area: bool,
        enclosing_table: Option<(u64, u8)>,
    ) {
        if !self.visited.insert(el) || depth > MAX_WALK_DEPTH || raw_depth > MAX_WALK_DEPTH * 2 {
            return;
        }
        if !(self.is_live)()
            || self.nodes.len() >= self.max_nodes
            || self.estimated_chars >= self.max_chars
            || !apply_deadline_timeout(el.as_ptr(), self.deadline)
        {
            self.exhausted = true;
            return;
        }
        let Ok(batch) = copy_batch(el.as_ptr(), &self.batch_keys) else { return };
        let (raw_role, subrole, role_unclassified, secure) = classify_batch_role_security(&batch);
        let title_res = batch_optional_label_checked(&batch, 2);
        let desc_res = batch_optional_label_checked(&batch, 3);
        let help_res = batch_optional_label_checked(&batch, 8);
        let title = title_res.as_ref().ok().and_then(|v| v.clone());
        let desc = desc_res.as_ref().ok().and_then(|v| v.clone());
        let help = help_res.as_ref().ok().and_then(|v| v.clone());
        if (parent_is_menubar && role_unclassified)
            || ((parent_is_menubar || raw_role == "AXMenuBarItem")
                && (title_res.is_err()
                    || desc_res.is_err()
                    || is_blocked_menubar_labels(title.as_deref(), desc.as_deref())))
        {
            return;
        }
        let enabled = batch_bool(&batch, 4).unwrap_or(true);
        let focused = batch_bool(&batch, 5).unwrap_or(false);
        let selected = batch_bool(&batch, 6).unwrap_or(false);
        let bounds = if self.whole {
            let first = if self.include_menu_shortcuts { 13 } else { 9 };
            batch_ref(&batch, first)
                .and_then(ax_value_point)
                .zip(batch_ref(&batch, first + 1).and_then(ax_value_size))
                .filter(|(_, s)| s.width >= 0.0 && s.height >= 0.0)
                .map(|(p, s)| Rect { x: p.x, y: p.y, width: s.width, height: s.height })
        } else {
            None
        };

        let role = match subrole.as_deref() {
            Some("AXSecureTextField") => "AXSecureTextField".to_string(),
            _ => raw_role,
        };
        let label_sensitive_target = is_text_input_role(&role) || is_value_bearing_role(&role);
        let (placeholder_res, num_chars) = if label_sensitive_target && !secure {
            match copy_attrs(el.as_ptr(), TEXT_ATTRS) {
                Ok(meta) => (batch_optional_label_checked(&meta, 0), batch_i64(&meta, 1)),
                Err(err) => (Err(err), None),
            }
        } else {
            (Ok(None), None)
        };
        let placeholder = placeholder_res.as_ref().ok().and_then(|v| v.clone());
        // Only expose `expanded` on genuinely expandable/disclosure controls so Electron/Chromium
        // `AXGroup`/`AXWebArea`/`AXStaticText` nodes stop spamming `(collapsed)` and bogus expand verbs.
        let expanded = if is_expandable_role(&role, subrole.as_deref()) {
            copy_ax_bool_or_int(el.as_ptr(), "AXExpanded")
        } else {
            None
        };
        let mut label = choose_label(title.as_deref(), desc.as_deref(), help.as_deref(), placeholder.as_deref());
        // Native macOS dialogs (e.g. Save/Open panels) often link an unlabeled input control to
        // its static text label via `AXTitleUIElement`.
        if label.is_empty()
            && !secure
            && (is_text_input_role(&role)
                || matches!(role.as_str(), "AXPopUpButton" | "AXComboBox" | "AXCheckBox" | "AXRadioButton"))
            && let Some(title_el) = copy_ax_ui_element(el.as_ptr(), "AXTitleUIElement")
            && let Some(linked) =
                copy_ax_string(title_el.as_ptr(), "AXValue").or_else(|| copy_ax_string(title_el.as_ptr(), "AXTitle"))
        {
            let cleaned = plain_label(&linked, MAX_LABEL_CHARS);
            if !cleaned.is_empty() {
                label = cleaned;
            }
        }
        let sensitive = label_sensitive_target
            && (title_res.is_err()
                || desc_res.is_err()
                || help_res.is_err()
                || placeholder_res.is_err()
                || is_sensitive_field_label(&label)
                || [title.as_deref(), desc.as_deref(), help.as_deref(), placeholder.as_deref()]
                    .into_iter()
                    .flatten()
                    .any(is_sensitive_field_label));
        // Read value lazily AFTER proving non-secure and non-sensitive so secrets/giant buffers are never pulled.
        let (value, checked) = if secure || sensitive {
            (None, None)
        } else if role == "AXCheckBox" || role == "AXRadioButton" {
            let ck = match copy_ax_checked_state(el.as_ptr()) {
                Some(CheckedState::Checked) => Some(true),
                Some(CheckedState::Unchecked) => Some(false),
                Some(CheckedState::Mixed) | None => None,
            };
            (None, ck)
        } else if let Some(total) = num_chars
            && total > LONG_TEXT_THRESHOLD
        {
            let slice = read_visible_text_range(el.as_ptr()).or_else(|| {
                (total <= 16_384 && is_value_bearing_role(&role))
                    .then(|| copy_ax_string(el.as_ptr(), "AXValue"))
                    .flatten()
            });
            (slice, None)
        } else if is_value_bearing_role(&role) {
            (copy_ax_string(el.as_ptr(), "AXValue"), None)
        } else {
            (None, None)
        };

        let settable =
            !secure && !sensitive && is_potentially_settable_role(&role) && is_attr_settable(el.as_ptr(), "AXValue");
        let scrollable = role == "AXScrollArea";
        let shortcut = if is_menu_role(&role) {
            let key = if self.include_menu_shortcuts {
                MenuKey::read(&batch, 9)
            } else {
                copy_attrs(el.as_ptr(), MENU_SHORTCUT_ATTRS).and_then(|menu| MenuKey::read(&menu, 0))
            };
            // An unreadable shortcut counts as one nobody may trigger.
            key.map_or_else(|_| Some("\u{E000}".to_string()), |key| select_menu_shortcut(&key))
        } else {
            None
        };
        // Collapse unlabeled, non-interactive structural wrappers (both inside web areas and native
        // AppKit/Electron chrome) and duplicate leaf static text so real controls and content fit
        // cleanly inside the character budget with readable nesting depth.
        let value_blank = value.as_deref().is_none_or(|v| v.trim().is_empty());
        let plain_flags = !secure
            && !sensitive
            && !focused
            && !selected
            && !settable
            && !scrollable
            && checked.is_none()
            && expanded.is_none()
            && shortcut.is_none();
        let dup_parent_static_text = in_web_area
            && role == "AXStaticText"
            && plain_flags
            && parent_id.is_some_and(|pid| {
                let text = if !label.is_empty() { label.trim() } else { value.as_deref().unwrap_or("").trim() };
                !text.is_empty()
                    && self.node_index_by_id.get(&pid).and_then(|&idx| self.nodes.get(idx)).is_some_and(|p| {
                        p.label.trim() == text || p.value.as_deref().is_some_and(|pv| pv.trim() == text)
                    })
            });
        let skippable_web_wrapper = plain_flags
            && if in_web_area {
                ((is_web_structural_role(&role) || role == "AXStaticText" || role == "AXListMarker")
                    && label.is_empty()
                    && value_blank)
                    || dup_parent_static_text
            } else {
                depth > 0
                    && matches!(role.as_str(), "AXGroup" | "AXGenericElement" | "AXSplitGroup")
                    && label.is_empty()
                    && value_blank
            };
        let is_table = matches!(role.as_str(), "AXTable" | "AXGrid");
        let own_table_stamp =
            is_table.then(|| title.as_deref().filter(|name| !name.is_empty()).map(text_stamp)).flatten();
        // Match `ax_actions::resolve`'s raw `AXParent` walk (`ancestors(...).take(8)`):
        // hop 1..=8 below a titled table inherit its stamp; any nested table (even untitled)
        // resets the enclosing stamp so an inner untitled table never inherits an outer stamp.
        let child_table = if is_table {
            own_table_stamp.map(|stamp| (stamp, 1u8))
        } else {
            enclosing_table.and_then(|(stamp, hops)| (hops < 8).then_some((stamp, hops + 1)))
        };
        if skippable_web_wrapper {
            if !dup_parent_static_text {
                for child in extract_batch_children(el.as_ptr(), &batch, &role) {
                    self.visit_into(&child, parent_id, depth, raw_depth + 1, false, in_web_area, child_table);
                    if self.exhausted {
                        break;
                    }
                }
            }
            return;
        }

        let id = self.id_table.id_for(el, self.used_ids);
        let estimated = depth * 2 + role.len() + label.len() + value.as_ref().map_or(0, String::len) + 28;
        self.estimated_chars = self.estimated_chars.saturating_add(estimated);

        let table_stamp = match role.as_str() {
            "AXTable" | "AXGrid" => own_table_stamp,
            "AXTextField" => enclosing_table.map(|(stamp, _)| stamp),
            _ => None,
        };
        self.node_index_by_id.insert(id, self.nodes.len());
        self.nodes.push(AxNode {
            id,
            parent_id,
            depth,
            role: role.clone(),
            label,
            value,
            bounds,
            flags: AxFlags { enabled, focused, selected, settable, checked, secure, sensitive, scrollable, expanded },
            shortcut,
        });
        self.elements.insert(id, RetainedElement { handle: el.clone(), table_stamp });

        let mut child_elements = if role == "AXWebArea" {
            let limit = if self.nodes.len() < self.max_nodes { MAX_WEB_PREDICATE_RESULTS } else { 0 };
            let mut found = self.web_area_nodes(el, limit);
            if found.is_empty() {
                found = extract_batch_children(el.as_ptr(), &batch, &role);
            }
            // An empty page in an app not known to be Chromium: switch its accessibility on once and look again.
            if found.is_empty() && !self.chromium_ax_enabled && (self.is_live)() {
                self.chromium_ax_enabled = true;
                enable_chromium_ax_attrs(self.app_el, self.deadline, self.is_live, self.on_chromium_ax);
                found = self.web_area_nodes(el, limit);
                if found.is_empty() {
                    found = copy_ax_element_array_paged(el.as_ptr(), "AXChildren", 64);
                }
            }
            found
        } else if self.menubar_top_level_only
            && ((role == "AXMenuBarItem" && !selected) || (role == "AXMenuItem" && depth >= 3))
        {
            Vec::new()
        } else {
            extract_batch_children(el.as_ptr(), &batch, &role)
        };
        let is_native_menubar = role == "AXMenuBar" && self.menubar_top_level_only && !in_web_area && depth == 0;
        if is_native_menubar && !child_elements.is_empty() {
            // Child 0 of every native macOS AXMenuBar is the Apple system menu; always skip it.
            child_elements.remove(0);
        }

        let child_is_menubar = is_native_menubar;
        let child_in_web = in_web_area || role == "AXWebArea";
        for child in child_elements {
            self.visit_into(&child, Some(id), depth + 1, raw_depth + 1, child_is_menubar, child_in_web, child_table);
            if self.exhausted {
                break;
            }
        }
    }
}

fn classify_batch_role_security(batch: &CfRef) -> (String, Option<String>, bool, bool) {
    let raw_role_res = batch_string_checked(batch, 0);
    let raw_role_nonblank =
        raw_role_res.as_ref().ok().and_then(|v| v.as_deref()).map(str::trim).filter(|s| !s.is_empty());
    let role_unclassified = raw_role_res.is_err() || raw_role_nonblank.is_none();
    let subrole_res = batch_subrole_checked(batch, 1, raw_role_nonblank);
    let raw_role = raw_role_nonblank.unwrap_or("AXUnknown").to_string();
    let subrole = subrole_res.as_ref().ok().and_then(|v| v.clone());
    let effective_role = match subrole.as_deref() {
        Some("AXSecureTextField") => "AXSecureTextField",
        _ => raw_role.as_str(),
    };
    let secure = role_unclassified
        || subrole_res.is_err()
        || is_password_node(effective_role, false)
        || subrole.as_deref().is_some_and(|s| is_password_node(s, false));
    (raw_role, subrole, role_unclassified, secure)
}

fn is_web_structural_role(role: &str) -> bool {
    matches!(
        role,
        "AXGroup"
            | "AXGenericElement"
            | "AXList"
            | "AXRow"
            | "AXCell"
            | "AXColumn"
            | "AXTable"
            | "AXSplitGroup"
            | "AXLayoutArea"
    )
}

fn is_expandable_role(role: &str, subrole: Option<&str>) -> bool {
    matches!(
        role,
        "AXDisclosureTriangle" | "AXOutlineRow" | "AXComboBox" | "AXPopUpButton" | "AXMenuButton" | "AXTreeItem"
    ) || subrole == Some("AXDisclosureTriangle")
}

fn is_value_bearing_role(role: &str) -> bool {
    matches!(
        role,
        "AXTextField"
            | "AXTextArea"
            | "AXSearchField"
            | "AXComboBox"
            | "AXPopUpButton"
            | "AXStaticText"
            | "AXSlider"
            | "AXScrollBar"
            | "AXProgressIndicator"
            | "AXValueIndicator"
            | "AXIncrementor"
            | "AXDateField"
    )
}

fn is_potentially_settable_role(role: &str) -> bool {
    is_value_bearing_role(role) && !matches!(role, "AXStaticText" | "AXProgressIndicator" | "AXValueIndicator")
}

/// CGWindowID of the window that contains `el` (`AXWindow`, or `el` itself when it is a window).
#[must_use]
pub(super) fn element_window_id(el: AXUIElementRef) -> Option<u64> {
    copy_ax_ui_element(el, "AXWindow").and_then(|win| ax_window_id(win.as_ptr())).or_else(|| ax_window_id(el))
}

/// Maximum full-document node count for which a normal (`whole=false`) web read returns the
/// complete `AXWebArea` instead of clipping to `AXVisibleOnly` — keeps compact Electron/web apps
/// (mail, chat, forms, settings) completely readable including buttons just below the fold while
/// preserving viewport-first scrolling on huge multi-hundred-row tables.
const COMPACT_WEB_AREA_NODE_LIMIT: usize = 400;

fn select_web_area_nodes(web_area: AXUIElementRef, limit: i32) -> Vec<CfRef> {
    let probe_limit = (COMPACT_WEB_AREA_NODE_LIMIT as i32 + 1).min(limit);
    let all = web_area_search_predicate(web_area, probe_limit, false, None);
    if !all.is_empty() && all.len() <= COMPACT_WEB_AREA_NODE_LIMIT {
        return all;
    }
    let vis = web_area_search_predicate(web_area, limit, true, None);
    if !vis.is_empty() {
        return vis;
    }
    // Off-space or headless web views may return empty for AXVisibleOnly; fetch the full `limit`
    // instead of truncating large pages to `probe_limit` (401 raw nodes).
    if limit > probe_limit && all.len() > COMPACT_WEB_AREA_NODE_LIMIT {
        let full = web_area_search_predicate(web_area, limit, false, None);
        if !full.is_empty() {
            return full;
        }
    }
    all
}

/// Enumerate web-area descendants quickly via `AXUIElementsForSearchPredicate`, optionally
/// scoping to the visible viewport (`AXVisibleOnly`) or searching the entire document (`AXSearchText`).
pub(super) fn web_area_search_predicate(
    web_area: AXUIElementRef,
    limit: i32,
    visible_only: bool,
    search_text: Option<&str>,
) -> Vec<CfRef> {
    if limit <= 0 {
        return Vec::new();
    }
    let (Some(k_search), Some(v_any), Some(k_dir), Some(v_next), Some(k_limit), Some(v_limit), Some(k_imm), Some(attr)) = (
        cf_string("AXSearchKey"),
        cf_string("AXAnyTypeSearchKey"),
        cf_string("AXDirection"),
        cf_string("AXDirectionNext"),
        cf_string("AXResultsLimit"),
        cf_number_from_i32(limit),
        cf_string("AXImmediateDescendantsOnly"),
        cf_string("AXUIElementsForSearchPredicate"),
    ) else {
        return Vec::new();
    };
    let k_vis = visible_only.then(|| cf_string("AXVisibleOnly")).flatten();
    let k_text = search_text.and_then(|_| cf_string("AXSearchText"));
    let v_text = search_text.and_then(cf_string);

    // SAFETY: All keys and values (including static CoreFoundation boolean constants) are valid live CF objects.
    let dict = CfRef::from_owned(unsafe {
        let mut keys: Vec<CFTypeRef> = vec![k_search.as_ptr(), k_dir.as_ptr(), k_limit.as_ptr(), k_imm.as_ptr()];
        let mut vals: Vec<CFTypeRef> = vec![v_any.as_ptr(), v_next.as_ptr(), v_limit.as_ptr(), kCFBooleanFalse];
        if let Some(kv) = &k_vis {
            keys.push(kv.as_ptr());
            vals.push(kCFBooleanTrue);
        }
        if let (Some(kt), Some(vt)) = (&k_text, &v_text) {
            keys.push(kt.as_ptr());
            vals.push(vt.as_ptr());
        }
        CFDictionaryCreate(
            ptr::null(),
            keys.as_ptr(),
            vals.as_ptr(),
            keys.len() as isize,
            &raw const kCFTypeDictionaryKeyCallBacks,
            &raw const kCFTypeDictionaryValueCallBacks,
        )
    });
    let Some(dict) = dict else {
        return Vec::new();
    };

    let mut out: CFTypeRef = ptr::null();
    // SAFETY: `web_area`, `attr`, and `dict` are valid live CF objects.
    let rc = unsafe { AXUIElementCopyParameterizedAttributeValue(web_area, attr.as_ptr(), dict.as_ptr(), &mut out) };
    if rc != K_AX_ERROR_SUCCESS {
        return Vec::new();
    }
    let Some(arr) = CfRef::from_owned(out) else {
        return Vec::new();
    };
    cf_array_to_ax_elements(arr.as_ptr())
}

/// Read only the visible slice of a huge text element via `AXVisibleCharacterRange` + `AXStringForRange`.
fn read_visible_text_range(el: AXUIElementRef) -> Option<String> {
    let range_ref = copy_ax_element(el, "AXVisibleCharacterRange")?;
    let mut visible = ax_value_range(range_ref.as_ptr())?;
    visible.length = visible.length.clamp(0, 2_048);
    if visible.length == 0 {
        return Some(String::new());
    }
    let clamped_param = ax_create_range(CFRange { location: visible.location.max(0), length: visible.length })?;
    let str_attr = cf_string("AXStringForRange")?;
    let mut str_out: CFTypeRef = ptr::null();
    // SAFETY: `el`, `str_attr`, and `clamped_param` are valid live CF objects.
    let rc2 = unsafe {
        AXUIElementCopyParameterizedAttributeValue(el, str_attr.as_ptr(), clamped_param.as_ptr(), &mut str_out)
    };
    if rc2 != K_AX_ERROR_SUCCESS {
        return None;
    }
    let str_ref = CfRef::from_owned(str_out)?;
    cf_string_to_rust(str_ref.as_ptr())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expandable_role_gate_suppresses_non_disclosure_nodes() {
        assert!(is_expandable_role("AXDisclosureTriangle", None));
        assert!(is_expandable_role("AXOutlineRow", None));
        assert!(is_expandable_role("AXComboBox", None));
        assert!(is_expandable_role("AXButton", Some("AXDisclosureTriangle")));
        assert!(!is_expandable_role("AXGroup", None));
        assert!(!is_expandable_role("AXWebArea", None));
        assert!(!is_expandable_role("AXStaticText", None));
        assert!(!is_expandable_role("AXRow", None));
    }

    #[test]
    fn a_large_id_table_keeps_only_what_the_walk_or_a_kept_snapshot_has() -> Result<(), &'static str> {
        let mut table = WindowElementIdTable::default();
        let mut walk = HashSet::new();
        let mut refs = Vec::new();
        let mut add = |table: &mut WindowElementIdTable, i: i32| -> Result<(), &'static str> {
            // SAFETY: Creates distinct AX application proxies for made-up PIDs without sending input.
            let el = CfRef::from_owned(unsafe { super::super::ffi::AXUIElementCreateApplication(i32::MAX - 10 - i) })
                .ok_or("AX proxy")?;
            let id = table.id_for(&el, &mut walk);
            refs.push((el, id));
            Ok(())
        };
        for i in 0..MAX_PERSISTENT_IDS_PER_WINDOW as i32 {
            add(&mut table, i)?;
        }
        table.prune_after_walk(&HashSet::new(), &HashSet::new());
        assert_eq!(table.total_entries, MAX_PERSISTENT_IDS_PER_WINDOW, "a table of ordinary size forgets nothing");

        add(&mut table, MAX_PERSISTENT_IDS_PER_WINDOW as i32)?;
        table.prune_after_walk(&HashSet::from([refs[0].1]), &HashSet::from([refs[2].1]));
        assert_eq!(table.total_entries, 2);
        let mut next = HashSet::new();
        assert_eq!(table.id_for(&refs[0].0, &mut next), refs[0].1, "seen in this walk");
        assert_eq!(table.id_for(&refs[2].0, &mut next), refs[2].1, "in a kept snapshot");
        let again = table.id_for(&refs[1].0, &mut next);
        assert!(refs.iter().all(|(_, id)| *id != again), "a forgotten element never gets an id that was in use");
        Ok(())
    }

    fn make_ax_error_sentinel(code: i32) -> Result<CfRef, &'static str> {
        use super::super::ffi::{AXValueCreate, K_AX_VALUE_AXERROR_TYPE};
        // SAFETY: `code` is a valid stack `i32` matching `kAXValueAXErrorType`.
        CfRef::from_owned(unsafe { AXValueCreate(K_AX_VALUE_AXERROR_TYPE, (&raw const code).cast()) })
            .ok_or("AXError sentinel")
    }

    fn make_role_subrole_batch(role: Result<&str, i32>, subrole: Result<&str, i32>) -> Result<CfRef, &'static str> {
        let role_ref = match role {
            Ok(s) => cf_string(s).ok_or("role cf_string")?,
            Err(code) => make_ax_error_sentinel(code)?,
        };
        let subrole_ref = match subrole {
            Ok(s) => cf_string(s).ok_or("subrole cf_string")?,
            Err(code) => make_ax_error_sentinel(code)?,
        };
        let ptrs = [role_ref.as_ptr(), subrole_ref.as_ptr()];
        super::super::cf_helpers::cf_array_from_refs(&ptrs).ok_or("batch array")
    }

    #[test]
    fn ax_button_appkit_subrole_error_is_not_marked_secure() -> Result<(), &'static str> {
        use super::super::ffi::{K_AX_ERROR_ATTRIBUTE_UNSUPPORTED, K_AX_ERROR_FAILURE, K_AX_ERROR_NOT_IMPLEMENTED};

        for code in [K_AX_ERROR_FAILURE, K_AX_ERROR_NOT_IMPLEMENTED, K_AX_ERROR_ATTRIBUTE_UNSUPPORTED] {
            let batch = make_role_subrole_batch(Ok("AXButton"), Err(code))?;
            let (raw_role, subrole, unclassified, secure) = classify_batch_role_security(&batch);
            assert_eq!(raw_role, "AXButton");
            assert_eq!(subrole, None);
            assert!(!unclassified);
            assert!(!secure, "AXButton with AXSubrole error {code} must not be marked secure");
        }
        Ok(())
    }

    #[test]
    fn text_value_unknown_and_ipc_errors_still_fail_closed_as_secure() -> Result<(), &'static str> {
        use super::super::ffi::{
            K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_FAILURE, K_AX_ERROR_INVALID_UI_ELEMENT, K_AX_ERROR_NOT_IMPLEMENTED,
        };

        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea", "AXUnknown", ""] {
            for code in [K_AX_ERROR_FAILURE, K_AX_ERROR_NOT_IMPLEMENTED] {
                let batch = make_role_subrole_batch(Ok(role), Err(code))?;
                let (_, _, _, secure) = classify_batch_role_security(&batch);
                assert!(secure, "role {role:?} with AXSubrole error {code} must fail closed as secure");
            }
        }
        let missing_role = make_role_subrole_batch(Err(K_AX_ERROR_FAILURE), Err(K_AX_ERROR_FAILURE))?;
        assert!(classify_batch_role_security(&missing_role).3);

        // IPC / invalid element errors must still fail closed even on AXButton.
        for code in [K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_INVALID_UI_ELEMENT] {
            let batch = make_role_subrole_batch(Ok("AXButton"), Err(code))?;
            assert!(classify_batch_role_security(&batch).3, "AXButton with IPC error {code} must fail closed");
        }
        Ok(())
    }

    #[test]
    fn explicit_secure_subroles_always_fail_closed_as_secure() -> Result<(), &'static str> {
        for (role, subrole) in
            [("AXTextField", "AXSecureTextField"), ("AXButton", "AXSecureTextField"), ("AXButton", "AXSecureCustom")]
        {
            let batch = make_role_subrole_batch(Ok(role), Ok(subrole))?;
            let (_, parsed_subrole, _, secure) = classify_batch_role_security(&batch);
            assert_eq!(parsed_subrole.as_deref(), Some(subrole));
            assert!(secure, "{role}/{subrole} must fail closed as secure");
        }
        Ok(())
    }

    #[test]
    fn only_a_call_that_waited_out_its_timeout_means_the_app_hung() {
        use super::super::ffi::{K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_FAILURE, K_AX_ERROR_SUCCESS};
        use super::{APP_MESSAGING_TIMEOUT_SECS, install_system_wide_ax_timeout, waited_out_timeout};

        assert_eq!(install_system_wide_ax_timeout(), K_AX_ERROR_SUCCESS);
        let hung = |error, ms, timeout| waited_out_timeout(error, Duration::from_millis(ms), timeout);
        assert!(hung(K_AX_ERROR_CANNOT_COMPLETE, 240, APP_MESSAGING_TIMEOUT_SECS));
        assert!(hung(K_AX_ERROR_CANNOT_COMPLETE, 130, 0.15));
        // An app still launching, or without accessibility, fails at once.
        assert!(!hung(K_AX_ERROR_CANNOT_COMPLETE, 19, APP_MESSAGING_TIMEOUT_SECS));
        assert!(!hung(K_AX_ERROR_CANNOT_COMPLETE, 10, 0.15));
        assert!(
            !hung(K_AX_ERROR_FAILURE, 500, APP_MESSAGING_TIMEOUT_SECS),
            "another error is not a hang, however slow"
        );
    }
}
