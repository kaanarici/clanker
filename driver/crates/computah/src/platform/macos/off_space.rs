//! Windows on another macOS Space. `AXWindows` hides them, so the driver finds the window through a
//! handle remembered while it was on screen, or a bounded `_AXUIElementCreateWithRemoteToken` scan,
//! and accepts it only after the identity checks below. Actions there are element-only.

#![allow(unsafe_code, reason = "AX remote-token SPI and CFData construction")]

use std::collections::HashMap;
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::protocol::{ActionKind, ActionTarget, DeliveryMode, MouseButton, WindowInfo};
use crate::receipt::{ActionEffect, RefusalCode};

use super::ax_filters::{ax_element_pid, copy_ax_bool_or_int, copy_ax_string, set_ax_timeout_secs};
use super::capture::find_nonnegative_layer_window_by_id;
use super::cf_helpers::{ax_window_id, optional_spis, process_start_time, window_is_on_other_space};
use super::ffi::{CFDataCreate, CfRef};

const MAX_REMEMBERED: usize = 64;
const TOKEN_SCAN_BUDGET: Duration = Duration::from_millis(150);
const TOKEN_SCAN_MAX_IDS: u64 = 50_000;
/// Remote tokens are `pid: i32, 0: i32, 'coco': i32, element id: u64`, little-endian.
const TOKEN_MAGIC: i32 = 0x636f_636f;

struct Remembered {
    start: Option<(u64, u64)>,
    window: CfRef,
    seq: u64,
}

/// Insertion counter plus handles by `(pid, window_id)`.
type RememberedWindows = (u64, HashMap<(u32, u64), Remembered>);

fn remembered() -> &'static Mutex<RememberedWindows> {
    static CACHE: OnceLock<Mutex<RememberedWindows>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new((0, HashMap::new())))
}

/// Keep the AX window handle for `(pid, window_id)` so it can still be reached after a Space switch.
pub(super) fn remember(pid: u32, window_id: u64, window: &CfRef) {
    let Ok(mut guard) = remembered().lock() else {
        return;
    };
    let (seq, map) = &mut *guard;
    *seq += 1;
    if map.len() >= MAX_REMEMBERED
        && !map.contains_key(&(pid, window_id))
        && let Some(oldest) = map.iter().min_by_key(|(_, r)| r.seq).map(|(k, _)| *k)
    {
        map.remove(&oldest);
    }
    map.insert((pid, window_id), Remembered { start: process_start_time(pid), window: window.clone(), seq: *seq });
}

pub(super) fn forget_pid(pid: u32) {
    if let Ok(mut guard) = remembered().lock() {
        guard.1.retain(|(p, _), _| *p != pid);
    }
}

fn recall(pid: u32, window_id: u64) -> Option<CfRef> {
    let mut guard = remembered().lock().ok()?;
    let entry = guard.1.get(&(pid, window_id))?;
    if entry.start.is_some() && entry.start == process_start_time(pid) {
        return Some(entry.window.clone());
    }
    guard.1.remove(&(pid, window_id));
    None
}

/// What the identity checks read about one candidate AX window.
#[derive(Debug, Clone, Default)]
pub(super) struct Evidence {
    pub ax_pid: Option<u32>,
    pub ax_role: Option<String>,
    pub ax_window_id: Option<u64>,
    pub cg: Option<WindowInfo>,
    pub on_other_space: bool,
    pub minimized: Option<bool>,
}

/// Why `ev` does not prove `(pid, window_id)` is that app's window on another Space; `None` when it does.
/// The app's code identity is checked separately by every lease, observe and act.
#[must_use]
pub(super) fn identity_gap(pid: u32, window_id: u64, ev: &Evidence) -> Option<&'static str> {
    if ev.ax_pid != Some(pid) {
        return Some("the AX element belongs to another process");
    }
    if ev.ax_role.as_deref() != Some("AXWindow") {
        return Some("the AX element is not a window");
    }
    if ev.ax_window_id != Some(window_id) {
        return Some("the AX window has a different window id");
    }
    let Some(cg) = ev.cg.as_ref().filter(|w| w.window_id == window_id && w.pid == pid && w.layer == 0) else {
        return Some("the window list doesn't show this app's standard window with that id");
    };
    if cg.on_screen || !ev.on_other_space {
        return Some("the window is not on another Space");
    }
    if ev.minimized != Some(false) {
        return Some("the window is minimized or its state is unreadable");
    }
    None
}

