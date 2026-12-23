//! Tests for the security policy and the pure planners.

use computah::platform::planner::{compute_downscale_dimensions, compute_scale_factors};
use computah::policy::{
    blocked_app_reason, is_clipboard_key_chord, is_password_node, is_sensitive_field_label, normalize_key_chord,
    refused_key_chord, refused_key_chord_in_mode,
};
use computah::{DeliveryMode, Rect};

#[test]
fn policy_blocks_sensitive_apps_chords_and_strips_bidi_spoofing() {
    // Safety floor: computah itself, password managers, and OS auth/lock prompts stay hard-blocked.
    assert!(blocked_app_reason("computah").is_some());
    assert!(blocked_app_reason("computah-driver").is_some());
    assert!(blocked_app_reason("com.1password.1password").is_some());
    assert!(blocked_app_reason("com.keepersecurity.keeper").is_some());
    assert!(blocked_app_reason("com.siber.roboform").is_some());
    assert!(blocked_app_reason("com.hicknhacksoftware.macpass").is_some());
    assert!(blocked_app_reason("enpass").is_some());
    assert!(blocked_app_reason("com.apple.SecurityAgent").is_some());
    assert!(blocked_app_reason("com.apple.keychainaccess").is_some());
    // Passphrase prompts (GnuPG pinentry, ssh-askpass) are blocked like password managers.
    for prompt in [
        "pinentry",
        "pinentry-qt",
        "org.gpgtools.pinentry-mac",
        "ssh-askpass",
    ] {
        assert!(blocked_app_reason(prompt).is_some(), "{prompt} must be blocked");
    }
    // Normal apps (including System Settings, browsers, editors, terminals) are NOT hard-blocked.
    assert!(blocked_app_reason("com.apple.SystemSettings").is_none());
    assert!(blocked_app_reason("com.google.Chrome").is_none());
    assert!(blocked_app_reason("com.apple.Safari").is_none());
    assert!(blocked_app_reason("com.apple.Terminal").is_none());
    assert!(blocked_app_reason("com.microsoft.VSCode").is_none());
    assert!(blocked_app_reason("com.apple.Notes").is_none());

    assert_eq!(normalize_key_chord("Super_L + Shift_L + a").ok().as_deref(), Some("shift+cmd+a"));
    assert!(refused_key_chord("Control+Super_L+q").is_some());
    assert!(refused_key_chord("Ctrl+Alt+Delete").is_some());
    assert!(refused_key_chord("Super_L+q").is_none());
    assert!(refused_key_chord("Super_L+k").is_none());
    assert!(refused_key_chord("Super_L+backspace").is_none());
    // cmd+l is every browser's address bar.
    assert!(refused_key_chord("cmd+l").is_none());
    assert!(refused_key_chord("cmd+tab").is_some());
    assert!(is_clipboard_key_chord("cmd+v"));
    assert!(!is_clipboard_key_chord("ctrl+c"));
    // Clipboard chords are refused in background mode, allowed in explicit foreground mode.
    assert!(refused_key_chord_in_mode("Command+V", DeliveryMode::Background).is_some());
    assert!(refused_key_chord_in_mode("Command+V", DeliveryMode::Foreground).is_none());
    assert!(refused_key_chord_in_mode("Ctrl+C", DeliveryMode::Background).is_none());

    assert!(is_password_node("AXSecureTextField", false));
    assert!(is_password_node("AXTextField", true));
    assert!(!is_password_node("AXTextField", false));
    assert!(is_sensitive_field_label("One-Time Code"));
    assert!(is_sensitive_field_label("Credit Card Number"));
    assert!(is_sensitive_field_label("Passwort"));
    assert!(is_sensitive_field_label("Mot de passe"));
    assert!(is_sensitive_field_label("Contraseña"));
    assert!(is_sensitive_field_label("Seed phrase"));
    // Cyrillic 'а' homoglyph in "Pаssword"
    assert!(is_sensitive_field_label("P\u{0430}ssword"));
    assert!(!is_sensitive_field_label("Search query"));
    assert!(!is_sensitive_field_label("Submit"));
    // "pin" is sensitive only as a PIN-code field, never as a pin/unpin control.
    for benign in ["Pin", "Map Pin", "Pin to top", "Pin message", "Unpin tab", "Drop pin"] {
        assert!(!is_sensitive_field_label(benign), "{benign:?} must not be sensitive");
    }
    for pin in [
        "PIN code",
        "Enter PIN",
        "Card PIN",
        "Security PIN",
        "4-digit PIN",
        "ATM PIN",
        "Verification PIN",
        "PIN number",
    ] {
        assert!(is_sensitive_field_label(pin), "{pin:?} must stay sensitive");
    }
}

