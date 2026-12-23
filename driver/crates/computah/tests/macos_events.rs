//! What the driver decides about events and stamps on them. Nothing here reaches the screen, keyboard or pointer.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use computah::platform::macos::focus::{FocusTapDecision, MakeKeyOutcome, MakeKeyState, evaluate_focus_tap_event};
use computah::platform::macos::foreground::test_hid_tap_sequence;
use computah::platform::macos::input::{inspect_mouse_event_fields_for_test, next_mouse_event_number};
use computah::platform::macos::paste::qualify_private_pasteboard_for_test;
use computah::{DeliveryMode, MouseButton, Rect};

#[test]
fn escape_is_drained_and_only_our_own_input_passes() -> Result<(), String> {
    let self_pid = i64::from(std::process::id());
    let remote_tool_pid = self_pid + 77;
    let (key_down, key_up, key_a, key_esc) = (10u32, 11u32, 0u16, 0x35u16);

    let o = test_hid_tap_sequence(
        self_pid,
        &[
            (key_down, key_a, self_pid),          // 0: own synthetic key -> PASS
            (key_down, key_a, remote_tool_pid),   // 1: non-self synthetic key -> BLOCKED
            (key_down, key_a, 0),                 // 2: hardware non-Escape key -> BLOCKED
            (key_down, key_esc, remote_tool_pid), // 3: Escape from a remote/a11y tool -> revoke + swallow
            (key_down, key_a, 0),                 // 4: during drain other input flows to the user again
            (key_up, key_esc, remote_tool_pid),   // 5: paired Escape KEY_UP -> swallowed, drain ends
            (key_up, key_esc, 0),                 // 6: a second Escape KEY_UP is no longer swallowed
        ],
    )
    .ok_or_else(|| "test_hid_tap_sequence returned None".to_string())?;

    assert!(o[0].passed_through && !o[0].escape_triggered, "self-PID event must pass through");
    assert!(!o[1].passed_through && !o[1].escape_triggered, "non-self synthetic event must be blocked");
    assert!(!o[2].passed_through && !o[2].escape_triggered, "hardware non-Escape key must be swallowed");
    assert!(!o[3].passed_through, "Escape KEY_DOWN must be swallowed");
    assert!(o[3].escape_triggered && o[3].stop_triggered, "Escape from any non-self source must revoke");
    assert!(!o[2].fence_tripped && o[3].fence_tripped, "Escape trips the reservation's fence on the tap thread");
    assert!(o[3].draining, "Escape KEY_DOWN must enter the bounded Escape-only drain");
    assert!(o[4].passed_through, "non-Escape input must pass while draining");
    assert!(!o[5].passed_through && !o[5].draining, "paired Escape KEY_UP is swallowed and ends the drain");
    assert!(o[6].passed_through, "after the drain nothing else is swallowed");

    let hw = test_hid_tap_sequence(self_pid, &[(key_down, key_esc, 0)]).ok_or("hardware sequence failed")?;
    assert!(hw[0].escape_triggered && !hw[0].passed_through, "hardware Escape must also revoke");
    Ok(())
}

#[test]
fn a_private_pasteboard_keeps_its_count_and_zero_byte_markers() -> Result<(), String> {
    let (after_clear, after_write, markers_preserved) = qualify_private_pasteboard_for_test()?;
    assert_eq!(after_clear, after_write, "writeObjects: must not bump changeCount past clearContents");
    assert!(markers_preserved, "zero-byte ConcealedType/TransientType markers must survive snapshot + restore");
    Ok(())
}

