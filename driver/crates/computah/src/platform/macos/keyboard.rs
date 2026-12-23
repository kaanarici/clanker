//! macOS background & foreground keyboard injection (`CGEventKeyboardSetUnicodeString`,
//! virtual keycodes, modifier masks, target-element focus verification, and foreground guardrails).

#![allow(unsafe_code, reason = "isolated macOS CoreGraphics keyboard FFI")]

use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

use crate::protocol::{DeliveryMode, ElementSummary, NewlineMode, Rect};
use crate::receipt::{ActionEffect, ReadbackEvidence, RefusalCode, TextWant, text_readback};

use super::ax::{copy_ax_bool_or_int, copy_ax_string, is_attr_settable, set_ax_timeout_secs};
use super::ax_actions::{action_definitely_unrun, web_area};
use super::ax_security::{MenuShortcutLookup, check_live_element, find_background_menu_shortcut_item};
use super::cf_helpers::{cf_string, frontmost_application_pid, is_secure_event_input_enabled, optional_spis};
use super::fence::check_fence;
use super::ffi::{
    AXUIElementCreateApplication, AXUIElementPerformAction, AXUIElementSetAttributeValue, CGEventCreateKeyboardEvent,
    CGEventKeyboardSetUnicodeString, CGEventPostToPid, CGEventRef, CGEventSetFlags,
    CGEventSetIntegerValueField, CfRef, COMPUTAH_SYNTHETIC_EVENT_MAGIC,
    K_AX_ERROR_ACTION_UNSUPPORTED, K_AX_ERROR_ATTRIBUTE_UNSUPPORTED, K_AX_ERROR_CANNOT_COMPLETE,
    K_AX_ERROR_INVALID_UI_ELEMENT, K_AX_ERROR_SUCCESS, K_CG_EVENT_FLAG_MASK_ALTERNATE,
    K_CG_EVENT_FLAG_MASK_COMMAND, K_CG_EVENT_FLAG_MASK_CONTROL, K_CG_EVENT_FLAG_MASK_NUMERIC_PAD,
    K_CG_EVENT_FLAG_MASK_SECONDARY_FN, K_CG_EVENT_FLAG_MASK_SHIFT,
    K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, K_CG_EVENT_SOURCE_USER_DATA, K_CG_EVENT_WINDOW_ID,
};
use super::focus::{BackgroundFocusScope, MakeKeyState};
use super::input::{create_synthetic_event_source, post_single_background_click};
use super::verify::{
    ensure_background_keyboard_target, ensure_foreground_keyboard_target, recheck_keyboard_recipient,
    recheck_keyboard_recipient_element, values_format_equivalent,
};

const UNICODE_CHUNK_UNITS: usize = 20;
const FG_RECHECK_CHUNKS: usize = 4;
const BG_LIVE_CHECK_CHUNKS: usize = 4;
const BG_CHUNK_DELAY: Duration = Duration::from_millis(2);
const FG_CHUNK_DELAY: Duration = Duration::from_millis(2);
const FALLBACK_CHAR_DELAY: Duration = Duration::from_millis(2);
const NAV_SETTLE_DELAY: Duration = Duration::from_millis(30);
const AX_INSERT_MAX_BEFORE_BYTES: usize = 4_096;
const AX_INSERT_READBACK_TIMEOUT: Duration = Duration::from_millis(120);
const AX_INSERT_READBACK_POLL: Duration = Duration::from_millis(10);
const AX_INSERT_WEB_REVERT_SETTLE: Duration = Duration::from_millis(20);
const TRANSIENT_PASTE_MIN_CHARS: usize = 12;

#[cfg(test)]
thread_local! {
    static SECURE_INPUT_TEST_OVERRIDE: std::cell::Cell<Option<bool>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
pub(super) struct SecureInputTestOverride(Option<bool>);

#[cfg(test)]
impl SecureInputTestOverride {
    pub(super) fn set(active: bool) -> Self {
        let prev = SECURE_INPUT_TEST_OVERRIDE.with(|c| c.replace(Some(active)));
        Self(prev)
    }
}

#[cfg(test)]
impl Drop for SecureInputTestOverride {
    fn drop(&mut self) {
        SECURE_INPUT_TEST_OVERRIDE.with(|c| c.set(self.0));
    }
}

/// Refuse keyboard injection immediately while macOS Secure Event Input (`IsSecureEventInputEnabled`)
/// is active so we never post keystrokes while a password prompt holds the keyboard.
pub(super) fn check_secure_event_input() -> Result<(), ActionEffect> {
    #[cfg(test)]
    let active = SECURE_INPUT_TEST_OVERRIDE
        .with(std::cell::Cell::get)
        .unwrap_or_else(is_secure_event_input_enabled);
    #[cfg(not(test))]
    let active = is_secure_event_input_enabled();
    if active {
        return Err(ActionEffect::refused(
            RefusalCode::SecureInput,
            "OS Secure Event Input is active; finish the password prompt before keyboard input",
        ));
    }
    Ok(())
}

#[must_use]
pub(super) fn background_key_focus_available() -> bool {
    let spis = optional_spis();
    spis.cps_get_front_process.is_some() && spis.cps_release_key_focus.is_some()
}

/// Prepare keyboard delivery to `(pid, window_id)`. Background: enter the focus guard and run
/// `make_key` FIRST (propagating click failures), then verify the focused element. Foreground:
/// activate and verify. Either way the PID, exact window, element identity, and fail-closed secure
/// classification are re-verified after activation, immediately before posting. Hold the returned
/// focus guard for the whole delivery.
#[allow(clippy::too_many_arguments)]
pub(super) fn acquire_keyboard_target(
    pid: u32,
    window_id: u64,
    win_bounds: Rect,
    mode: DeliveryMode,
    last_self_input: &Mutex<Option<Instant>>,
    make_key: &MakeKeyState,
    target_el: Option<&CfRef>,
    what: &str,
) -> Result<Option<BackgroundFocusScope>, ActionEffect> {
    check_fence()?;
    check_secure_event_input()?;
    if mode == DeliveryMode::Foreground {
        ensure_foreground_keyboard_target(pid, window_id, target_el, Some((win_bounds, last_self_input)))?;
        return Ok(None);
    }
    if !background_key_focus_available() {
        return Err(ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            format!("this macOS build cannot preserve user keyboard focus for background {what}"),
        ));
    }
    let scope = BackgroundFocusScope::enter(pid, window_id, true)?;
    make_key.make_key_window(pid, window_id, win_bounds, true, |pt, button, count| {
        post_single_background_click(pid, window_id, win_bounds, pt, button, count, last_self_input)
    })?;
    ensure_background_keyboard_target(pid, window_id, target_el, Some((win_bounds, last_self_input)))?;
    Ok(Some(scope))
}

/// Re-verify the keyboard target right before a deferred post (e.g. after pasteboard setup).
pub(super) fn reverify_keyboard_target(
    pid: u32,
    window_id: u64,
    mode: DeliveryMode,
    target_el: Option<&CfRef>,
) -> Result<(), ActionEffect> {
    check_fence()?;
    check_secure_event_input()?;
    match mode {
        DeliveryMode::Foreground => ensure_foreground_keyboard_target(pid, window_id, target_el, None),
        DeliveryMode::Background => ensure_background_keyboard_target(pid, window_id, target_el, None),
    }
}

/// Hardware modifier bits that macOS keyboards always stamp on arrow, function, and navigation
/// keys (`kCGEventFlagMaskSecondaryFn` + `kCGEventFlagMaskNumericPad` on arrows; `SecondaryFn` on
/// F1–F12/Home/End/PageUp/PageDown/ForwardDelete). WindowServer ignores `Ctrl+Left/Right` Space
/// switches and several app navigation handlers when these bits are omitted.
#[must_use]
pub(super) const fn hardware_flags_for_keycode(keycode: u16) -> u64 {
    match keycode {
        123..=126 => K_CG_EVENT_FLAG_MASK_SECONDARY_FN | K_CG_EVENT_FLAG_MASK_NUMERIC_PAD,
        96 | 97 | 98 | 99 | 100 | 101 | 103 | 109 | 111 | 115 | 116 | 117 | 118 | 119 | 120 | 121 | 122 => {
            K_CG_EVENT_FLAG_MASK_SECONDARY_FN
        }
        _ => 0,
    }
}

