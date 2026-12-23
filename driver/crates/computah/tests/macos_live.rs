//! Checks that post events, take the keyboard or call key-focus SPIs on the Mac they run on, so all are `#[ignore]`d.
//! Run them on a Mac nobody is using: `cargo test --test macos_live -- --ignored --nocapture`.

use std::time::Instant;

use computah::platform::macos::focus::{drive_key_focus_claim_for_test, post_focus_event_for_test};
use computah::platform::macos::focus_tap::qualify_focus_tap_for_test;
use computah::platform::macos::tap_list::event_tap_rows;
use computah::{MacOsDriver, SurfaceDriver};

#[test]
#[ignore = "live arm64 qualification: calls CPSReleaseKeyFocus and posts NSEvent type-21 events to this test process"]
fn live_macos_arm64_key_focus_release_and_type21_focus_event_qualification() -> Result<(), String> {
    let t0 = Instant::now();
    let (released_via_tap, status) = drive_key_focus_claim_for_test()
        .ok_or_else(|| "own PSN lookup (GetProcessForPID) or 0xf102 claim event failed".to_string())?;
    let release_us = t0.elapsed().as_micros();
    assert!(released_via_tap, "0xf102 claim must route through the tap to a real CPSReleaseKeyFocus call");
    assert!(status.is_some(), "the status must come from the tap callback's own CPSReleaseKeyFocus call");

    let self_pid = i32::try_from(std::process::id()).map_err(|e| e.to_string())?;
    let t1 = Instant::now();
    let gained = post_focus_event_for_test(self_pid, true);
    let lost = post_focus_event_for_test(self_pid, false);
    let type21_us = t1.elapsed().as_micros();
    assert!(gained && lost, "NSEvent type-21 focus events must be created and posted without an ObjC exception");
    eprintln!(
        "[live:arm64-qualification] arch={} cps_release_status={status:?} release_us={release_us} type21_posted=({gained},{lost}) type21_us={type21_us}",
        std::env::consts::ARCH
    );
    Ok(())
}

#[test]
#[ignore = "engages the real HID foreground lock for a moment (non-self input is blocked meanwhile)"]
fn live_macos_foreground_hid_tap_keeps_keyboard_event_bits() -> Result<(), String> {
    const KEYS: u64 = (1 << 10) | (1 << 11);
    let driver = MacOsDriver::new();
    let listen_ok = driver.permissions().input_monitoring_trusted;
    let self_pid = i32::try_from(std::process::id()).map_err(|e| e.to_string())?;
    let t0 = Instant::now();
    let engaged = driver.enter_foreground("fg-live-mask", "live tap-mask qualification");
    let engage_us = t0.elapsed().as_micros();
    let rows = event_tap_rows().ok_or("CGGetEventTapList failed")?;
    driver.leave_foreground("fg-live-mask");
    let ours: Vec<_> = rows.iter().filter(|row| row.2 == self_pid).collect();
    eprintln!(
        "[live:hid-tap-mask] input_monitoring={listen_ok} engaged={} engage_us={engage_us} taps_total={} ours={ours:?}",
        engaged.is_ok(),
        rows.len()
    );
    match engaged {
        Ok(()) => assert!(
            ours.iter().any(|row| row.1 == 0 && row.3 == 0 && row.4 & KEYS == KEYS),
            "an engaged HID lock must be listed with its key down/up bits intact"
        ),
        Err(err) => assert!(!listen_ok, "engage may only fail without Input Monitoring: {}", err.message),
    }
    Ok(())
}

#[test]
#[ignore = "installs a brief annotated-session focus-guard event tap to verify key bits"]
fn live_macos_focus_tap_keeps_keyboard_event_bits() -> Result<(), String> {
    let driver = MacOsDriver::new();
    let listen_ok = driver.permissions().input_monitoring_trusted;
    let self_pid = std::process::id();
    let t0 = Instant::now();
    let started = qualify_focus_tap_for_test(self_pid, self_pid.saturating_add(1));
    let elapsed_us = t0.elapsed().as_micros();
    eprintln!("[live:focus-tap-mask] input_monitoring={listen_ok} started={started} elapsed_us={elapsed_us}");
    if listen_ok {
        assert!(started, "annotated-session focus tap must start with key down/up bits intact");
    }
    Ok(())
}