fn read_evidence(window_id: u64, el: &CfRef, cg: &WindowInfo) -> Evidence {
    set_ax_timeout_secs(el.as_ptr(), 0.1);
    Evidence {
        ax_pid: ax_element_pid(el.as_ptr()),
        ax_role: copy_ax_string(el.as_ptr(), "AXRole"),
        ax_window_id: ax_window_id(el.as_ptr()),
        cg: Some(cg.clone()),
        on_other_space: window_is_on_other_space(window_id),
        minimized: copy_ax_bool_or_int(el.as_ptr(), "AXMinimized"),
    }
}

fn remote_token(pid: i32, element_id: u64) -> [u8; 20] {
    let mut token = [0u8; 20];
    token[0..4].copy_from_slice(&pid.to_le_bytes());
    token[8..12].copy_from_slice(&TOKEN_MAGIC.to_le_bytes());
    token[12..20].copy_from_slice(&element_id.to_le_bytes());
    token
}

/// Scan the app's AX element ids for the `AXWindow` whose window id is `window_id`, within `budget`.
/// Finds only windows some AX client has seen before; a never-shown window stays unreachable.
fn scan_remote_tokens(pid: u32, window_id: u64, budget: Duration) -> Option<CfRef> {
    let create = optional_spis().ax_create_with_remote_token?;
    let pid_i32 = i32::try_from(pid).ok()?;
    let started = Instant::now();
    for element_id in 0..TOKEN_SCAN_MAX_IDS {
        if started.elapsed() >= budget {
            break;
        }
        let token = remote_token(pid_i32, element_id);
        // SAFETY: `token` is 20 live bytes; CFDataCreate copies them into an owned CFData.
        let Some(data) = CfRef::from_owned(unsafe { CFDataCreate(ptr::null(), token.as_ptr(), 20) }) else {
            continue;
        };
        // SAFETY: private AX SPI taking a CFData remote token and returning an owned AXUIElementRef or NULL.
        let Some(el) = CfRef::from_owned(unsafe { create(data.as_ptr()) }) else {
            continue;
        };
        set_ax_timeout_secs(el.as_ptr(), 0.05);
        if ax_window_id(el.as_ptr()) == Some(window_id)
            && copy_ax_string(el.as_ptr(), "AXRole").as_deref() == Some("AXWindow")
        {
            return Some(el);
        }
    }
    None
}

/// The AX window for `(pid, window_id)` when it sits on another Space, proven by [`identity_gap`],
/// with its window-list record marked `off_space`. `None` for on-screen, closed or unprovable windows.
pub(super) fn resolve(pid: u32, window_id: u64) -> Option<(CfRef, WindowInfo)> {
    let cg = find_nonnegative_layer_window_by_id(pid, window_id).ok().flatten().filter(|w| !w.on_screen)?;
    if !window_is_on_other_space(window_id) {
        return None;
    }
    let proven = |el: CfRef| identity_gap(pid, window_id, &read_evidence(window_id, &el, &cg)).is_none().then_some(el);
    let el = recall(pid, window_id)
        .and_then(proven)
        .or_else(|| scan_remote_tokens(pid, window_id, TOKEN_SCAN_BUDGET).and_then(proven))?;
    remember(pid, window_id, &el);
    Some((el, WindowInfo { off_space: true, minimized: false, ..cg }))
}

/// True when `(pid, window_id)` is that app's window and sits only on Spaces no display shows.
#[must_use]
pub(super) fn is_off_space(pid: u32, window_id: u64) -> bool {
    find_nonnegative_layer_window_by_id(pid, window_id)
        .ok()
        .flatten()
        .is_some_and(|w| !w.on_screen && window_is_on_other_space(window_id))
}