#[test]
fn make_key_cooldown_mouse_event_fields_and_focus_tap_decisions() -> Result<(), String> {
    // MakeKeyState cooldown proof: left-click only, skips when AXFocusedWindow matches, waits cooldown otherwise.
    let state = MakeKeyState::new();
    let clicks = AtomicUsize::new(0);
    let first = state.ensure_key_with(
        500,
        true,
        Duration::from_millis(60),
        || false,
        |btn, count| {
            assert_eq!(btn, MouseButton::Left, "makeKey must send Left click, NEVER Middle");
            assert_eq!(count, 1);
            clicks.fetch_add(1, Ordering::SeqCst);
        },
    );
    assert_eq!(first, MakeKeyOutcome::Clicked { waited_cooldown: false, button: MouseButton::Left, click_count: 1 });
    assert_eq!(clicks.load(Ordering::SeqCst), 1);

    // Repeat makeKey when already focused -> skips click immediately!
    let skipped = state.ensure_key_with(
        500,
        true,
        Duration::from_millis(60),
        || true,
        |_, _| {
            clicks.fetch_add(1, Ordering::SeqCst);
        },
    );
    assert_eq!(skipped, MakeKeyOutcome::SkippedAlreadyFocused);
    assert_eq!(clicks.load(Ordering::SeqCst), 1);

    // Repeat makeKey when NOT focused within cooldown -> waits >= 60 ms to avoid titlebar double-click!
    let t0 = Instant::now();
    let waited = state.ensure_key_with(
        500,
        true,
        Duration::from_millis(60),
        || false,
        |btn, count| {
            assert_eq!(btn, MouseButton::Left);
            assert_eq!(count, 1);
            clicks.fetch_add(1, Ordering::SeqCst);
        },
    );
    let waited_ms = t0.elapsed().as_millis();
    assert_eq!(waited, MakeKeyOutcome::Clicked { waited_cooldown: true, button: MouseButton::Left, click_count: 1 });
    assert!(
        waited_ms >= 50,
        "makeKey cooldown must wait near interval to prevent double-click zoom, waited {waited_ms}ms"
    );
    assert_eq!(clicks.load(Ordering::SeqCst), 2);

    // Exact CGEvent fields: `7=3` ONLY on Background mouse, `51/91/92=wid`, monotonic paired `58=eventNumber`.
    let bounds = Rect { x: 100.0, y: 100.0, width: 800.0, height: 600.0 };
    let n1 = next_mouse_event_number();
    let n2 = next_mouse_event_number();
    assert!(n2 > n1, "mouse eventNumber must increase monotonically");

    let bg =
        inspect_mouse_event_fields_for_test(9876, bounds, 1, 0, (200.0, 200.0), Some(n1), DeliveryMode::Background)
            .ok_or_else(|| "failed to build background mouse CGEvent".to_string())?;
    assert_eq!(bg.field_7_subtype, 3, "Background mouse event must stamp field 7 = 3");
    assert_eq!(bg.field_41_source_pid, i64::from(std::process::id()));
    assert_eq!(bg.field_51_window_id, 9876, "Background mouse event must stamp field 51 = window_id");
    assert_eq!(bg.field_58_event_number, n1, "Background mouse event must stamp field 58 = eventNumber");
    assert_eq!(bg.field_0_mouse_event_number, n1, "mouse events must stamp public field 0 = kCGMouseEventNumber");
    assert_eq!(bg.field_91_under_pointer, 9876);
    assert_eq!(bg.field_92_can_handle, 9876);

    let fg =
        inspect_mouse_event_fields_for_test(9876, bounds, 1, 0, (200.0, 200.0), Some(n2), DeliveryMode::Foreground)
            .ok_or_else(|| "failed to build foreground mouse CGEvent".to_string())?;
    assert_ne!(fg.field_7_subtype, 3, "Foreground HID mouse event MUST NOT stamp field 7 = 3");
    assert_eq!(fg.field_41_source_pid, i64::from(std::process::id()));
    assert_eq!(fg.field_58_event_number, n2);
    assert_eq!(fg.field_0_mouse_event_number, n2);

    // Focus tap decision logic: 0xf102 -> CPSReleaseKeyFocus(claim), 0x4000 -> Swallow, stray key -> RedirectToUser.
    assert_eq!(
        evaluate_focus_tap_event(21, 0, 500, 0x0001_f102, 0x0000_0000_0000_1234, 900, 100, 900, 500),
        FocusTapDecision::ReleaseKeyFocus { claim: 0x1234 }
    );
    // High 32 bits non-zero -> must NOT release invalid claim token!
    assert_eq!(
        evaluate_focus_tap_event(21, 0, 500, 0xf102, 0x0000_0001_0000_1234, 900, 100, 900, 500),
        FocusTapDecision::Pass
    );
    assert_eq!(evaluate_focus_tap_event(21, 0, 500, 0x4000, 0, 900, 100, 900, 500), FocusTapDecision::Swallow);
    assert_eq!(
        evaluate_focus_tap_event(10, 0, 900, 0, 0, 0, 100, 900, 500),
        FocusTapDecision::RedirectToUser { user_pid: 500 }
    );
    assert_eq!(evaluate_focus_tap_event(10, 100, 900, 0, 0, 0, 100, 900, 500), FocusTapDecision::Pass);
    Ok(())
}
