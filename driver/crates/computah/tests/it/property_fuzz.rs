//! Thousands of random inputs, the same ones every run, against the pure rules: shortcuts and their aliases, and characters
//! that hide in labels.

use computah::DeliveryMode;
use computah::policy::{
    blocked_app_reason, is_clipboard_key_chord, normalize_key_chord, plain_label, refused_key_chord,
    refused_key_chord_in_mode,
};

/// Fast deterministic SplitMix64 PRNG so every fuzz failure is 100% reproducible.
struct Rng(u64);

impl Rng {
    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn usize(&mut self, bound: usize) -> usize {
        if bound == 0 { 0 } else { (self.next_u64() as usize) % bound }
    }

    fn bool(&mut self) -> bool {
        (self.next_u64() & 1) == 1
    }
}

#[test]
fn fuzz_key_chord_normalization_idempotence_and_bypass_resistance() {
    let mut rng = Rng(0xC0DE_5AFE_0002);
    let mod_aliases = [
        ("ctrl", &["ctrl", "Control", "CONTROL_L", "control_r", "  Ctrl  "][..]),
        ("alt", &["alt", "Option", "ALT_L", "alt_r", " option "][..]),
        ("shift", &["shift", "SHIFT_L", "Shift_R", "  shift  "][..]),
        ("cmd", &["cmd", "Command", "META", "super", "Super_L", "Super_R", "Win"][..]),
    ];

    // 1. Blocked chords must NEVER be bypassed by modifier reordering, aliasing, casing, or whitespace.
    let blocked_specs: &[(&[usize], &[&str])] = &[
        (&[3], &["tab", "Tab", "space", " "]),
        (&[0, 3], &["q", "Q", "power"]),
        (&[0, 1], &["delete", "Del", "DELETE"]),
        (&[2, 3], &["backspace", "delete", "Del"]),
    ];
    for _ in 0..2_000 {
        let (mod_idxs, keys) = blocked_specs[rng.usize(blocked_specs.len())];
        let mut chosen: Vec<&str> = mod_idxs
            .iter()
            .map(|&mi| {
                let pool = mod_aliases[mi].1;
                pool[rng.usize(pool.len())]
            })
            .collect();
        // Occasionally duplicate a modifier alias and shuffle order.
        if rng.bool() && !chosen.is_empty() {
            chosen.push(chosen[0]);
        }
        for i in (1..chosen.len()).rev() {
            let j = rng.usize(i + 1);
            chosen.swap(i, j);
        }
        let key = keys[rng.usize(keys.len())];
        if key == " " {
            continue;
        }
        let raw = format!("{}+{key}", chosen.join("+"));
        assert!(refused_key_chord(&raw).is_some(), "bypassed global blocked chord with alias permutation: {raw:?}");
        assert!(
            refused_key_chord_in_mode(&raw, DeliveryMode::Foreground).is_some(),
            "bypassed foreground blocked chord: {raw:?}"
        );
        assert!(
            refused_key_chord_in_mode(&raw, DeliveryMode::Background).is_some(),
            "bypassed background blocked chord: {raw:?}"
        );
    }

    // 2. Clipboard chords must NEVER be bypassed by aliases, and Control chords are not clipboard chords.
    for _ in 0..1_500 {
        let key = ["c", "C", "x", "X", "v", "V"][rng.usize(6)];
        let cmd_alias = mod_aliases[3].1[rng.usize(mod_aliases[3].1.len())];
        let ctrl_alias = mod_aliases[0].1[rng.usize(mod_aliases[0].1.len())];
        let extra = if rng.bool() {
            format!("{}+", mod_aliases[2].1[rng.usize(mod_aliases[2].1.len())])
        } else {
            String::new()
        };
        let cmd_chord = format!("{extra}{cmd_alias}+{key}");
        assert!(is_clipboard_key_chord(&cmd_chord), "missed {cmd_chord:?}");
        let ctrl_chord = format!("{extra}{ctrl_alias}+{key}");
        assert!(!is_clipboard_key_chord(&ctrl_chord), "{ctrl_chord:?} is not a clipboard chord");

        // Idempotence of normalize_key_chord
        let Ok(norm1) = normalize_key_chord(&cmd_chord) else {
            panic!("expected valid chord: {cmd_chord:?}");
        };
        let Ok(norm2) = normalize_key_chord(&norm1) else {
            panic!("expected idempotent chord: {norm1:?}");
        };
        assert_eq!(norm1, norm2);
    }
}

#[test]
fn fuzz_plain_label_strips_bidi_and_invisible_spoofing() {
    let mut rng = Rng(0xC0DE_5AFE_0003);
    let poisons = [
        '\u{0000}',
        '\u{0007}',
        '\u{001B}',
        '\u{007F}',
        '\u{0085}',
        '\u{00AD}',
        '\u{034F}',
        '\u{061C}',
        '\u{200B}',
        '\u{200C}',
        '\u{200D}',
        '\u{200E}',
        '\u{200F}',
        '\u{202A}',
        '\u{202E}',
        '\u{2060}',
        '\u{FEFF}',
        '\u{E0001}',
        '\u{E0041}',
        '\u{E007F}',
    ];
    let normal = ['a', 'Z', '0', ' ', '\t', '\n', 'é', '🚀', '中', '-', '_'];

    for _ in 0..2_000 {
        let len = rng.usize(120);
        let mut s = String::new();
        for _ in 0..len {
            if rng.bool() {
                s.push(poisons[rng.usize(poisons.len())]);
            } else {
                s.push(normal[rng.usize(normal.len())]);
            }
        }
        let max_chars = rng.usize(40);
        let clean = plain_label(&s, max_chars);
        assert!(clean.chars().count() <= max_chars, "exceeded max_chars={max_chars}: {clean:?}");
        assert_eq!(clean, clean.trim(), "leading/trailing whitespace leaked: {clean:?}");
        assert!(!clean.contains("  "), "uncollapsed double space leaked: {clean:?}");
        for ch in clean.chars() {
            assert!(!poisons.contains(&ch), "stripped spoof char U+{:04X} leaked into {clean:?}", ch as u32);
        }
    }
}

#[test]
fn fuzz_blocked_apps_exe_and_case_bypass_resistance() {
    let mut rng = Rng(0xC0DE_5AFE_0004);
    let sensitive = [
        "1password",
        "bitwarden",
        "keepassxc",
        "keychainaccess",
        "com.apple.keychainaccess",
        "securityagent",
        "computah",
    ];
    for _ in 0..1_000 {
        let base = sensitive[rng.usize(sensitive.len())];
        let mut mutated: String =
            base.chars().map(|c| if rng.bool() { c.to_ascii_uppercase() } else { c.to_ascii_lowercase() }).collect();
        if rng.bool() {
            let pid = 1 + rng.usize(65_000);
            mutated.push_str(&format!("#{pid}"));
        }
        if rng.bool() {
            mutated = format!("  {mutated}  ");
        }
        assert!(blocked_app_reason(&mutated).is_some(), "blocked app bypassed with mutation {mutated:?}");
    }
}
