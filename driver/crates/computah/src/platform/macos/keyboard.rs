//! macOS background & foreground keyboard injection (`CGEventKeyboardSetUnicodeString`,
//! virtual keycodes, modifier masks, target-element focus verification, and foreground guardrails).

#![allow(unsafe_code, reason = "isolated macOS CoreGraphics keyboard FFI")]

use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

use crate::protocol::{DeliveryMode, ElementSummary, Rect};
use crate::receipt::{ActionEffect, ReadbackEvidence, RefusalCode, Typed};

use super::ax::{copy_ax_bool_or_int, copy_ax_string, is_attr_settable, set_ax_timeout_secs};
use super::ax_actions::{action_definitely_unrun, web_area};
use super::ax_filters::{ax_app, ax_perform};
use super::ax_security::{MenuShortcutLookup, check_live_element, find_background_menu_shortcut_item};
use super::cf_helpers::{cf_string, frontmost_application_pid, is_secure_event_input_enabled, optional_spis};
use super::fence::check_fence;
#[cfg(any(test, feature = "test-hooks"))]
use super::ffi::CGEventRef;
use super::ffi::{
    AXUIElementSetAttributeValue, CGEventCreateKeyboardEvent, CGEventKeyboardSetUnicodeString, CGEventPostToPid,
    CGEventSetFlags, CGEventSetIntegerValueField, COMPUTAH_SYNTHETIC_EVENT_MAGIC, CfRef, K_AX_ERROR_ACTION_UNSUPPORTED,
    K_AX_ERROR_ATTRIBUTE_UNSUPPORTED, K_AX_ERROR_CANNOT_COMPLETE, K_AX_ERROR_INVALID_UI_ELEMENT, K_AX_ERROR_SUCCESS,
    K_CG_EVENT_FLAG_MASK_ALTERNATE, K_CG_EVENT_FLAG_MASK_COMMAND, K_CG_EVENT_FLAG_MASK_CONTROL,
    K_CG_EVENT_FLAG_MASK_NUMERIC_PAD, K_CG_EVENT_FLAG_MASK_SECONDARY_FN, K_CG_EVENT_FLAG_MASK_SHIFT,
    K_CG_EVENT_SOURCE_UNIX_PROCESS_ID, K_CG_EVENT_SOURCE_USER_DATA, K_CG_EVENT_WINDOW_ID,
};
use super::focus::{BackgroundFocusScope, MakeKeyState};
use super::input::{create_synthetic_event_source, post_single_background_click};
use super::verify::{
    ensure_background_keyboard_target, ensure_foreground_keyboard_target, recheck_keyboard_recipient,
    values_format_equivalent,
};

const UNICODE_CHUNK_UNITS: usize = 20;
/// A page that goes by single presses, like a terminal or a game, hears only the last letter of a chunk. So up to this
/// many letters go one by one there; longer text is for a field, which takes chunks far faster.
const LETTER_BY_LETTER_MAX: usize = 64;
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
    let active = SECURE_INPUT_TEST_OVERRIDE.with(std::cell::Cell::get).unwrap_or_else(is_secure_event_input_enabled);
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
        ensure_foreground_keyboard_target(pid, window_id)?;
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
    ensure_background_keyboard_target(pid, window_id, target_el)?;
    Ok(Some(scope))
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
            CGEventSetIntegerValueField(ev.as_mut_ptr(), K_CG_EVENT_SOURCE_USER_DATA, COMPUTAH_SYNTHETIC_EVENT_MAGIC);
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