/// True when `kind` names a control instead of a point.
fn names_control(kind: &ActionKind) -> bool {
    let control = |target: &ActionTarget| matches!(target, ActionTarget::Element(_));
    match kind {
        ActionKind::Click { target, .. }
        | ActionKind::Hover { target }
        | ActionKind::ChooseOption { target, .. }
        | ActionKind::Scroll { target, .. } => control(target),
        ActionKind::TypeText { target, .. } | ActionKind::PressKey { target, .. } => target.is_some(),
        ActionKind::Drag { from, via, to } => control(from) || control(to) || via.iter().any(control),
    }
}

/// The refusal for an action its window can't take, or `None` when it may run. On this desktop everything aims at a
/// point. On another one a point can't be hit-tested and coming to the front would switch the user's desktop, so there a
/// control is named and acted on in the background, and a pointer is refused by `fence::check_pointer_on_space`.
#[must_use]
pub(super) fn action_refusal(
    kind: &ActionKind,
    mode: DeliveryMode,
    off_space: bool,
    is_menu_snapshot: bool,
) -> Option<ActionEffect> {
    if !off_space {
        return (!is_menu_snapshot && names_control(kind)).then(|| {
            ActionEffect::refused(
                RefusalCode::StaleSnapshot,
                "the window is on this desktop, where actions aim at a point; look at it again",
            )
        });
    }
    let what = match kind {
        _ if mode == DeliveryMode::Foreground => "foreground delivery (it would switch the user's desktop)",
        ActionKind::ChooseOption { .. } => "picking from a pop-up",
        ActionKind::Hover { .. } => "hovering",
        ActionKind::Drag { .. } => "dragging",
        ActionKind::PressKey { target: Some(_), .. } => "a key aimed at a control",
        ActionKind::Click { target: ActionTarget::Point { .. }, .. } => "a click at a point",
        ActionKind::Scroll { target: ActionTarget::Point { .. }, .. } => "a scroll at a point",
        ActionKind::Click { button: MouseButton::Left, click_count: 1, held: None, .. }
        | ActionKind::Scroll { .. }
        | ActionKind::TypeText { .. }
        | ActionKind::PressKey { .. } => return None,
        ActionKind::Click { .. } => "a double, right or held click",
    };
    Some(ActionEffect::refused(
        RefusalCode::OffSpace,
        format!("{what} can't reach a window on another desktop; open the app first"),
    ))
}

#[cfg(test)]
mod tests {
    use super::{Evidence, action_refusal, identity_gap, remote_token};
    use crate::protocol::{
        ActionKind, ActionTarget, DeliveryMode, ElementTarget, MouseButton, Rect, ScrollDirection, WindowInfo,
    };
    use crate::receipt::RefusalCode;

    fn proven(pid: u32, wid: u64) -> Evidence {
        Evidence {
            ax_pid: Some(pid),
            ax_role: Some("AXWindow".into()),
            ax_window_id: Some(wid),
            cg: Some(WindowInfo {
                window_id: wid,
                pid,
                title: "Doc".into(),
                bounds: Rect { x: 0.0, y: 0.0, width: 800.0, height: 600.0 },
                focused: false,
                selectable: true,
                minimized: true,
                off_space: false,
                on_screen: false,
                layer: 0,
            }),
            on_other_space: true,
            minimized: Some(false),
        }
    }