/// Build a synthetic keyboard down/up pair isolated from physical HID modifier state, always
/// stamping `flags | hardware_flags_for_keycode(keycode)` unconditionally (including `0`) and
/// field 41 = self PID.
fn build_keyboard_event_pair(
    keycode: u16,
    flags: u64,
    unicode: Option<&[u16]>,
) -> Result<(CfRef, CfRef), ActionEffect> {
    let stamped_flags = flags | hardware_flags_for_keycode(keycode);
    // SAFETY: Creates keyboard CGEvents from an isolated synthetic source; all handles are `CfRef`-owned.
    unsafe {
        let src = create_synthetic_event_source()
            .ok_or_else(|| ActionEffect::refused(RefusalCode::PermissionDenied, "CGEventSourceCreate failed"))?;
        let (Some(down), Some(up)) = (
            CfRef::from_owned(CGEventCreateKeyboardEvent(src.as_mut_ptr(), keycode, 1).cast_const()),
            CfRef::from_owned(CGEventCreateKeyboardEvent(src.as_mut_ptr(), keycode, 0).cast_const()),
        ) else {
            return Err(ActionEffect::refused(RefusalCode::InvalidAction, "CGEventCreateKeyboardEvent failed"));
        };
        for ev in [&down, &up] {
            if let Some(chunk) = unicode {
                CGEventKeyboardSetUnicodeString(ev.as_mut_ptr(), chunk.len(), chunk.as_ptr());
            }
            // Always stamp flags unconditionally (including `0`) so physically held modifiers in
            // another app can never leak onto zero-modifier synthetic keystrokes.
            CGEventSetFlags(ev.as_mut_ptr(), stamped_flags);
            CGEventSetIntegerValueField(
                ev.as_mut_ptr(),
                K_CG_EVENT_SOURCE_UNIX_PROCESS_ID,
                i64::from(std::process::id()),
            );
            CGEventSetIntegerValueField(
                ev.as_mut_ptr(),
                K_CG_EVENT_SOURCE_USER_DATA,
                COMPUTAH_SYNTHETIC_EVENT_MAGIC,
            );
        }
        Ok((down, up))
    }
}

/// Post a keyboard down/up pair stamped with field 41 = self PID (and field 51 = `window_id` in
/// background mode so AppKit/GTK3 always resolves `[nsevent window]` cleanly). The fence is checked
/// before the key-down; once it is posted the matching key-up is always sent.
pub(super) fn post_key_pair(
    pid: u32,
    window_id: u64,
    mode: DeliveryMode,
    keycode: u16,
    flags: u64,
    unicode: Option<&[u16]>,
) -> Result<(), ActionEffect> {
    let Ok(pid_i32) = i32::try_from(pid) else {
        return Err(ActionEffect::refused(RefusalCode::InvalidAction, "invalid pid"));
    };
    let (down, up) = build_keyboard_event_pair(keycode, flags, unicode)?;
    check_fence()?;
    check_secure_event_input()?;
    super::foreground::record_self_input();
    let wid_i64 = i64::try_from(window_id).unwrap_or(0);
    // SAFETY: `down`/`up` are owned live CGEventRefs.
    unsafe {
        for ev in [&down, &up] {
            if mode == DeliveryMode::Background {
                CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_WINDOW_ID, wid_i64);
                CGEventPostToPid(pid_i32, ev.as_mut_ptr());
            } else {
                super::foreground::post_hid(ev);
            }
        }
    }
    if mode != DeliveryMode::Background {
        super::foreground::record_self_hid_key();
    }
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum TextSegment {
    /// Single printable ASCII character carrying its US-ANSI virtual keycode and shift flag.
    AsciiChar(char),
    /// Batched printable UTF-16 chunk (1..=20 code units, never splitting a surrogate pair).
    UnicodeChunk(Vec<u16>),
    ControlKey(u16, u64),
}

/// Map a printable ASCII character (`0x20..=0x7E`) to its US-ANSI macOS virtual keycode and
/// shift flag so GTK3/Quartz, Qt, cross-platform toolkits, and Cocoa all receive real
/// hardware keycodes alongside the Unicode string instead of hardcoded `keycode = 0` (`kVK_ANSI_A`).
fn macos_ascii_key(ch: char) -> Option<(u16, u64)> {
    let shift = K_CG_EVENT_FLAG_MASK_SHIFT;
    let mapped = match ch {
        'a' => (0, 0),
        'A' => (0, shift),
        's' => (1, 0),
        'S' => (1, shift),
        'd' => (2, 0),
        'D' => (2, shift),
        'f' => (3, 0),
        'F' => (3, shift),
        'h' => (4, 0),
        'H' => (4, shift),
        'g' => (5, 0),
        'G' => (5, shift),
        'z' => (6, 0),
        'Z' => (6, shift),
        'x' => (7, 0),
        'X' => (7, shift),
        'c' => (8, 0),
        'C' => (8, shift),
        'v' => (9, 0),
        'V' => (9, shift),
        'b' => (11, 0),
        'B' => (11, shift),
        'q' => (12, 0),
        'Q' => (12, shift),
        'w' => (13, 0),
        'W' => (13, shift),
        'e' => (14, 0),
        'E' => (14, shift),
        'r' => (15, 0),
        'R' => (15, shift),
        'y' => (16, 0),
        'Y' => (16, shift),
        't' => (17, 0),
        'T' => (17, shift),
        '1' => (18, 0),
        '!' => (18, shift),
        '2' => (19, 0),
        '@' => (19, shift),
        '3' => (20, 0),
        '#' => (20, shift),
        '4' => (21, 0),
        '$' => (21, shift),
        '6' => (22, 0),
        '^' => (22, shift),
        '5' => (23, 0),
        '%' => (23, shift),
        '=' => (24, 0),
        '+' => (24, shift),
        '9' => (25, 0),
        '(' => (25, shift),
        '7' => (26, 0),
        '&' => (26, shift),
        '-' => (27, 0),
        '_' => (27, shift),
        '8' => (28, 0),
        '*' => (28, shift),
        '0' => (29, 0),
        ')' => (29, shift),
        ']' => (30, 0),
        '}' => (30, shift),
        'o' => (31, 0),
        'O' => (31, shift),
        'u' => (32, 0),
        'U' => (32, shift),
        '[' => (33, 0),
        '{' => (33, shift),
        'i' => (34, 0),
        'I' => (34, shift),
        'p' => (35, 0),
        'P' => (35, shift),
        'l' => (37, 0),
        'L' => (37, shift),
        'j' => (38, 0),
        'J' => (38, shift),
        '\'' => (39, 0),
        '"' => (39, shift),
        'k' => (40, 0),
        'K' => (40, shift),
        ';' => (41, 0),
        ':' => (41, shift),
        '\\' => (42, 0),
        '|' => (42, shift),
        ',' => (43, 0),
        '<' => (43, shift),
        '/' => (44, 0),
        '?' => (44, shift),
        'n' => (45, 0),
        'N' => (45, shift),
        'm' => (46, 0),
        'M' => (46, shift),
        '.' => (47, 0),
        '>' => (47, shift),
        ' ' => (49, 0),
        '`' => (50, 0),
        '~' => (50, shift),
        _ => return None,
    };
    Some(mapped)
}

/// Post a single printable character (ASCII ANSI keycode + shift or UTF-16 Unicode) via `post_key_pair`.
pub(super) fn post_text_char(pid: u32, window_id: u64, mode: DeliveryMode, ch: char) -> Result<(), ActionEffect> {
    if let Some((keycode, flags)) = macos_ascii_key(ch) {
        post_key_pair(pid, window_id, mode, keycode, flags, Some(&[ch as u16]))
    } else {
        let mut buf = [0u16; 2];
        let units = ch.encode_utf16(&mut buf);
        post_key_pair(pid, window_id, mode, 0, 0, Some(units))
    }
}

/// Hidden-window test & timing hook: runs the driver's real text segmentation, pacing, and
/// `build_keyboard_event_pair` construction, delivering each `(down, up)` `CGEventRef` to `on_pair`
/// instead of posting to the global HID tap. Returns the number of key event pairs emitted.
pub fn deliver_text_events_for_test(
    text: &str,
    newline_mode: NewlineMode,
    mode: DeliveryMode,
    mut on_pair: impl FnMut(CGEventRef, CGEventRef),
) -> Result<usize, ActionEffect> {
    let segments = split_text_segments(text, newline_mode);
    let chunk_delay = if mode == DeliveryMode::Foreground { FG_CHUNK_DELAY } else { BG_CHUNK_DELAY };
    let mut pairs = 0usize;
    for (seg_idx, seg) in segments.iter().enumerate() {
        check_secure_event_input()?;
        if pairs > 0 {
            thread::sleep(chunk_delay);
        }
        let (down, up) = match seg {
            TextSegment::AsciiChar(ch) => {
                let (keycode, flags) = macos_ascii_key(*ch).unwrap_or((0, 0));
                build_keyboard_event_pair(keycode, flags, Some(&[*ch as u16]))?
            }
            TextSegment::UnicodeChunk(units) => build_keyboard_event_pair(0, 0, Some(units))?,
            TextSegment::ControlKey(keycode, flags) => build_keyboard_event_pair(*keycode, *flags, None)?,
        };
        on_pair(down.as_mut_ptr(), up.as_mut_ptr());
        pairs += 1;
        if matches!(seg, TextSegment::ControlKey(..)) && seg_idx + 1 < segments.len() {
            thread::sleep(NAV_SETTLE_DELAY);
        }
    }
    Ok(pairs)
}