/// Single US-ANSI virtual keycode table: `(vk, base_char, shifted_char)`.
/// Shared by ASCII typing (`macos_ascii_key`), shifted chord characters (`chord_unicode_unit`),
/// and chord virtual keycodes (`macos_virtual_keycode`) so the three can never drift.
const ANSI_KEYS: &[(u16, char, char)] = &[
    (0, 'a', 'A'),
    (1, 's', 'S'),
    (2, 'd', 'D'),
    (3, 'f', 'F'),
    (4, 'h', 'H'),
    (5, 'g', 'G'),
    (6, 'z', 'Z'),
    (7, 'x', 'X'),
    (8, 'c', 'C'),
    (9, 'v', 'V'),
    (11, 'b', 'B'),
    (12, 'q', 'Q'),
    (13, 'w', 'W'),
    (14, 'e', 'E'),
    (15, 'r', 'R'),
    (16, 'y', 'Y'),
    (17, 't', 'T'),
    (18, '1', '!'),
    (19, '2', '@'),
    (20, '3', '#'),
    (21, '4', '$'),
    (22, '6', '^'),
    (23, '5', '%'),
    (24, '=', '+'),
    (25, '9', '('),
    (26, '7', '&'),
    (27, '-', '_'),
    (28, '8', '*'),
    (29, '0', ')'),
    (30, ']', '}'),
    (31, 'o', 'O'),
    (32, 'u', 'U'),
    (33, '[', '{'),
    (34, 'i', 'I'),
    (35, 'p', 'P'),
    (37, 'l', 'L'),
    (38, 'j', 'J'),
    (39, '\'', '"'),
    (40, 'k', 'K'),
    (41, ';', ':'),
    (42, '\\', '|'),
    (43, ',', '<'),
    (44, '/', '?'),
    (45, 'n', 'N'),
    (46, 'm', 'M'),
    (47, '.', '>'),
    (49, ' ', ' '),
    (50, '`', '~'),
];