    #[test]
    fn identity_needs_every_check() {
        assert_eq!(identity_gap(42, 7, &proven(42, 7)), None);
        type Mutation = Box<dyn Fn(&mut Evidence)>;
        let cases: Vec<(&str, Mutation)> = vec![
            ("other pid", Box::new(|e| e.ax_pid = Some(43))),
            ("no pid", Box::new(|e| e.ax_pid = None)),
            ("not a window", Box::new(|e| e.ax_role = Some("AXSheet".into()))),
            ("other window id", Box::new(|e| e.ax_window_id = Some(8))),
            ("no window id", Box::new(|e| e.ax_window_id = None)),
            ("missing from list", Box::new(|e| e.cg = None)),
            ("list pid differs", Box::new(|e| e.cg.as_mut().map_or((), |c| c.pid = 43))),
            ("panel layer", Box::new(|e| e.cg.as_mut().map_or((), |c| c.layer = 3))),
            ("on screen", Box::new(|e| e.cg.as_mut().map_or((), |c| c.on_screen = true))),
            ("no Space or closed", Box::new(|e| e.on_other_space = false)),
            ("minimized", Box::new(|e| e.minimized = Some(true))),
            ("minimized unknown", Box::new(|e| e.minimized = None)),
        ];
        for (name, mutate) in cases {
            let mut ev = proven(42, 7);
            mutate(&mut ev);
            assert!(identity_gap(42, 7, &ev).is_some(), "{name} must not prove identity");
        }
    }

    #[test]
    fn remote_token_layout_matches_the_ax_runtime() {
        let token = remote_token(0x0102_0304, 0x1122_3344_5566_7788);
        assert_eq!(&token[0..4], &[4, 3, 2, 1]);
        assert_eq!(&token[4..8], &[0, 0, 0, 0]);
        assert_eq!(&token[8..12], b"ococ");
        assert_eq!(&token[12..20], &[0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11]);
    }

    #[test]
    fn only_element_actions_run_off_space() {
        let el = || ElementTarget { element_id: 3, element_token: "el-3-x".into() };
        let pt = || ActionTarget::Point { x: 10.0, y: 10.0 };
        let click = |target| ActionKind::Click { target, button: MouseButton::Left, click_count: 1, held: None };
        let refused = [
            click(pt()),
            ActionKind::Hover { target: ActionTarget::Element(el()) },
            ActionKind::Drag { from: ActionTarget::Element(el()), via: Vec::new(), to: pt() },
            ActionKind::Scroll { target: pt(), direction: ScrollDirection::Down, amount: 3.0 },
            ActionKind::ChooseOption { target: ActionTarget::Element(el()), value: "Green".into() },
            ActionKind::PressKey { chord: "enter".into(), key_code: None, target: Some(el()) },
            ActionKind::Click {
                target: ActionTarget::Element(el()),
                button: MouseButton::Left,
                click_count: 2,
                held: None,
            },
            ActionKind::Click {
                target: ActionTarget::Element(el()),
                button: MouseButton::Right,
                click_count: 1,
                held: None,
            },
        ];
        for kind in &refused {
            let eff = action_refusal(kind, DeliveryMode::Background, true, false);
            assert!(format!("{eff:?}").contains("open the app first"), "{kind:?}");
            assert_eq!(eff.and_then(|e| e.refusal_code()), Some(RefusalCode::OffSpace), "{kind:?}");
        }
        let allowed = [
            click(ActionTarget::Element(el())),
            ActionKind::TypeText { text: "hi".into(), soft_line_breaks: false, target: Some(el()) },
            ActionKind::PressKey { chord: "enter".into(), key_code: None, target: None },
            ActionKind::Scroll { target: ActionTarget::Element(el()), direction: ScrollDirection::Down, amount: 3.0 },
        ];
        for kind in &allowed {
            assert!(action_refusal(kind, DeliveryMode::Background, true, false).is_none(), "{kind:?}");
            let fg = action_refusal(kind, DeliveryMode::Foreground, true, false);
            assert_eq!(fg.and_then(|e| e.refusal_code()), Some(RefusalCode::OffSpace), "foreground {kind:?}");
        }
        // On this desktop it is the other way round: points act, and a named control never does (except on-space menus).
        for mode in [DeliveryMode::Background, DeliveryMode::Foreground] {
            for kind in refused.iter().chain(&allowed) {
                let aims_at_a_point = !format!("{kind:?}").contains("element_token");
                let eff = action_refusal(kind, mode, false, false).and_then(|e| e.refusal_code());
                assert_eq!(eff, (!aims_at_a_point).then_some(RefusalCode::StaleSnapshot), "{mode:?} {kind:?}");
            }
            assert!(action_refusal(&click(ActionTarget::Element(el())), mode, false, true).is_none());
        }
    }
}