/// Split typed text so `\r\n`, `\r`, `\n` become real Return (`36`) key events, `\t` becomes a
/// real Tab (`48`) key event, single-character ASCII runs carry real US-ANSI virtual keycodes +
/// shift flags, and multi-character printable runs batch up to `UNICODE_CHUNK_UNITS` (20) UTF-16
/// code units per `CGEventKeyboardSetUnicodeString` event without splitting surrogate pairs.
fn split_text_segments(text: &str, newline_mode: NewlineMode) -> Vec<TextSegment> {
    let mut out = Vec::new();
    let mut run_buf: Vec<u16> = Vec::new();
    let mut single_ascii: Option<char> = None;
    let flush = |out: &mut Vec<TextSegment>, buf: &mut Vec<u16>, single: &mut Option<char>| {
        if let Some(ch) = single.take()
            && buf.len() == 1
        {
            buf.clear();
            out.push(TextSegment::AsciiChar(ch));
            return;
        }
        *single = None;
        if !buf.is_empty() {
            out.push(TextSegment::UnicodeChunk(std::mem::take(buf)));
        }
    };
    let newline_flags = match newline_mode {
        NewlineMode::Auto | NewlineMode::Enter => 0,
        NewlineMode::ShiftEnter => K_CG_EVENT_FLAG_MASK_SHIFT,
    };
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        let control = match ch {
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    chars.next();
                }
                Some((36u16, newline_flags))
            }
            '\n' => Some((36u16, newline_flags)),
            '\t' => Some((48u16, 0)),
            _ => None,
        };
        if let Some((kc, flags)) = control {
            flush(&mut out, &mut run_buf, &mut single_ascii);
            out.push(TextSegment::ControlKey(kc, flags));
            continue;
        }
        let unit_len = ch.len_utf16();
        if run_buf.len() + unit_len > UNICODE_CHUNK_UNITS {
            flush(&mut out, &mut run_buf, &mut single_ascii);
        }
        if run_buf.is_empty() && macos_ascii_key(ch).is_some() {
            single_ascii = Some(ch);
        } else {
            single_ascii = None;
        }
        let mut tmp = [0u16; 2];
        run_buf.extend_from_slice(ch.encode_utf16(&mut tmp));
    }
    flush(&mut out, &mut run_buf, &mut single_ascii);
    out
}

#[derive(Debug, Clone, PartialEq)]
enum AxInsertOutcome {
    Confirmed(String),
    FallbackToKeys,
    KeepUncertain(ActionEffect),
}

fn classify_ax_selected_text_readback(
    text: &str,
    kept: usize,
    before: &str,
    after: Option<&str>,
    element_id: Option<u32>,
) -> AxInsertOutcome {
    let want = TextWant::Inserted { kept, text };
    let equiv = |s: &str| s != before && values_format_equivalent(text, s);
    match after {
        Some(obs) if want.holds(obs) || equiv(obs) => AxInsertOutcome::Confirmed(obs.to_string()),
        Some(obs) if obs == before => AxInsertOutcome::FallbackToKeys,
        Some(obs) => {
            let eff = match element_id {
                Some(id) => text_readback(id, &want, Some(before), Some(obs.to_string())),
                None => ActionEffect::unverifiable(format!(
                    "AXSelectedText changed field value to \"{obs}\"; inspect before retrying"
                )),
            };
            AxInsertOutcome::KeepUncertain(eff)
        }
        None => AxInsertOutcome::KeepUncertain(ActionEffect::unverifiable(
            "AXSelectedText dispatched; AXValue became unreadable so keyboard fallback was skipped to avoid double-insertion",
        )),
    }
}

/// Read `AXValue` while stripping any trailing inline autocomplete selection offered after the caret.
fn read_ax_value_without_autocomplete(el: &CfRef) -> Option<String> {
    copy_ax_string(el.as_ptr(), "AXValue").map(|v| {
        let offered = copy_ax_string(el.as_ptr(), "AXSelectedText").unwrap_or_default();
        if offered.is_empty() {
            v
        } else {
            v.strip_suffix(offered.as_str()).map_or(v.clone(), str::to_string)
        }
    })
}

/// Pre-write user-edit guard: verify `AXValue` still equals `expected_before` right before an AX
/// text write so we never overwrite text the user typed after focus/planning.
fn check_field_unchanged(expected_before: &str, live_now: Option<&str>) -> Result<(), ActionEffect> {
    match live_now {
        Some(now) if now == expected_before => Ok(()),
        Some(_) => Err(ActionEffect::refused(
            RefusalCode::UserActive,
            "field text changed before typing; refusing to overwrite user edit",
        )),
        None => Err(ActionEffect::refused(
            RefusalCode::StaleElement,
            "field value became unreadable before typing; inspect before retrying",
        )),
    }
}

/// Tier 2 (`AXValue`) eligibility: allowed ONLY when zero existing characters are preserved
/// (`kept == 0`: empty field or entire value selected) so we never perform a read-modify-write.
#[must_use]
fn can_use_ax_value_tier(text: &str, kept: usize, ax_value_settable: bool) -> bool {
    kept == 0 && ax_value_settable && !text.contains(['\r', '\n', '\t'])
}

/// Tier 3B transient-paste fallback eligibility: Foreground-only, ONLY when prior delivery proved
/// 0 characters landed (`after == before`), and only for long/Unicode/non-submit-multiline strings.
#[must_use]
fn should_fallback_to_transient_paste(
    mode: DeliveryMode,
    text: &str,
    newline_mode: NewlineMode,
    after_matches_before: bool,
) -> bool {
    mode == DeliveryMode::Foreground
        && after_matches_before
        && !text.is_empty()
        && !text.contains('\t')
        && !(text.contains(['\r', '\n']) && newline_mode == NewlineMode::Enter)
        && (text.chars().count() > TRANSIENT_PASTE_MIN_CHARS || !text.is_ascii() || text.contains(['\r', '\n']))
}

/// Attempt one verified AX text attribute write (`AXSelectedText` or `AXValue`), checking the
/// revocation fence, Secure Input, and `_unchanged` user-edit guard before writing, then polling
/// read-back every 10 ms up to 120 ms (with a 20 ms web-area revert settle on an immediate hit).
#[allow(clippy::too_many_arguments)]
fn attempt_ax_attr_insert(
    el: &CfRef,
    attr_name: &str,
    text: &str,
    before: &str,
    kept: usize,
    element_id: Option<u32>,
    last_self_input: &Mutex<Option<Instant>>,
) -> Result<Option<ActionEffect>, ActionEffect> {
    let (Some(attr), Some(cf_text)) = (cf_string(attr_name), cf_string(text)) else {
        return Ok(None);
    };
    check_fence()?;
    check_secure_event_input()?;
    check_field_unchanged(before, copy_ax_string(el.as_ptr(), "AXValue").as_deref())?;
    set_ax_timeout_secs(el.as_ptr(), 0.5);
    // SAFETY: `el`, `attr`, and `cf_text` are live verified CF objects belonging to the leased target.
    let rc = unsafe { AXUIElementSetAttributeValue(el.as_ptr(), attr.as_ptr(), cf_text.as_ptr()) };
    set_ax_timeout_secs(el.as_ptr(), 0.25);
    if rc == K_AX_ERROR_INVALID_UI_ELEMENT {
        return Err(ActionEffect::refused(
            RefusalCode::StaleElement,
            format!("target element became invalid during {attr_name} insertion (kAXErrorInvalidUIElement / AXError -25202)"),
        ));
    }
    if action_definitely_unrun(rc) {
        return Ok(None);
    }
    if rc != K_AX_ERROR_SUCCESS && rc != K_AX_ERROR_CANNOT_COMPLETE {
        // Non-success error: fall back ONLY if AXValue is provably unchanged.
        return if copy_ax_string(el.as_ptr(), "AXValue").as_deref() == Some(before) {
            Ok(None)
        } else {
            Ok(Some(ActionEffect::unverifiable(format!(
                "{attr_name} returned AXError {rc}; skipping fallback to avoid double-insertion"
            ))))
        };
    }

    let deadline = Instant::now() + AX_INSERT_READBACK_TIMEOUT;
    let mut attempt = 0u32;
    let mut observed = loop {
        let sample = read_ax_value_without_autocomplete(el);
        let outcome = classify_ax_selected_text_readback(text, kept, before, sample.as_deref(), element_id);
        if matches!(outcome, AxInsertOutcome::Confirmed(_))
            || Instant::now() >= deadline
            || check_fence().is_err()
        {
            break sample;
        }
        attempt += 1;
        thread::sleep(AX_INSERT_READBACK_POLL);
    };

    // On web areas (Safari/WebKit/Chromium), wait briefly once on an immediate hit to catch
    // React/SPA controlled inputs that revert synthetic AX writes on their next render frame.
    if attempt == 0
        && matches!(
            classify_ax_selected_text_readback(text, kept, before, observed.as_deref(), element_id),
            AxInsertOutcome::Confirmed(_)
        )
        && matches!(web_area(el.as_ptr()), Ok(Some(_)))
        && check_fence().is_ok()
    {
        thread::sleep(AX_INSERT_WEB_REVERT_SETTLE);
        observed = read_ax_value_without_autocomplete(el);
    }

    match classify_ax_selected_text_readback(text, kept, before, observed.as_deref(), element_id) {
        AxInsertOutcome::Confirmed(value) => {
            if let Ok(mut guard) = last_self_input.lock() {
                *guard = Some(Instant::now());
            }
            let eff = match element_id {
                Some(id) => ActionEffect::confirmed_one(ReadbackEvidence::ValueReadback {
                    element_id: id,
                    observed_value: value,
                    expected_value: Some(text.to_string()),
                }),
                None => ActionEffect::unverifiable(format!("text inserted via {attr_name} and verified in focused field")),
            };
            Ok(Some(eff))
        }
        AxInsertOutcome::FallbackToKeys => Ok(None),
        AxInsertOutcome::KeepUncertain(eff) => {
            if let Ok(mut guard) = last_self_input.lock() {
                *guard = Some(Instant::now());
            }
            Ok(Some(eff))
        }
    }
}