#[test]
fn downscale_and_scale_factor_math_preserves_aspect_ratio() {
    assert_eq!(compute_downscale_dimensions(3560, 2220, 1440), (1440, 898));
    assert_eq!(compute_downscale_dimensions(800, 600, 1440), (800, 600));
    let (sx, sy) = compute_scale_factors(Rect { x: 0.0, y: 0.0, width: 1780.0, height: 1110.0 }, 1440, 898);
    assert!((sx - sy).abs() < 0.01);
}

#[test]
fn foreground_target_allows_same_pid_overlays_and_sheets_but_rejects_siblings_and_foreign_apps() {
    use computah::platform::planner::{WindowOverlayRecord, is_same_pid_foreground_target};
    let bounds = Rect { x: 100.0, y: 100.0, width: 400.0, height: 300.0 };
    let above = vec![
        WindowOverlayRecord { window_id: 201, owner_pid: 500, layer: 3, bounds },
        WindowOverlayRecord { window_id: 202, owner_pid: 500, layer: 0, bounds },
        WindowOverlayRecord { window_id: 203, owner_pid: 999, layer: 3, bounds },
    ];
    let sheets = [204u64];

    // Exact match.
    assert!(is_same_pid_foreground_target(500, 100, Some((500, 100)), &above, &sheets));
    // Same-PID floating panel / popover / menu (`layer > 0`) above leased window.
    assert!(is_same_pid_foreground_target(500, 100, Some((500, 201)), &above, &sheets));
    // Same-PID attached sheet (even at `layer == 0`).
    assert!(is_same_pid_foreground_target(500, 100, Some((500, 204)), &above, &sheets));
    // Unrelated same-PID layer-0 sibling window MUST still be rejected.
    assert!(!is_same_pid_foreground_target(500, 100, Some((500, 202)), &above, &sheets));
    // Foreign-PID window (even at `layer > 0`) MUST always be rejected.
    assert!(!is_same_pid_foreground_target(500, 100, Some((999, 203)), &above, &sheets));
    // Missing topmost window fails closed.
    assert!(!is_same_pid_foreground_target(500, 100, None, &above, &sheets));
}

#[test]
fn punctuation_key_chords_normalize_and_are_permitted() {
    assert_eq!(normalize_key_chord("cmd+,").as_deref(), Ok("cmd+,"));
    assert_eq!(normalize_key_chord("Command+comma").as_deref(), Ok("cmd+,"));
    assert_eq!(normalize_key_chord("cmd+.").as_deref(), Ok("cmd+."));
    assert_eq!(normalize_key_chord("cmd+-").as_deref(), Ok("cmd+-"));
    assert_eq!(normalize_key_chord("cmd+=").as_deref(), Ok("cmd+="));
    assert_eq!(normalize_key_chord("cmd+[").as_deref(), Ok("cmd+["));
    assert_eq!(normalize_key_chord("cmd+]").as_deref(), Ok("cmd+]"));
    assert_eq!(normalize_key_chord("cmd+/").as_deref(), Ok("cmd+/"));
    assert_eq!(normalize_key_chord("ctrl+grave").as_deref(), Ok("ctrl+`"));
    assert!(refused_key_chord("cmd+,").is_none());
    // W3C key names and shifted punctuation.
    for (raw, want) in [
        ("ArrowDown", "down"),
        ("shift+ArrowRight", "shift+right"),
        ("*", "shift+8"),
        ("asterisk", "shift+8"),
        ("+", "shift+="),
        ("cmd++", "shift+cmd+="),
        ("?", "shift+/"),
        (" ", "space"),
        ("Enter", "return"),
    ] {
        assert_eq!(normalize_key_chord(raw).as_deref(), Ok(want), "{raw:?}");
    }
}