/// Map a printable ASCII character (`0x20..=0x7E`) to its US-ANSI macOS virtual keycode and
/// shift flag so GTK3/Quartz, Qt, cross-platform toolkits, and Cocoa all receive real
/// hardware keycodes alongside the Unicode string instead of hardcoded `keycode = 0` (`kVK_ANSI_A`).
fn macos_ascii_key(ch: char) -> Option<(u16, u64)> {
    for &(vk, base, shifted) in ANSI_KEYS {
        if ch == base {
            return Some((vk, 0));
        }
        if ch == shifted {
            return Some((vk, K_CG_EVENT_FLAG_MASK_SHIFT));
        }
    }
    None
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
#[cfg(any(test, feature = "test-hooks"))]
pub fn deliver_text_events_for_test(
    text: &str,
    mode: DeliveryMode,
    mut on_pair: impl FnMut(CGEventRef, CGEventRef),
) -> Result<usize, ActionEffect> {
    let segments = split_text_segments(text, false, UNICODE_CHUNK_UNITS);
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

/// Not with letters the keyboard doesn't have: an emoji lands after the letters behind it. And two spaces typed in a row
/// become a full stop.
fn goes_letter_by_letter(text: &str) -> bool {
    text.len() <= LETTER_BY_LETTER_MAX
        && !text.contains("  ")
        && text.chars().all(|c| macos_ascii_key(c).is_some() || matches!(c, '\r' | '\n' | '\t'))
}

/// Split typed text so `\r\n`, `\r`, `\n` become real Return (`36`) key events, `\t` becomes a
/// real Tab (`48`) key event, single-character ASCII runs carry real US-ANSI virtual keycodes +
/// shift flags, and multi-character printable runs batch up to `chunk_units` UTF-16
/// code units per `CGEventKeyboardSetUnicodeString` event without splitting surrogate pairs.
fn split_text_segments(text: &str, soft_line_breaks: bool, chunk_units: usize) -> Vec<TextSegment> {
    let line_break = Some((36, if soft_line_breaks { K_CG_EVENT_FLAG_MASK_SHIFT } else { 0 }));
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
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        let control = match ch {
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    chars.next();
                }
                line_break
            }
            '\n' => line_break,
            '\t' => Some((48, 0)),
            _ => None,
        };
        if let Some((keycode, flags)) = control {
            flush(&mut out, &mut run_buf, &mut single_ascii);
            out.push(TextSegment::ControlKey(keycode, flags));
            continue;
        }
        let unit_len = ch.len_utf16();
        if run_buf.len() + unit_len > chunk_units {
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
    let want = Typed { kept, text };
    let equiv = |s: &str| s != before && values_format_equivalent(text, s);
    match after {
        Some(obs) if want.landed_in(obs) || equiv(obs) => AxInsertOutcome::Confirmed(obs.to_string()),
        Some(obs) if obs == before => AxInsertOutcome::FallbackToKeys,
        Some(obs) => {
            let eff = match element_id {
                Some(id) => want.judge(id, Some(before), Some(obs.to_string())),
                None => ActionEffect::unverifiable_uncertain(format!(
                    "AXSelectedText changed field value to \"{obs}\"; inspect before retrying"
                )),
            };
            AxInsertOutcome::KeepUncertain(eff)
        }
        None => AxInsertOutcome::KeepUncertain(ActionEffect::unverifiable_uncertain(
            "AXSelectedText dispatched; AXValue became unreadable so keyboard fallback was skipped to avoid double-insertion",
        )),
    }
}

/// Read `AXValue` while stripping any trailing inline autocomplete selection offered after the caret.
const TEXT_BEFORE_ATTRS: &[&str] = &["AXValue", "AXSelectedText"];

struct TextFieldSnapshot {
    raw: String,
    without_autocomplete: String,
    kept: usize,
}

fn read_text_field_snapshot(el: &CfRef) -> Option<TextFieldSnapshot> {
    let batch = super::ax_filters::copy_attrs(el.as_ptr(), TEXT_BEFORE_ATTRS).ok()?;
    let raw = super::ax_filters::batch_string_checked(&batch, 0).ok().flatten()?;
    let selected = super::ax_filters::batch_string_checked(&batch, 1).ok().flatten().unwrap_or_default();
    let without_autocomplete = if selected.is_empty() {
        raw.clone()
    } else {
        raw.strip_suffix(selected.as_str()).map_or_else(|| raw.clone(), str::to_string)
    };
    let kept = raw.chars().count().saturating_sub(selected.chars().count());
    Some(TextFieldSnapshot { raw, without_autocomplete, kept })
}

fn read_ax_value_without_autocomplete(el: &CfRef) -> Option<String> {
    read_text_field_snapshot(el).map(|snap| snap.without_autocomplete)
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

/// Attempt one verified AX text attribute write (`AXSelectedText` or `AXValue`), checking the
/// revocation fence, Secure Input, and `_unchanged` user-edit guard before writing, then polling
/// read-back every 10 ms up to 120 ms (with a 20 ms web-area revert settle on an immediate hit).
#[allow(clippy::too_many_arguments)]
fn attempt_ax_attr_insert(
    el: &CfRef,
    attr_name: &str,
    text: &str,
    before_raw: &str,
    before_comparable: &str,
    kept: usize,
    element_id: Option<u32>,
    last_self_input: &Mutex<Option<Instant>>,
) -> Result<Option<ActionEffect>, ActionEffect> {
    let (Some(attr), Some(cf_text)) = (cf_string(attr_name), cf_string(text)) else {
        return Ok(None);
    };
    check_fence()?;
    check_secure_event_input()?;
    check_field_unchanged(before_raw, copy_ax_string(el.as_ptr(), "AXValue").as_deref())?;
    set_ax_timeout_secs(el.as_ptr(), 0.5);
    // SAFETY: `el`, `attr`, and `cf_text` are live verified CF objects belonging to the leased target.
    let rc = unsafe { AXUIElementSetAttributeValue(el.as_ptr(), attr.as_ptr(), cf_text.as_ptr()) };
    set_ax_timeout_secs(el.as_ptr(), 0.25);
    if rc == K_AX_ERROR_INVALID_UI_ELEMENT {
        return Err(ActionEffect::refused(
            RefusalCode::StaleElement,
            format!(
                "target element became invalid during {attr_name} insertion (kAXErrorInvalidUIElement / AXError -25202)"
            ),
        ));
    }
    if action_definitely_unrun(rc) {
        return Ok(None);
    }
    if rc != K_AX_ERROR_SUCCESS && rc != K_AX_ERROR_CANNOT_COMPLETE {
        // Non-success error: fall back ONLY if AXValue is provably unchanged.
        return if copy_ax_string(el.as_ptr(), "AXValue").as_deref() == Some(before_raw) {
            Ok(None)
        } else {
            Ok(Some(ActionEffect::unverifiable_uncertain(format!(
                "{attr_name} returned AXError {rc}; skipping fallback to avoid double-insertion"
            ))))
        };
    }

    let deadline = Instant::now() + AX_INSERT_READBACK_TIMEOUT;
    let mut attempt = 0u32;
    let mut observed = loop {
        let sample = read_ax_value_without_autocomplete(el);
        let outcome = classify_ax_selected_text_readback(text, kept, before_comparable, sample.as_deref(), element_id);
        if matches!(outcome, AxInsertOutcome::Confirmed(_)) || Instant::now() >= deadline || check_fence().is_err() {
            break sample;
        }
        attempt += 1;
        thread::sleep(AX_INSERT_READBACK_POLL);
    };

    // On web areas (Safari/WebKit/Chromium), wait briefly once on an immediate hit to catch
    // React/SPA controlled inputs that revert synthetic AX writes on their next render frame.
    if attempt == 0
        && matches!(
            classify_ax_selected_text_readback(text, kept, before_comparable, observed.as_deref(), element_id),
            AxInsertOutcome::Confirmed(_)
        )
        && matches!(web_area(el.as_ptr()), Ok(Some(_)))
        && check_fence().is_ok()
    {
        thread::sleep(AX_INSERT_WEB_REVERT_SETTLE);
        observed = read_ax_value_without_autocomplete(el);
    }

    match classify_ax_selected_text_readback(text, kept, before_comparable, observed.as_deref(), element_id) {
        AxInsertOutcome::Confirmed(value) => {
            if let Ok(mut guard) = last_self_input.lock() {
                *guard = Some(Instant::now());
            }
            let eff = match element_id {
                Some(id) => ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                    element_id: id,
                    observed_value: value,
                    expected_value: Some(text.to_string()),
                }),
                None => {
                    ActionEffect::unverifiable(format!("text inserted via {attr_name} and verified in focused field"))
                }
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
    is_chromium: bool,
    before_snap: Option<&TextFieldSnapshot>,
    element_id: Option<u32>,
    last_self_input: &Mutex<Option<Instant>>,
) -> Result<Option<ActionEffect>, ActionEffect> {
    if text.contains(['\r', '\n', '\t']) || is_chromium || super::verify::element_inside_virtual_table(el) {
        return Ok(None);
    }
    check_secure_event_input()?;
    let role = check_live_element(el.as_ptr(), mode)?;
    if !crate::policy::is_text_input_role(&role) {
        return Ok(None);
    }
    let selected_settable = is_attr_settable(el.as_ptr(), "AXSelectedText");
    let value_settable = is_attr_settable(el.as_ptr(), "AXValue");
    if !selected_settable && !value_settable {
        return Ok(None);
    }
    let owned_snap;
    let snap = match before_snap {
        Some(snap) => snap,
        None => {
            owned_snap = read_text_field_snapshot(el);
            let Some(snap) = owned_snap.as_ref() else {
                return Ok(None);
            };
            snap
        }
    };
    if snap.raw.len() > AX_INSERT_MAX_BEFORE_BYTES {
        return Ok(None);
    }

    if selected_settable
        && let Some(effect) = attempt_ax_attr_insert(
            el,
            "AXSelectedText",
            text,
            &snap.raw,
            &snap.without_autocomplete,
            snap.kept,
            element_id,
            last_self_input,
        )?
    {
        return Ok(Some(effect));
    }

    if can_use_ax_value_tier(text, snap.kept, value_settable)
        && let Some(effect) = attempt_ax_attr_insert(
            el,
            "AXValue",
            text,
            &snap.raw,
            &snap.without_autocomplete,
            snap.kept,
            element_id,
            last_self_input,
        )?
    {
        return Ok(Some(effect));
    }

    Ok(None)
}

/// Types `text` key by key, asking `check` before every sixteenth whether to go on. Stopped halfway, it says how much
/// was typed: a refusal would invite the whole text again.
fn type_each(
    text: &str,
    mut check: impl FnMut() -> Result<(), ActionEffect>,
    mut post: impl FnMut(char) -> Result<(), ActionEffect>,
) -> Result<(), ActionEffect> {
    let total = text.chars().count();
    for (idx, ch) in text.chars().enumerate() {
        if idx > 0 {
            thread::sleep(FALLBACK_CHAR_DELAY);
        }
        let next = if idx % 16 == 0 { check() } else { Ok(()) };
        if let Err(stopped) = next.and_then(|()| post(ch)) {
            return Err(match (u32::try_from(idx), stopped) {
                (Ok(typed @ 1..), ActionEffect::Refused { reason, .. }) => {
                    ActionEffect::partial(typed, format!("typed {typed} of {total} characters, then stopped: {reason}"))
                }
                (_, stopped) => stopped,
            });
        }
    }
    Ok(())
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
    soft_line_breaks: bool,
    mode: DeliveryMode,
    last_self_input: &Mutex<Option<Instant>>,
    readback_target: Option<(&CfRef, &ElementSummary)>,
) -> ActionEffect {
    if text.is_empty() {
        return ActionEffect::suspected_noop("type_text received empty string");
    }
    let folded = text.contains("\r\n").then(|| text.replace("\r\n", "\n"));
    let normalized = folded.as_deref().unwrap_or(text);
    let total_units = u32::try_from(normalized.encode_utf16().count()).unwrap_or(u32::MAX);
    let target_el = readback_target.map(|(el, _)| el);
    let background = mode == DeliveryMode::Background;
    let verified_focused = match recheck_keyboard_recipient(pid, window_id, background, target_el) {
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

    let ax_target = target_el.or(verified_focused.as_ref());
    let is_chromium = ax_target.is_some_and(drawn_by_chromium);
    let readback_before_snap = readback_target.and_then(|(el, _)| read_text_field_snapshot(el));

    // Tier 1: Direct atomic `AXSelectedText` insertion on verified non-secure text inputs.
    // Falls through cleanly to batched CGEvents if unsupported, unreadable, or provably a no-op.
    let mut tried_ax_insert = false;
    if let Some(ax_el) = ax_target.filter(|_| !in_sheet) {
        tried_ax_insert = true;
        match try_ax_selected_text_insert(
            ax_el,
            text,
            mode,
            is_chromium,
            if target_el.is_some() { readback_before_snap.as_ref() } else { None },
            readback_target.map(|(_, summary)| summary.element_id),
            last_self_input,
        ) {
            Ok(Some(effect)) => return effect,
            Ok(None) => {}
            Err(refusal) => return refusal,
        }
    }

    if tried_ax_insert && let Err(eff) = recheck_keyboard_recipient(pid, window_id, background, target_el) {
        return eff;
    }

    let before_val = readback_before_snap.as_ref().map(|s| s.without_autocomplete.clone());
    let kept = readback_before_snap.as_ref().map(|s| s.kept);

    // Tier 2: Batched Unicode CGEvent delivery (up to 20 UTF-16 code units per event).
    let letter_by_letter = goes_letter_by_letter(text) && is_chromium;
    let segments = split_text_segments(text, soft_line_breaks, if letter_by_letter { 1 } else { UNICODE_CHUNK_UNITS });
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
            if let Some(el) = target_el {
                let _ = check_live_element(el.as_ptr(), mode)?;
            }
        } else if let Some(el) = target_el {
            let _ = check_live_element(el.as_ptr(), mode)?;
        }
        Ok(())
    };
    if tried_ax_insert && let Err(eff) = check_mid_stream(true, &mut chunks_since_check) {
        return eff;
    }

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
        );
    }
    if let Some(eff) = stopped {
        return eff;
    }
    if let (Some((el, summary)), Some(kept), false) = (readback_target, kept, navigated) {
        let want = Typed { kept, text };
        let equiv = |s: &str| before_val.as_deref() != Some(s) && values_format_equivalent(text, s);
        let poll_readback = |budget: Duration| {
            let deadline = Instant::now() + budget;
            loop {
                let sample = read_ax_value_without_autocomplete(el);
                if sample.as_deref().is_none_or(|s| want.landed_in(s) || equiv(s))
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
            let typed = type_each(
                text,
                || check_mid_stream(true, &mut chunks_since_check),
                |ch| {
                    let (keycode, flags) = macos_ascii_key(ch).unwrap_or((0, 0));
                    post_key_pair(pid, window_id, mode, keycode, flags, Some(&[ch as u16]))
                },
            );
            match typed {
                Ok(()) => {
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
            return ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                element_id: summary.element_id,
                observed_value: observed.clone(),
                expected_value: Some(text.to_string()),
            });
        }
        return want.judge(summary.element_id, before_val.as_deref(), after);
    }
    if let Some((el, summary)) = readback_target {
        // Bounded settle poll (<= 250 ms) so asynchronous Chromium/Electron text inputs finish
        // applying all keystrokes before classifying or returning a partial read-back string.
        let settle_deadline = Instant::now() + Duration::from_millis(250);
        let mut prev_sample: Option<String> = None;
        let mut stable_ticks = 0u8;
        let expected_trimmed = normalized.trim_end_matches(['\r', '\n', '\t']);
        let min_len = before_val.as_ref().map_or(0, String::len) + normalized.len();
        let landed = |value: &str| value.len() >= min_len && value.contains(normalized);
        let equiv =
            |value: &str| before_val.as_deref() != Some(value) && values_format_equivalent(expected_trimmed, value);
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
            Some(after) if before_val.as_ref().map_or(after == normalized, |_| landed(&after)) || equiv(&after) => {
                ActionEffect::confirmed(ReadbackEvidence::ValueReadback {
                    element_id: summary.element_id,
                    observed_value: after,
                    expected_value: Some(normalized.to_string()),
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

#[allow(clippy::too_many_arguments)]
pub(super) fn post_unicode_text(
    pid: u32,
    window_id: u64,
    win_bounds: Rect,
    text: &str,
    soft_line_breaks: bool,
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
    post_unicode_text_acquired(pid, window_id, text, soft_line_breaks, mode, last_self_input, readback_target)
}

#[allow(clippy::too_many_arguments)]
pub(super) fn post_key_chord(
    pid: u32,
    window_id: u64,
    win_bounds: Rect,
    normalized: &str,
    key_code: Option<u16>,
    mode: DeliveryMode,
    last_self_input: &Mutex<Option<Instant>>,
    make_key: &MakeKeyState,
) -> ActionEffect {
    let parts: Vec<&str> = normalized.split('+').collect();
    let Some((key, mods)) = parts.split_last() else {
        return ActionEffect::refused(RefusalCode::InvalidAction, "empty key chord");
    };
    let Some(keycode) = key_code.or_else(|| macos_virtual_keycode(key)) else {
        return ActionEffect::refused(RefusalCode::InvalidAction, format!("no macOS virtual keycode for \"{key}\""));
    };
    let flags = modifiers_to_cg_flags(mods);
    let unicode_unit = chord_unicode_unit(key, flags);
    let unicode_slice = unicode_unit.as_ref().map(std::slice::from_ref);
    // Refuse before background activation or posting. The host can then take its
    // normal foreground lease if allowed. AX focus here belongs to the target app.
    if mode == DeliveryMode::Background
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
        None,
        "key chords",
    ) {
        Ok(t) => t,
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
    ax_app(pid, 0.25).is_some_and(|app_el| copy_ax_bool_or_int(app_el.as_ptr(), "AXHidden") == Some(true))
}

/// Command shortcuts other than focused-field select/clipboard chords (`cmd+a`/`c`/`v`/`x`)
/// can be dispatched directly through an enabled `AXMenuItem` in background mode so non-Cocoa
/// toolkits whose `[NSMenu performKeyEquivalent:]` ignores background `CGEventPostToPid`
/// (e.g. LibreOffice VCL) still execute Save/Undo/View shortcuts without stealing focus.
#[must_use]
fn should_try_background_menu_shortcut(normalized: &str, flags: u64) -> bool {
    (flags & K_CG_EVENT_FLAG_MASK_COMMAND) != 0 && !matches!(normalized, "cmd+a" | "cmd+c" | "cmd+v" | "cmd+x")
}

fn try_dispatch_background_menu_shortcut(
    pid: u32,
    normalized: &str,
    mode: DeliveryMode,
    last_self_input: &Mutex<Option<Instant>>,
) -> Option<ActionEffect> {
    let (item, title) = match find_background_menu_shortcut_item(pid, normalized, mode) {
        MenuShortcutLookup::Found { element, title } => (element, title),
        MenuShortcutLookup::Blocked(reason) => {
            return Some(ActionEffect::refused(RefusalCode::BlockedKeyChord, reason));
        }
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
    super::foreground::record_self_input();
    let rc = ax_perform(item.as_ptr(), "AXPress");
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
            if shift { ANSI_KEYS.iter().find(|&&(_, base, _)| base == c).map_or(c, |&(_, _, s)| s) } else { c }
        }
        _ => return None,
    };
    Some(ch as u16)
}

fn modifiers_to_cg_flags(mods: &[&str]) -> u64 {
    let mut flags = 0u64;
    for &m in mods {
        if m.eq_ignore_ascii_case("shift") || m.eq_ignore_ascii_case("shift_l") || m.eq_ignore_ascii_case("shift_r") {
            flags |= K_CG_EVENT_FLAG_MASK_SHIFT;
        } else if m.eq_ignore_ascii_case("ctrl")
            || m.eq_ignore_ascii_case("control")
            || m.eq_ignore_ascii_case("control_l")
            || m.eq_ignore_ascii_case("control_r")
        {
            flags |= K_CG_EVENT_FLAG_MASK_CONTROL;
        } else if m.eq_ignore_ascii_case("alt")
            || m.eq_ignore_ascii_case("option")
            || m.eq_ignore_ascii_case("alt_l")
            || m.eq_ignore_ascii_case("alt_r")
        {
            flags |= K_CG_EVENT_FLAG_MASK_ALTERNATE;
        } else if m.eq_ignore_ascii_case("cmd")
            || m.eq_ignore_ascii_case("command")
            || m.eq_ignore_ascii_case("meta")
            || m.eq_ignore_ascii_case("super")
            || m.eq_ignore_ascii_case("super_l")
            || m.eq_ignore_ascii_case("super_r")
        {
            flags |= K_CG_EVENT_FLAG_MASK_COMMAND;
        }
    }
    flags
}

/// Canonical macOS virtual keycode table for special (non-ASCII-printable) keys, shared between
/// chord posting (`macos_virtual_keycode`) and AX menu shortcut inspection (`ax_security`).
const SPECIAL_VIRTUAL_KEYS: &[(u16, &str)] = &[
    (36, "return"),
    (48, "tab"),
    (49, "space"),
    (51, "backspace"),
    (53, "escape"),
    (96, "f5"),
    (97, "f6"),
    (98, "f7"),
    (99, "f3"),
    (100, "f8"),
    (101, "f9"),
    (103, "f11"),
    (109, "f10"),
    (111, "f12"),
    (115, "home"),
    (116, "pageup"),
    (117, "forward_delete"),
    (118, "f4"),
    (119, "end"),
    (120, "f2"),
    (121, "pagedown"),
    (122, "f1"),
    (123, "left"),
    (124, "right"),
    (125, "down"),
    (126, "up"),
];

/// Reverse lookup from a macOS virtual keycode to its canonical special/shortcut key name.
#[must_use]
pub(super) fn macos_virtual_keycode_name(vk: i64) -> Option<&'static str> {
    let code = u16::try_from(vk).ok()?;
    if let Some(&(_, name)) = SPECIAL_VIRTUAL_KEYS.iter().find(|&&(k, _)| k == code) {
        return Some(name);
    }
    match code {
        0x07 => Some("x"),
        0x08 => Some("c"),
        0x09 => Some("v"),
        0x0C => Some("q"),
        _ => None,
    }
}

fn macos_virtual_keycode(key: &str) -> Option<u16> {
    if key.len() == 1 {
        let ch = key.chars().next()?;
        if let Some(&(vk, _, _)) = ANSI_KEYS.iter().find(|&&(_, base, _)| base == ch) {
            return Some(vk);
        }
    }
    let normalized = if key == "delete" { "backspace" } else { key };
    SPECIAL_VIRTUAL_KEYS.iter().find(|&&(_, name)| name == normalized).map(|&(vk, _)| vk)
}

#[cfg(test)]
mod tests {
    use super::super::ffi::{
        CGEventGetFlags, K_CG_EVENT_FLAG_MASK_ALTERNATE, K_CG_EVENT_FLAG_MASK_COMMAND, K_CG_EVENT_FLAG_MASK_CONTROL,
        K_CG_EVENT_FLAG_MASK_SHIFT,
    };
    use super::{
        TextSegment, UNICODE_CHUNK_UNITS, build_keyboard_event_pair, goes_letter_by_letter, macos_ascii_key,
        macos_virtual_keycode, split_text_segments,
    };

    const MODIFIER_MASK: u64 = K_CG_EVENT_FLAG_MASK_SHIFT
        | K_CG_EVENT_FLAG_MASK_CONTROL
        | K_CG_EVENT_FLAG_MASK_ALTERNATE
        | K_CG_EVENT_FLAG_MASK_COMMAND;

    #[test]
    fn typing_stopped_halfway_never_claims_that_nothing_was_typed() {
        use super::{ActionEffect, RefusalCode, type_each};
        let text = "a".repeat(20);
        let covered = || ActionEffect::refused(RefusalCode::CoveredTarget, "another app came to the front");
        let (mut checks, mut typed) = (0, 0);
        let stopped = type_each(
            &text,
            || {
                checks += 1;
                if checks > 1 { Err(covered()) } else { Ok(()) }
            },
            |_| {
                typed += 1;
                Ok(())
            },
        );
        assert_eq!(typed, 16);
        // "Refused" would invite the same text again, after sixteen letters of it.
        assert!(
            matches!(stopped, Err(ActionEffect::Partial { delivered_count, .. }) if delivered_count.get() == 16),
            "{stopped:?}"
        );
        assert_eq!(type_each(&text, || Err(covered()), |_| Ok(())), Err(covered()), "nothing typed is a plain refusal");
    }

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
        let prefix = "東".repeat(UNICODE_CHUNK_UNITS - 1);
        assert_eq!(
            split_text_segments(&format!("{prefix}📦"), false, UNICODE_CHUNK_UNITS),
            [
                TextSegment::UnicodeChunk(prefix.encode_utf16().collect()),
                TextSegment::UnicodeChunk("📦".encode_utf16().collect())
            ]
        );
        let segs = split_text_segments("a\nb\r\nc\td—é", false, UNICODE_CHUNK_UNITS);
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
        let soft = split_text_segments("a\nb", true, UNICODE_CHUNK_UNITS);
        assert!(soft.contains(&TextSegment::ControlKey(36, K_CG_EVENT_FLAG_MASK_SHIFT)), "{soft:?}");
        let batched = split_text_segments(&"a".repeat(45), false, UNICODE_CHUNK_UNITS);
        assert_eq!(batched.len(), 3);
        assert_eq!(batched[0], TextSegment::UnicodeChunk("a".repeat(20).encode_utf16().collect()));
        assert_eq!(batched[1], TextSegment::UnicodeChunk("a".repeat(20).encode_utf16().collect()));
        assert_eq!(batched[2], TextSegment::UnicodeChunk("a".repeat(5).encode_utf16().collect()));
        assert_eq!(split_text_segments("ls", false, 1), [TextSegment::AsciiChar('l'), TextSegment::AsciiChar('s')]);
        assert!(goes_letter_by_letter("rm notes.txt\n"));
        for text in ["ok 👍", "two  spaces", &"long ".repeat(13)] {
            assert!(!goes_letter_by_letter(text), "{text}");
        }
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
        let pairs =
            super::deliver_text_events_for_test(payload, crate::protocol::DeliveryMode::Foreground, |_down, _up| {})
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
            crate::protocol::DeliveryMode::Foreground,
            |_down, _up| panic!("no key event may be emitted while Secure Input is active"),
        );
        assert_eq!(err.err().and_then(|e| e.refusal_code()), Some(crate::receipt::RefusalCode::SecureInput));

        let key_err =
            super::post_key_pair(std::process::id(), 0, crate::protocol::DeliveryMode::Foreground, 123, 0, None);
        assert_eq!(key_err.err().and_then(|e| e.refusal_code()), Some(crate::receipt::RefusalCode::SecureInput));
    }

    #[test]
    fn writing_a_field_directly_needs_it_unchanged_and_nothing_kept() {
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
    }
}