/// Chromium shows text set through accessibility without telling the page: a rich text box looks filled while the editor
/// behind it holds nothing, and replacing a selection does nothing at all. Pages hear keys, so there everything is typed.
fn drawn_by_chromium(el: &CfRef) -> bool {
    super::ax_filters::copy_ax_raw(el.as_ptr(), "ChromeAXNodeId").is_ok_and(|id| id.is_some())
}

/// Fast atomic insertion via Tier 1 (`AXSelectedText`) then Tier 2 (`AXValue` only when `kept == 0`,
/// i.e. empty or all-selected) on verified non-secure text inputs when `text` has no navigation
/// control keys (`\r`/`\n`/`\t`) and `AXValue` is readable so we prove either exact landing or a
/// definite no-op (zero risk of double-insertion).
fn try_ax_selected_text_insert(
    el: &CfRef,
    text: &str,
    mode: DeliveryMode,
    element_id: Option<u32>,
    last_self_input: &Mutex<Option<Instant>>,
) -> Result<Option<ActionEffect>, ActionEffect> {
    if text.contains(['\r', '\n', '\t']) || super::verify::element_inside_virtual_table(el) {
        return Ok(None);
    }
    check_secure_event_input()?;
    let role = check_live_element(el.as_ptr(), mode)?;
    if !crate::policy::is_text_input_role(&role) || drawn_by_chromium(el) {
        return Ok(None);
    }
    let selected_settable = is_attr_settable(el.as_ptr(), "AXSelectedText");
    let value_settable = is_attr_settable(el.as_ptr(), "AXValue");
    if !selected_settable && !value_settable {
        return Ok(None);
    }
    let Some(before) = copy_ax_string(el.as_ptr(), "AXValue") else {
        return Ok(None);
    };
    if before.len() > AX_INSERT_MAX_BEFORE_BYTES {
        return Ok(None);
    }
    let Some(kept) = kept_chars(el, Some(&before)) else {
        return Ok(None);
    };

    if selected_settable
        && let Some(effect) =
            attempt_ax_attr_insert(el, "AXSelectedText", text, &before, kept, element_id, last_self_input)?
    {
        return Ok(Some(effect));
    }

    if can_use_ax_value_tier(text, kept, value_settable)
        && let Some(effect) =
            attempt_ax_attr_insert(el, "AXValue", text, &before, kept, element_id, last_self_input)?
    {
        return Ok(Some(effect));
    }

    Ok(None)
}

fn post_ascii_chars_fallback(
    pid: u32,
    window_id: u64,
    text: &str,
    mode: DeliveryMode,
    target_el: Option<&CfRef>,
) -> Result<u32, ActionEffect> {
    let background = mode == DeliveryMode::Background;
    let mut delivered = 0u32;
    for (idx, ch) in text.chars().enumerate() {
        if idx > 0 {
            thread::sleep(FALLBACK_CHAR_DELAY);
        }
        if idx % 16 == 0 {
            if !background && frontmost_application_pid() != Some(pid) {
                return Err(ActionEffect::refused(
                    RefusalCode::CoveredTarget,
                    "frontmost application changed mid-typing; stopped to avoid typing into the wrong app",
                ));
            } else if background
                && let Some(el) = target_el
            {
                let _ = check_live_element(el.as_ptr(), mode)?;
            }
        }
        let (keycode, flags) = macos_ascii_key(ch).unwrap_or((0, 0));
        post_key_pair(pid, window_id, mode, keycode, flags, Some(&[ch as u16]))?;
        delivered = delivered.saturating_add(1);
    }
    Ok(delivered)
}

/// Deliver text via verified `AXSelectedText` insertion when supported, otherwise batched Unicode
/// `CGEvent` chunks (<= 20 UTF-16 units/event) with verified per-key ANSI fallback for non-Cocoa
/// toolkits, onto an already-acquired and verified keyboard target. Caller must hold any active
/// `BackgroundFocusScope` across the call.
#[allow(clippy::too_many_arguments)]
pub(super) fn post_unicode_text_acquired(
    pid: u32,
    window_id: u64,
    text: &str,
    newline_mode: NewlineMode,
    mode: DeliveryMode,
    last_self_input: &Mutex<Option<Instant>>,
    readback_target: Option<(&CfRef, &ElementSummary)>,
) -> ActionEffect {
    let segments = split_text_segments(text, newline_mode);
    if segments.is_empty() {
        return ActionEffect::suspected_noop("type_text received empty string");
    }
    let folded = text.contains("\r\n").then(|| text.replace("\r\n", "\n"));
    let normalized = folded.as_deref().unwrap_or(text);
    let total_units = u32::try_from(normalized.encode_utf16().count()).unwrap_or(u32::MAX);
    let target_el = readback_target.map(|(el, _)| el);
    let background = mode == DeliveryMode::Background;
    let verified_focused = match recheck_keyboard_recipient_element(pid, window_id, background, target_el) {
        Ok(el) => el,
        Err(eff) => return eff,
    };

    // Open and Save sheets show text set through accessibility but never learn of it: the file is saved under the old
    // name, or Save does nothing. Only real keys count there, and those need the foreground.
    let in_sheet = target_el
        .or(verified_focused.as_ref())
        .is_some_and(|el| super::ax_security::on_remote_sheet(el, pid, window_id));
    if in_sheet && background {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            "this dialog is drawn by another process and only takes typing in the foreground",
        );
    }

    // Tier 1: Direct atomic `AXSelectedText` insertion on verified non-secure text inputs.
    // Falls through cleanly to batched CGEvents if unsupported, unreadable, or provably a no-op.
    if let Some(ax_el) = target_el.or(verified_focused.as_ref()).filter(|_| !in_sheet) {
        match try_ax_selected_text_insert(
            ax_el,
            text,
            mode,
            readback_target.map(|(_, summary)| summary.element_id),
            last_self_input,
        ) {
            Ok(Some(effect)) => return effect,
            Ok(None) => {}
            Err(refusal) => return refusal,
        }
    }

    let before_val = readback_target.and_then(|(el, _)| copy_ax_string(el.as_ptr(), "AXValue"));
    let kept = readback_target.and_then(|(el, _)| kept_chars(el, before_val.as_deref()));

    // Tier 2: Batched Unicode CGEvent delivery (up to 20 UTF-16 code units per event).
    let chunk_delay = if background { BG_CHUNK_DELAY } else { FG_CHUNK_DELAY };
    let mut delivered: u32 = 0;
    let mut chunks_since_check: usize = 0;
    let mut stopped: Option<ActionEffect> = None;
    let mut navigated = false;
    let mut used_batched_unicode = false;
    let check_mid_stream = |force: bool, count: &mut usize| -> Result<(), ActionEffect> {
        check_secure_event_input()?;
        let interval = if background { BG_LIVE_CHECK_CHUNKS } else { FG_RECHECK_CHUNKS };
        if !force && *count < interval {
            return Ok(());
        }
        *count = 0;
        if !background {
            if frontmost_application_pid() != Some(pid) {
                return Err(ActionEffect::refused(
                    RefusalCode::CoveredTarget,
                    "frontmost application changed mid-typing; stopped to avoid typing into the wrong app",
                ));
            }
        } else if let Some(el) = target_el {
            let _ = check_live_element(el.as_ptr(), mode)?;
        }
        Ok(())
    };

    for (seg_idx, seg) in segments.iter().enumerate() {
        let result: Result<(), ActionEffect> = match seg {
            TextSegment::AsciiChar(ch) => (|| {
                check_mid_stream(false, &mut chunks_since_check)?;
                if delivered > 0 {
                    thread::sleep(chunk_delay);
                }
                let (keycode, flags) = macos_ascii_key(*ch).unwrap_or((0, 0));
                post_key_pair(pid, window_id, mode, keycode, flags, Some(&[*ch as u16]))?;
                delivered = delivered.saturating_add(1);
                chunks_since_check += 1;
                Ok(())
            })(),
            TextSegment::UnicodeChunk(units) => (|| {
                check_mid_stream(false, &mut chunks_since_check)?;
                if delivered > 0 {
                    thread::sleep(chunk_delay);
                }
                post_key_pair(pid, window_id, mode, 0, 0, Some(units))?;
                delivered = delivered.saturating_add(units.len() as u32);
                chunks_since_check += 1;
                used_batched_unicode = true;
                Ok(())
            })(),
            TextSegment::ControlKey(keycode, flags) => (|| {
                check_mid_stream(true, &mut chunks_since_check)?;
                if delivered > 0 {
                    thread::sleep(chunk_delay);
                }
                post_key_pair(pid, window_id, mode, *keycode, *flags, None)?;
                delivered = delivered.saturating_add(1);
                navigated = true;
                if seg_idx + 1 < segments.len() {
                    thread::sleep(NAV_SETTLE_DELAY);
                    recheck_keyboard_recipient(pid, window_id, background, None)?;
                }
                Ok(())
            })(),
        };
        if let Err(effect) = result {
            stopped = Some(effect);
            break;
        }
    }
    if let Ok(mut guard) = last_self_input.lock() {
        *guard = Some(Instant::now());
    }

    if delivered > 0 && delivered < total_units {
        let why = stopped.map_or_else(String::new, |e| format!(" ({e:?})"));
        return ActionEffect::partial(
            delivered,
            format!("delivered {delivered} of {total_units} UTF-16 code units{why}"),
        )
        .unwrap_or_else(|_| ActionEffect::unverifiable("partial text delivery"));
    }
    if let Some(eff) = stopped {
        return eff;
    }
    if let (Some((el, summary)), Some(kept), false) = (readback_target, kept, navigated) {
        let want = TextWant::Inserted { kept, text };
        let equiv = |s: &str| before_val.as_deref() != Some(s) && values_format_equivalent(text, s);
        let poll_readback = |budget: Duration| {
            let deadline = Instant::now() + budget;
            loop {
                let sample = read_ax_value_without_autocomplete(el);
                if sample.as_deref().is_none_or(|s| want.holds(s) || equiv(s))
                    || Instant::now() >= deadline
                    || check_fence().is_err()
                {
                    break sample;
                }
                thread::sleep(Duration::from_millis(10));
            }
        };
        let mut after = poll_readback(Duration::from_millis(400));

        // Verified fallback for non-Cocoa toolkits (e.g. GTK3/Qt) that ignore multi-char
        // `CGEventKeyboardSetUnicodeString`: ONLY when readback proves literally 0 characters
        // landed (`after == before_val`), re-send with per-char ANSI hardware keycodes once.
        if used_batched_unicode
            && before_val.is_some()
            && after == before_val
            && text.len() > 1
            && text.chars().all(|c| macos_ascii_key(c).is_some())
            && check_fence().is_ok()
        {
            match post_ascii_chars_fallback(pid, window_id, text, mode, target_el) {
                Ok(_) => {
                    if let Ok(mut guard) = last_self_input.lock() {
                        *guard = Some(Instant::now());
                    }
                    after = poll_readback(Duration::from_millis(300));
                }
                Err(eff) => return eff,
            }
        }

        if let Some(ref observed) = after
            && equiv(observed)
        {
            return ActionEffect::confirmed_one(ReadbackEvidence::ValueReadback {
                element_id: summary.element_id,
                observed_value: observed.clone(),
                expected_value: Some(text.to_string()),
            });
        }
        // Tier 3B: Foreground-only transient-paste fallback when readback proves literally 0
        // characters landed (`after == before_val`) and the payload benefits from clipboard paste
        // (long, Unicode, or non-submit multiline). Never runs if `after != before_val` or in Background.
        if before_val.is_some()
            && should_fallback_to_transient_paste(mode, text, newline_mode, after == before_val)
            && check_fence().is_ok()
        {
            let pasted = super::paste::perform_lazy_paste_acquired(
                pid,
                window_id,
                text,
                mode,
                last_self_input,
                readback_target,
            );
            if pasted.refusal_code() != Some(RefusalCode::BackgroundUnavailable) {
                return pasted;
            }
        }
        return text_readback(summary.element_id, &want, before_val.as_deref(), after);
    }
    if let Some((el, summary)) = readback_target {
        // Bounded settle poll (<= 250 ms) so asynchronous Chromium/Electron text inputs finish
        // applying all keystrokes before classifying or returning a partial read-back string.
        let settle_deadline = Instant::now() + Duration::from_millis(250);
        let mut prev_sample: Option<String> = None;
        let mut stable_ticks = 0u8;
        let expected_trimmed = text.trim_end_matches(['\r', '\n', '\t']);
        let min_len = before_val.as_ref().map_or(0, String::len) + text.len();
        let landed = |value: &str| value.len() >= min_len && value.contains(text);
        let equiv = |value: &str| before_val.as_deref() != Some(value) && values_format_equivalent(expected_trimmed, value);
        let after_val = loop {
            let sample = copy_ax_string(el.as_ptr(), "AXValue");
            stable_ticks = if sample.is_some() && sample == prev_sample { stable_ticks.saturating_add(1) } else { 0 };
            if sample.as_deref().is_some_and(|s| landed(s) || equiv(s))
                || (stable_ticks >= 2 && sample != before_val)
                || Instant::now() >= settle_deadline
                || check_fence().is_err()
            {
                break sample;
            }
            prev_sample = sample;
            thread::sleep(Duration::from_millis(12));
        };
        return match after_val {
            Some(after) if before_val.as_ref() == Some(&after) && !navigated => {
                ActionEffect::suspected_noop("AXValue did not change after typing")
            }
            Some(after) if before_val.as_ref().map_or(after == text, |_| landed(&after)) || equiv(&after) => {
                ActionEffect::confirmed_one(ReadbackEvidence::ValueReadback {
                    element_id: summary.element_id,
                    observed_value: after,
                    expected_value: Some(text.to_string()),
                })
            }
            Some(after) => ActionEffect::unverifiable(format!(
                "sent {delivered} UTF-16 code units; read-back value was \"{after}\""
            )),
            None => ActionEffect::unverifiable("keys sent; verify the text in a screenshot"),
        };
    }
    ActionEffect::unverifiable("keys sent; verify the text in a screenshot")
}

/// How many characters of the field's `value` typing at the caret keeps: all but its selection.
pub(super) fn kept_chars(el: &CfRef, value: Option<&str>) -> Option<usize> {
    let selected = copy_ax_string(el.as_ptr(), "AXSelectedText").map_or(0, |s| s.chars().count());
    Some(value?.chars().count().saturating_sub(selected))
}

#[allow(clippy::too_many_arguments)]
pub(super) fn post_unicode_text(
    pid: u32,
    window_id: u64,
    win_bounds: Rect,
    text: &str,
    newline_mode: NewlineMode,
    mode: DeliveryMode,
    last_self_input: &Mutex<Option<Instant>>,
    make_key: &MakeKeyState,
    readback_target: Option<(&CfRef, &ElementSummary)>,
) -> ActionEffect {
    if text.is_empty() {
        return ActionEffect::suspected_noop("type_text received empty string");
    }
    let target_el = readback_target.map(|(el, _)| el);
    let _target =
        match acquire_keyboard_target(pid, window_id, win_bounds, mode, last_self_input, make_key, target_el, "typing")
        {
            Ok(t) => t,
            Err(eff) => return eff,
        };
    post_unicode_text_acquired(pid, window_id, text, newline_mode, mode, last_self_input, readback_target)
}

#[allow(clippy::too_many_arguments)]
pub(super) fn post_key_chord(
    pid: u32,
    window_id: u64,
    win_bounds: Rect,
    normalized: &str,
    mode: DeliveryMode,
    last_self_input: &Mutex<Option<Instant>>,
    make_key: &MakeKeyState,
    target_el: Option<&CfRef>,
) -> ActionEffect {
    let parts: Vec<&str> = normalized.split('+').collect();
    let Some((key, mods)) = parts.split_last() else {
        return ActionEffect::refused(RefusalCode::InvalidAction, "empty key chord");
    };
    let Some(keycode) = macos_virtual_keycode(key) else {
        return ActionEffect::refused(RefusalCode::InvalidAction, format!("no macOS virtual keycode for \"{key}\""));
    };
    let mod_strings: Vec<String> = mods.iter().map(|s| (*s).to_string()).collect();
    let flags = modifiers_to_cg_flags(&mod_strings);
    let unicode_unit = chord_unicode_unit(key, flags);
    let unicode_slice = unicode_unit.as_ref().map(std::slice::from_ref);
    // Refuse before background activation or posting. The host can then take its
    // normal foreground lease if allowed. AX focus here belongs to the target app.
    if mode == DeliveryMode::Background
        && target_el.is_none()
        && crate::policy::attended()
        && (super::verify::focused_parent_owns_sheet(pid, window_id)
            // In an Open or Save sheet the app's menu passes shortcuts on; Return, Escape and the rest are lost.
            || (flags & K_CG_EVENT_FLAG_MASK_COMMAND == 0 && super::verify::focus_is_on_remote_sheet(pid, window_id)))
    {
        return ActionEffect::refused(RefusalCode::BackgroundUnavailable, "attached sheet needs foreground keys");
    }
    let _target = match acquire_keyboard_target(
        pid,
        window_id,
        win_bounds,
        mode,
        last_self_input,
        make_key,
        target_el,
        "key chords",
    ) {
        Ok(t) => t,
        Err(eff)
            if target_el.is_some()
                && chord_allows_window_level_fallback(key, flags)
                && matches!(eff.refusal_code(), Some(RefusalCode::CoveredTarget | RefusalCode::StaleElement)) =>
        {
            match acquire_keyboard_target(pid, window_id, win_bounds, mode, last_self_input, make_key, None, "key chords")
            {
                Ok(t) => t,
                Err(fallback_eff) => return fallback_eff,
            }
        }
        Err(eff) => return eff,
    };
    if mode == DeliveryMode::Background
        && should_try_background_menu_shortcut(normalized, flags)
        && let Some(effect) = try_dispatch_background_menu_shortcut(pid, normalized, mode, last_self_input)
    {
        return effect;
    }
    if mode == DeliveryMode::Background && app_is_hidden(pid) {
        return ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            format!(
                "app is hidden, so background key chord \"{normalized}\" would be dropped; show the app's \
                 window or call foreground() first"
            ),
        );
    }
    if let Err(eff) = post_key_pair(pid, window_id, mode, keycode, flags, unicode_slice) {
        return eff;
    }
    let has_shortcut_mod =
        (flags & (K_CG_EVENT_FLAG_MASK_COMMAND | K_CG_EVENT_FLAG_MASK_CONTROL | K_CG_EVENT_FLAG_MASK_ALTERNATE)) != 0;
    if mode == DeliveryMode::Background && has_shortcut_mod && check_fence().is_ok() {
        // Keep the background focus guard alive briefly so async run loops (AppKit, VCL, GTK3)
        // dispatch Cmd/Ctrl/Alt shortcuts before `BackgroundFocusScope::drop` releases key focus.
        thread::sleep(Duration::from_millis(15));
    }
    if let Ok(mut guard) = last_self_input.lock() {
        *guard = Some(Instant::now());
    }
    ActionEffect::unverifiable(format!("key chord \"{normalized}\" delivered"))
}

/// Live `AXHidden` (Cmd+H): AppKit drops posted key events for a hidden app.
fn app_is_hidden(pid: u32) -> bool {
    let Ok(pid_i32) = i32::try_from(pid) else {
        return false;
    };
    // SAFETY: Creates an owned AX application handle for `pid`.
    let Some(app_el) = CfRef::from_owned(unsafe { AXUIElementCreateApplication(pid_i32) }) else {
        return false;
    };
    set_ax_timeout_secs(app_el.as_ptr(), 0.25);
    copy_ax_bool_or_int(app_el.as_ptr(), "AXHidden") == Some(true)
}

/// Command shortcuts other than focused-field select/clipboard chords (`cmd+a`/`c`/`v`/`x`)
/// can be dispatched directly through an enabled `AXMenuItem` in background mode so non-Cocoa
/// toolkits whose `[NSMenu performKeyEquivalent:]` ignores background `CGEventPostToPid`
/// (e.g. LibreOffice VCL) still execute Save/Undo/View shortcuts without stealing focus.
#[must_use]
fn should_try_background_menu_shortcut(normalized: &str, flags: u64) -> bool {
    (flags & K_CG_EVENT_FLAG_MASK_COMMAND) != 0
        && !matches!(normalized, "cmd+a" | "cmd+c" | "cmd+v" | "cmd+x")
}

fn try_dispatch_background_menu_shortcut(
    pid: u32,
    normalized: &str,
    mode: DeliveryMode,
    last_self_input: &Mutex<Option<Instant>>,
) -> Option<ActionEffect> {
    let (item, title) = match find_background_menu_shortcut_item(pid, normalized, mode) {
        MenuShortcutLookup::Found { element, title } => (element, title),
        MenuShortcutLookup::Blocked(reason) => return Some(ActionEffect::refused(RefusalCode::BlockedKeyChord, reason)),
        MenuShortcutLookup::None => return None,
    };
    let trimmed = title.trim();
    if trimmed.ends_with('…') || trimmed.ends_with("...") {
        return Some(ActionEffect::refused(
            RefusalCode::BackgroundUnavailable,
            format!(
                "menu shortcut \"{normalized}\" (\"{trimmed}\") opens a dialog that can steal keyboard focus; call foreground() first"
            ),
        ));
    }
    if let Err(eff) = check_fence() {
        return Some(eff);
    }
    let act = cf_string("AXPress")?;
    super::foreground::record_self_input();
    // SAFETY: `item` and `act` are live CF objects verified to belong to `pid`.
    let rc = unsafe { AXUIElementPerformAction(item.as_ptr(), act.as_ptr()) };
    if rc == K_AX_ERROR_SUCCESS {
        if check_fence().is_ok() {
            thread::sleep(Duration::from_millis(15));
        }
        if let Ok(mut guard) = last_self_input.lock() {
            *guard = Some(Instant::now());
        }
        return Some(ActionEffect::unverifiable(format!(
            "key chord \"{normalized}\" dispatched via AXMenuItem \"{title}\""
        )));
    }
    if matches!(rc, K_AX_ERROR_ACTION_UNSUPPORTED | K_AX_ERROR_ATTRIBUTE_UNSUPPORTED) {
        return None;
    }
    if let Ok(mut guard) = last_self_input.lock() {
        *guard = Some(Instant::now());
    }
    Some(ActionEffect::unverifiable(format!(
        "key chord \"{normalized}\" AXPress on AXMenuItem \"{title}\" returned AXError {rc}; skipping raw key fallback to avoid double-trigger"
    )))
}

/// Command/control/alt shortcuts and navigation/commit keys (`Return`, `Escape`, `Tab`, arrows)
/// routinely target a window container (such as a spreadsheet `AXTable` or dialog) while live
/// `AXFocusedUIElement` sits on an inner cell or sibling control in the same leased window.
fn chord_allows_window_level_fallback(key: &str, flags: u64) -> bool {
    let has_shortcut_mod =
        (flags & (K_CG_EVENT_FLAG_MASK_COMMAND | K_CG_EVENT_FLAG_MASK_CONTROL | K_CG_EVENT_FLAG_MASK_ALTERNATE)) != 0;
    has_shortcut_mod
        || matches!(
            key,
            "return" | "escape" | "tab" | "up" | "down" | "left" | "right" | "pageup" | "pagedown" | "home" | "end"
        )
}

/// Return the UTF-16 character to stamp onto a plain or Shift-only printable `press()` chord so
/// non-Cocoa toolkits (GTK3/Quartz, SDL, custom canvases) that inspect `NSEvent.characters`
/// receive the character alongside the ANSI virtual keycode. Command/Control/Option shortcuts keep
/// `None` so native shortcut dispatch is unchanged.
fn chord_unicode_unit(key: &str, flags: u64) -> Option<u16> {
    let non_shift = K_CG_EVENT_FLAG_MASK_COMMAND | K_CG_EVENT_FLAG_MASK_CONTROL | K_CG_EVENT_FLAG_MASK_ALTERNATE;
    if (flags & non_shift) != 0 {
        return None;
    }
    let shift = (flags & K_CG_EVENT_FLAG_MASK_SHIFT) != 0;
    let ch = match key {
        "space" => ' ',
        s if s.len() == 1 => {
            let c = s.chars().next()?;
            if !c.is_ascii_graphic() {
                return None;
            }
            if shift {
                match c {
                    'a'..='z' => c.to_ascii_uppercase(),
                    '1' => '!',
                    '2' => '@',
                    '3' => '#',
                    '4' => '$',
                    '5' => '%',
                    '6' => '^',
                    '7' => '&',
                    '8' => '*',
                    '9' => '(',
                    '0' => ')',
                    '-' => '_',
                    '=' => '+',
                    '[' => '{',
                    ']' => '}',
                    '\\' => '|',
                    ';' => ':',
                    '\'' => '"',
                    ',' => '<',
                    '.' => '>',
                    '/' => '?',
                    '`' => '~',
                    other => other,
                }
            } else {
                c
            }
        }
        _ => return None,
    };
    Some(ch as u16)
}

#[must_use]
pub(super) fn modifiers_to_cg_flags(mods: &[String]) -> u64 {
    let mut flags = 0u64;
    for m in mods {
        match m.to_ascii_lowercase().as_str() {
            "shift" | "shift_l" | "shift_r" => flags |= K_CG_EVENT_FLAG_MASK_SHIFT,
            "ctrl" | "control" | "control_l" | "control_r" => flags |= K_CG_EVENT_FLAG_MASK_CONTROL,
            "alt" | "option" | "alt_l" | "alt_r" => flags |= K_CG_EVENT_FLAG_MASK_ALTERNATE,
            "cmd" | "command" | "meta" | "super" | "super_l" | "super_r" => {
                flags |= K_CG_EVENT_FLAG_MASK_COMMAND;
            }
            _ => {}
        }
    }
    flags
}

fn macos_virtual_keycode(key: &str) -> Option<u16> {
    let code = match key {
        "a" => 0,
        "s" => 1,
        "d" => 2,
        "f" => 3,
        "h" => 4,
        "g" => 5,
        "z" => 6,
        "x" => 7,
        "c" => 8,
        "v" => 9,
        "b" => 11,
        "q" => 12,
        "w" => 13,
        "e" => 14,
        "r" => 15,
        "y" => 16,
        "t" => 17,
        "1" => 18,
        "2" => 19,
        "3" => 20,
        "4" => 21,
        "6" => 22,
        "5" => 23,
        "=" => 24,
        "9" => 25,
        "7" => 26,
        "-" => 27,
        "8" => 28,
        "0" => 29,
        "]" => 30,
        "o" => 31,
        "u" => 32,
        "[" => 33,
        "i" => 34,
        "p" => 35,
        "return" => 36,
        "l" => 37,
        "j" => 38,
        "'" => 39,
        "k" => 40,
        ";" => 41,
        "\\" => 42,
        "," => 43,
        "/" => 44,
        "n" => 45,
        "m" => 46,
        "." => 47,
        "tab" => 48,
        "space" => 49,
        "`" => 50,
        "backspace" | "delete" => 51,
        "escape" => 53,
        "f5" => 96,
        "f6" => 97,
        "f7" => 98,
        "f3" => 99,
        "f8" => 100,
        "f9" => 101,
        "f11" => 103,
        "f10" => 109,
        "f12" => 111,
        "home" => 115,
        "pageup" => 116,
        "forward_delete" => 117,
        "f4" => 118,
        "end" => 119,
        "f2" => 120,
        "pagedown" => 121,
        "f1" => 122,
        "left" => 123,
        "right" => 124,
        "down" => 125,
        "up" => 126,
        _ => return None,
    };
    Some(code)
}

#[cfg(test)]
mod tests {
    use super::super::ffi::{
        CGEventRef, K_CG_EVENT_FLAG_MASK_ALTERNATE, K_CG_EVENT_FLAG_MASK_COMMAND, K_CG_EVENT_FLAG_MASK_CONTROL,
        K_CG_EVENT_FLAG_MASK_SHIFT,
    };
    use super::{
        TextSegment, build_keyboard_event_pair, chord_allows_window_level_fallback, macos_ascii_key,
        macos_virtual_keycode, split_text_segments,
    };

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        fn CGEventGetFlags(event: CGEventRef) -> u64;
    }

    const MODIFIER_MASK: u64 = K_CG_EVENT_FLAG_MASK_SHIFT
        | K_CG_EVENT_FLAG_MASK_CONTROL
        | K_CG_EVENT_FLAG_MASK_ALTERNATE
        | K_CG_EVENT_FLAG_MASK_COMMAND;

    #[test]
    fn macos_delete_maps_to_backspace_and_forward_delete_only_when_explicit() -> Result<(), String> {
        const SECONDARY_FN: u64 = 0x0080_0000;
        assert_eq!(macos_virtual_keycode("delete"), Some(51), "macOS Delete key is Backspace (kVK_Delete = 51)");
        assert_eq!(macos_virtual_keycode("backspace"), Some(51));
        assert_eq!(
            macos_virtual_keycode("forward_delete"),
            Some(117),
            "forward_delete must map to kVK_ForwardDelete (117)"
        );
        let (del_down, del_up) = build_keyboard_event_pair(51, 0, None).map_err(|e| format!("{e:?}"))?;
        for ev in [&del_down, &del_up] {
            // SAFETY: `ev` is a live owned CGEventRef.
            assert_eq!(unsafe { CGEventGetFlags(ev.as_mut_ptr()) }, 0);
        }
        let (fwd_down, fwd_up) = build_keyboard_event_pair(117, 0, None).map_err(|e| format!("{e:?}"))?;
        for ev in [&fwd_down, &fwd_up] {
            // SAFETY: `ev` is a live owned CGEventRef.
            assert_eq!(unsafe { CGEventGetFlags(ev.as_mut_ptr()) }, SECONDARY_FN);
        }
        Ok(())
    }

    #[test]
    fn keyboard_events_unconditionally_stamp_zero_and_explicit_modifier_flags() -> Result<(), String> {
        let (down_zero, up_zero) = build_keyboard_event_pair(13, 0, None).map_err(|e| format!("{e:?}"))?;
        for ev in [&down_zero, &up_zero] {
            // SAFETY: `ev` is a live owned CGEventRef.
            let got = unsafe { CGEventGetFlags(ev.as_mut_ptr()) };
            assert_eq!(got & MODIFIER_MASK, 0, "zero-modifier key event must not inherit physical modifiers");
            assert_eq!(got, 0, "CGEventSetFlags(ev, 0) must clear flags explicitly");
        }

        let explicit = K_CG_EVENT_FLAG_MASK_COMMAND | K_CG_EVENT_FLAG_MASK_SHIFT;
        let (down_mod, up_mod) = build_keyboard_event_pair(8, explicit, None).map_err(|e| format!("{e:?}"))?;
        for ev in [&down_mod, &up_mod] {
            // SAFETY: `ev` is a live owned CGEventRef.
            let got = unsafe { CGEventGetFlags(ev.as_mut_ptr()) };
            assert_eq!(got & MODIFIER_MASK, explicit, "explicit requested modifiers must be preserved");
        }
        Ok(())
    }

    #[test]
    fn arrow_and_function_keys_stamp_secondary_fn_and_numeric_pad_flags() -> Result<(), String> {
        const NUMERIC_PAD: u64 = 0x0020_0000;
        const SECONDARY_FN: u64 = 0x0080_0000;

        // Arrow keys (Left=123, Right=124, Down=125, Up=126) require SecondaryFn | NumericPad.
        for code in [123u16, 124, 125, 126] {
            let (down, up) = build_keyboard_event_pair(code, 0, None).map_err(|e| format!("{e:?}"))?;
            for ev in [&down, &up] {
                // SAFETY: `ev` is a live owned CGEventRef.
                let got = unsafe { CGEventGetFlags(ev.as_mut_ptr()) };
                assert_eq!(
                    got,
                    SECONDARY_FN | NUMERIC_PAD,
                    "arrow keycode {code} must stamp SecondaryFn | NumericPad (got 0x{got:x})"
                );
            }
            // Ctrl+Arrow (macOS Space switching / Mission Control) must combine Control + hardware flags.
            let (ctrl_down, ctrl_up) =
                build_keyboard_event_pair(code, K_CG_EVENT_FLAG_MASK_CONTROL, None).map_err(|e| format!("{e:?}"))?;
            for ev in [&ctrl_down, &ctrl_up] {
                // SAFETY: `ev` is a live owned CGEventRef.
                let got = unsafe { CGEventGetFlags(ev.as_mut_ptr()) };
                assert_eq!(
                    got,
                    K_CG_EVENT_FLAG_MASK_CONTROL | SECONDARY_FN | NUMERIC_PAD,
                    "ctrl+arrow keycode {code} must stamp Control | SecondaryFn | NumericPad (got 0x{got:x})"
                );
            }
        }

        // F1-F12 and Home/End/PageUp/PageDown/ForwardDelete require SecondaryFn (without NumericPad).
        for code in [96u16, 97, 98, 99, 100, 101, 103, 109, 111, 115, 116, 117, 118, 119, 120, 121, 122] {
            let (down, up) = build_keyboard_event_pair(code, 0, None).map_err(|e| format!("{e:?}"))?;
            for ev in [&down, &up] {
                // SAFETY: `ev` is a live owned CGEventRef.
                let got = unsafe { CGEventGetFlags(ev.as_mut_ptr()) };
                assert_eq!(
                    got, SECONDARY_FN,
                    "function/nav keycode {code} must stamp SecondaryFn only (got 0x{got:x})"
                );
            }
        }

        // Regular keys (Return=36, Tab=48, Space=49, Backspace=51, Escape=53, 'a'=0) must stay 0.
        for code in [0u16, 36, 48, 49, 51, 53] {
            let (down, up) = build_keyboard_event_pair(code, 0, None).map_err(|e| format!("{e:?}"))?;
            for ev in [&down, &up] {
                // SAFETY: `ev` is a live owned CGEventRef.
                let got = unsafe { CGEventGetFlags(ev.as_mut_ptr()) };
                assert_eq!(got, 0, "regular keycode {code} must not get hardware fn/numpad flags");
            }
        }
        Ok(())
    }

    #[test]
    fn text_segments_split_ascii_unicode_and_control_keys() {
        let prefix = "東".repeat(super::UNICODE_CHUNK_UNITS - 1);
        assert_eq!(
            split_text_segments(&format!("{prefix}📦"), crate::protocol::NewlineMode::Enter),
            [
                TextSegment::UnicodeChunk(prefix.encode_utf16().collect()),
                TextSegment::UnicodeChunk("📦".encode_utf16().collect())
            ]
        );
        let segs = split_text_segments("a\nb\r\nc\td—é", crate::protocol::NewlineMode::Enter);
        assert_eq!(
            segs,
            vec![
                TextSegment::AsciiChar('a'),
                TextSegment::ControlKey(36, 0),
                TextSegment::AsciiChar('b'),
                TextSegment::ControlKey(36, 0),
                TextSegment::AsciiChar('c'),
                TextSegment::ControlKey(48, 0),
                TextSegment::UnicodeChunk("d—é".encode_utf16().collect()),
            ]
        );
        let shift_segs = split_text_segments("x\ny", crate::protocol::NewlineMode::ShiftEnter);
        assert_eq!(
            shift_segs,
            vec![
                TextSegment::AsciiChar('x'),
                TextSegment::ControlKey(36, super::K_CG_EVENT_FLAG_MASK_SHIFT),
                TextSegment::AsciiChar('y'),
            ]
        );
        let batched = split_text_segments(&"a".repeat(45), crate::protocol::NewlineMode::Auto);
        assert_eq!(batched.len(), 3);
        assert_eq!(batched[0], TextSegment::UnicodeChunk("a".repeat(20).encode_utf16().collect()));
        assert_eq!(batched[1], TextSegment::UnicodeChunk("a".repeat(20).encode_utf16().collect()));
        assert_eq!(batched[2], TextSegment::UnicodeChunk("a".repeat(5).encode_utf16().collect()));
    }

    #[test]
    fn ax_selected_text_readback_confirms_falls_back_on_noop_and_never_double_inserts() {
        use super::{AxInsertOutcome, classify_ax_selected_text_readback};
        // Exact landing at caret -> confirmed.
        assert_eq!(
            classify_ax_selected_text_readback("world", 6, "hello ", Some("hello world"), Some(7)),
            AxInsertOutcome::Confirmed("hello world".to_string())
        );
        // Unchanged value -> definite no-op -> safe fallback to batched CGEvents.
        assert_eq!(
            classify_ax_selected_text_readback("world", 6, "hello ", Some("hello "), Some(7)),
            AxInsertOutcome::FallbackToKeys
        );
        // Partial/mutated value -> NEVER fall back to keys (avoids double-insertion!).
        assert!(matches!(
            classify_ax_selected_text_readback("world", 6, "hello ", Some("hello wo"), Some(7)),
            AxInsertOutcome::KeepUncertain(_)
        ));
        // Unreadable after write -> NEVER fall back to keys.
        assert!(matches!(
            classify_ax_selected_text_readback("world", 6, "hello ", None, Some(7)),
            AxInsertOutcome::KeepUncertain(_)
        ));
    }

    #[test]
    fn all_printable_ascii_chars_map_to_real_ansi_keycodes() {
        for b in 0x20u8..=0x7eu8 {
            let ch = char::from(b);
            let mapped = macos_ascii_key(ch);
            assert!(mapped.is_some(), "missing ANSI keycode for ASCII char {ch:?} (0x{b:02x})");
        }
        assert_eq!(macos_ascii_key('y'), Some((16, 0)));
        assert_eq!(macos_ascii_key('Y'), Some((16, K_CG_EVENT_FLAG_MASK_SHIFT)));
        assert_eq!(macos_ascii_key('*'), Some((28, K_CG_EVENT_FLAG_MASK_SHIFT)));
        assert_eq!(macos_ascii_key(' '), Some((49, 0)));
        assert_eq!(macos_ascii_key('é'), None);
        // Chord keys use a second table; its punctuation must agree with the typing table.
        for ch in ",./-=[]\\;'`".chars() {
            assert_eq!(macos_virtual_keycode(&ch.to_string()), macos_ascii_key(ch).map(|(code, _)| code), "{ch:?}");
        }
    }

    #[test]
    fn printable_chords_stamp_unicode_while_shortcuts_and_control_keys_stay_none() {
        assert_eq!(super::chord_unicode_unit("space", 0), Some(' ' as u16));
        assert_eq!(super::chord_unicode_unit("y", 0), Some('y' as u16));
        assert_eq!(super::chord_unicode_unit("y", K_CG_EVENT_FLAG_MASK_SHIFT), Some('Y' as u16));
        assert_eq!(super::chord_unicode_unit("1", K_CG_EVENT_FLAG_MASK_SHIFT), Some('!' as u16));
        assert_eq!(super::chord_unicode_unit("c", super::K_CG_EVENT_FLAG_MASK_COMMAND), None);
        assert_eq!(super::chord_unicode_unit("a", super::K_CG_EVENT_FLAG_MASK_CONTROL), None);
        assert_eq!(super::chord_unicode_unit("return", 0), None);
        assert_eq!(super::chord_unicode_unit("escape", 0), None);
    }

    #[test]
    fn window_level_chord_fallback_allows_shortcuts_and_nav_keys_only() {
        assert!(chord_allows_window_level_fallback("s", K_CG_EVENT_FLAG_MASK_COMMAND));
        assert!(chord_allows_window_level_fallback("s", K_CG_EVENT_FLAG_MASK_CONTROL));
        assert!(chord_allows_window_level_fallback("return", 0));
        assert!(chord_allows_window_level_fallback("escape", 0));
        assert!(chord_allows_window_level_fallback("tab", 0));
        assert!(chord_allows_window_level_fallback("down", 0));
        assert!(!chord_allows_window_level_fallback("a", 0));
        assert!(!chord_allows_window_level_fallback("a", K_CG_EVENT_FLAG_MASK_SHIFT));
        assert!(!chord_allows_window_level_fallback("backspace", 0));
    }

    #[test]
    fn background_menu_shortcut_filter_keeps_field_clipboard_on_cgevent() {
        assert!(super::should_try_background_menu_shortcut("cmd+s", K_CG_EVENT_FLAG_MASK_COMMAND));
        assert!(super::should_try_background_menu_shortcut("cmd+z", K_CG_EVENT_FLAG_MASK_COMMAND));
        assert!(super::should_try_background_menu_shortcut(
            "shift+cmd+z",
            K_CG_EVENT_FLAG_MASK_COMMAND | K_CG_EVENT_FLAG_MASK_SHIFT
        ));
        assert!(super::should_try_background_menu_shortcut("cmd+2", K_CG_EVENT_FLAG_MASK_COMMAND));
        assert!(!super::should_try_background_menu_shortcut("cmd+a", K_CG_EVENT_FLAG_MASK_COMMAND));
        assert!(!super::should_try_background_menu_shortcut("cmd+c", K_CG_EVENT_FLAG_MASK_COMMAND));
        assert!(!super::should_try_background_menu_shortcut("cmd+v", K_CG_EVENT_FLAG_MASK_COMMAND));
        assert!(!super::should_try_background_menu_shortcut("cmd+x", K_CG_EVENT_FLAG_MASK_COMMAND));
        assert!(!super::should_try_background_menu_shortcut("ctrl+s", K_CG_EVENT_FLAG_MASK_CONTROL));
        assert!(!super::should_try_background_menu_shortcut("return", 0));
    }

    #[test]
    fn typing_200_ascii_chars_batches_key_events_instead_of_char_by_char() -> Result<(), String> {
        let payload = "https://example.com/search?q=hello+world&page=1234567890_".repeat(4);
        let payload = &payload[..200];
        let start = std::time::Instant::now();
        let pairs = super::deliver_text_events_for_test(
            payload,
            crate::protocol::NewlineMode::Auto,
            crate::protocol::DeliveryMode::Foreground,
            |_down, _up| {},
        )
        .map_err(|e| format!("{e:?}"))?;
        let elapsed = start.elapsed();
        assert!(
            pairs <= 12,
            "expected batched delivery (<= 12 key pairs for 200 chars), got {pairs} pairs in {}ms",
            elapsed.as_millis()
        );
        assert!(
            elapsed < std::time::Duration::from_millis(120),
            "expected 200-char foreground typing < 120ms, took {}ms ({pairs} pairs)",
            elapsed.as_millis()
        );
        Ok(())
    }

    #[test]
    fn secure_input_guard_refuses_typing_and_key_pairs_when_active() {
        let _guard = super::SecureInputTestOverride::set(true);
        let err = super::deliver_text_events_for_test(
            "hello world",
            crate::protocol::NewlineMode::Auto,
            crate::protocol::DeliveryMode::Foreground,
            |_down, _up| panic!("no key event may be emitted while Secure Input is active"),
        );
        assert_eq!(err.err().and_then(|e| e.refusal_code()), Some(crate::receipt::RefusalCode::SecureInput));

        let key_err = super::post_key_pair(
            std::process::id(),
            0,
            crate::protocol::DeliveryMode::Foreground,
            123,
            0,
            None,
        );
        assert_eq!(key_err.err().and_then(|e| e.refusal_code()), Some(crate::receipt::RefusalCode::SecureInput));
    }

    #[test]
    fn typing_tiers_enforce_unchanged_guard_ax_value_empty_only_and_fg_paste_fallback() {
        use crate::protocol::{DeliveryMode, NewlineMode};
        use crate::receipt::RefusalCode;

        // Pre-write user-edit guard: unchanged passes, mutated refuses UserActive, unreadable refuses StaleElement.
        assert!(super::check_field_unchanged("hello", Some("hello")).is_ok());
        assert_eq!(
            super::check_field_unchanged("hello", Some("hello user")).err().and_then(|e| e.refusal_code()),
            Some(RefusalCode::UserActive)
        );
        assert_eq!(
            super::check_field_unchanged("hello", None).err().and_then(|e| e.refusal_code()),
            Some(RefusalCode::StaleElement)
        );

        // Tier 2 (AXValue) only allowed when kept == 0 (empty or all-selected), settable, and no control keys.
        assert!(super::can_use_ax_value_tier("https://example.com", 0, true));
        assert!(!super::can_use_ax_value_tier("more", 5, true), "never read-modify-write AXValue when kept > 0");
        assert!(!super::can_use_ax_value_tier("hello", 0, false));
        assert!(!super::can_use_ax_value_tier("line1\nline2", 0, true));
        assert!(!super::can_use_ax_value_tier("a\tb", 0, true));

        // Tier 3 transient paste fallback: Foreground-only, ONLY when after == before, long/Unicode/multiline, never background or Enter-submit or Tab.
        assert!(super::should_fallback_to_transient_paste(
            DeliveryMode::Foreground,
            "https://example.com/long-path",
            NewlineMode::Auto,
            true
        ));
        assert!(super::should_fallback_to_transient_paste(
            DeliveryMode::Foreground,
            "café 🚀",
            NewlineMode::Auto,
            true
        ));
        assert!(super::should_fallback_to_transient_paste(
            DeliveryMode::Foreground,
            "line 1\nline 2",
            NewlineMode::ShiftEnter,
            true
        ));
        assert!(!super::should_fallback_to_transient_paste(
            DeliveryMode::Background,
            "https://example.com/long-path",
            NewlineMode::Auto,
            true
        ), "background mode must never touch the user clipboard");
        assert!(!super::should_fallback_to_transient_paste(
            DeliveryMode::Foreground,
            "https://example.com/long-path",
            NewlineMode::Auto,
            false
        ), "never fall back to paste when after != before");
        assert!(!super::should_fallback_to_transient_paste(
            DeliveryMode::Foreground,
            "short",
            NewlineMode::Auto,
            true
        ));
        assert!(!super::should_fallback_to_transient_paste(
            DeliveryMode::Foreground,
            "cell\n",
            NewlineMode::Enter,
            true
        ));
        assert!(!super::should_fallback_to_transient_paste(
            DeliveryMode::Foreground,
            "col1\tcol2\tcol3\tcol4",
            NewlineMode::Auto,
            true
        ));
    }
}
