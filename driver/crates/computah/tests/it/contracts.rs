//! Falsifying contract tests for receipts, lease fencing, snapshot pinning, and human-activity yield.

use crate::common;

use std::sync::Arc;
use std::sync::atomic::Ordering;

use computah::{
    ActRequest, ActionEffect, ActionKind, ActionTarget, ComputerEngine, DeliveryMode, ElementTarget, MouseButton,
    ReadbackEvidence, RefusalCode, StartRequest, StopRequest, SurfaceDriver, Typed,
};

use common::{HarnessDriver, start_and_observe};

fn start_req() -> StartRequest {
    StartRequest {
        session_id: "sess-1".to_string(),
        app_id: Some("com.example.notes".to_string()),
        pid: None,
        window_id: Some(42),
        permission_fingerprint: "fp-v2".to_string(),
        delivery_mode: DeliveryMode::Background,
        reset_user_stop: false,
    }
}

#[test]
fn a_receipt_cannot_claim_success_without_evidence_or_a_partial_that_delivered_nothing() {
    for bad in
        [r#"{"effect":"confirmed","evidence":[]}"#, r#"{"effect":"partial","delivered_count":0,"reason":"zero"}"#]
    {
        assert!(serde_json::from_str::<ActionEffect>(bad).is_err(), "{bad}");
    }
    let confirmed =
        ActionEffect::confirmed(ReadbackEvidence::CheckedFlipped { element_id: 7, before: false, after: true });
    assert_eq!(
        serde_json::to_string(&confirmed).unwrap_or_default(),
        r#"{"effect":"confirmed","evidence":[{"kind":"checked_flipped","element_id":7,"before":false,"after":true}]}"#
    );
    assert!(
        matches!(ActionEffect::partial(3, "cut short"), ActionEffect::Partial { delivered_count, .. } if delivered_count.get() == 3)
    );
    assert!(matches!(ActionEffect::partial(0, "none"), ActionEffect::Unverifiable { .. }));
}

#[test]
fn typing_is_confirmed_only_when_the_field_holds_the_old_text_and_the_new() {
    let judge =
        |kept, text, held: Option<&str>| Typed { kept, text }.judge(1, Some("old draft"), held.map(String::from));
    let noop = |e: ActionEffect| matches!(e, ActionEffect::SuspectedNoop { .. });
    let partial = |e: ActionEffect, n: u32| matches!(e, ActionEffect::Partial { delivered_count, .. } if delivered_count.get() == n);
    let reformat = |e: ActionEffect| matches!(e, ActionEffect::Unverifiable { delivery_uncertain: false, .. });
    assert!(judge(9, " more", Some("old draft more")).is_confirmed());
    assert!(judge(0, "x", Some("x")).is_confirmed());
    // Untouched, garbled, or with the old text gone: suspected_noop, which pauses a plan.
    for held in ["old draft", " more", "old draft mroe"] {
        assert!(noop(judge(9, " more", Some(held))), "{held}");
    }
    assert!(noop(judge(0, "Größe", Some("Görße"))), "garbled keys");
    // Cut short by maxlength: partial, which pauses a plan too.
    assert!(partial(judge(9, " more", Some("old draft mo")), 3));
    // The app reformatted it: unverifiable, never success, no pause.
    assert!(reformat(judge(9, " more", Some("old draft More"))));
    // A field that can no longer be read may hold the text or not.
    assert!(matches!(judge(9, " more", None), ActionEffect::Unverifiable { delivery_uncertain: true, .. }));
}

#[test]
fn a_changed_number_is_never_called_a_reformat() {
    let judge = |want: &str, held: &str| Typed { kept: 2, text: want }.judge(1, Some("x "), Some(format!("x {held}")));
    let reformat = |e: ActionEffect| matches!(e, ActionEffect::Unverifiable { .. });
    for (want, held) in [
        ("hello world", "Hello world"),
        ("\"quoted\" it's", "\u{201c}quoted\u{201d} it\u{2019}s"),
        ("well-known -- fact", "well\u{2013}known \u{2014} fact"),
        ("-500", "\u{2212}500"),
        ("5'10\"", "5\u{2032}10\u{2033}"),
    ] {
        assert!(reformat(judge(want, held)), "{want:?} -> {held:?}");
    }
    // A lost decimal point, sign or grouping, or a digit run split elsewhere, changes the value.
    for (want, held) in [
        ("1.5", "15"),
        ("-500", "500"),
        ("1,000", "1000"),
        ("1000", "1,000"),
        ("$1.50", "$150"),
        ("+5", "5"),
        ("5'10\"", "510"),
        ("555 123 4567", "5551 234 567"),
    ] {
        assert!(!reformat(judge(want, held)), "{want:?} -> {held:?}");
    }
}

#[test]
fn stale_snapshot_and_stale_element_refuse_without_dispatching() -> Result<(), String> {
    // Ring eviction (StaleSnapshot + handle release) lives in snapshot_and_calibration::snapshot_ring_evicts….
    let driver = HarnessDriver::new();
    let engine = ComputerEngine::new(Arc::clone(&driver) as Arc<dyn SurfaceDriver>);
    let (lease_id, _, snap_id, target) = start_and_observe(&engine)?;
    let r = engine.act(&ActRequest {
        lease_id,
        snapshot_id: snap_id,
        generation: None,
        permission_fingerprint: None,
        delivery_mode: None,
        tool_call_id: None,
        kind: ActionKind::TypeText {
            soft_line_breaks: false,
            target: Some(ElementTarget { element_id: target.element_id, element_token: "el-2-forged".to_string() }),
            text: "Updated".to_string(),
        },
    });
    assert_eq!(r.effect.refusal_code(), Some(RefusalCode::StaleElement));
    assert_eq!(driver.dispatched(), 0);
    Ok(())
}

#[test]
fn moved_window_refuses_action_before_dispatch() -> Result<(), String> {
    let driver = HarnessDriver::new();
    let engine = ComputerEngine::new(Arc::clone(&driver) as Arc<dyn SurfaceDriver>);
    let (lease_id, _, snap_id, target) = start_and_observe(&engine)?;

    if let Ok(mut b) = driver.window_bounds.lock() {
        b.x += 15.0;
    }

    // Semantic element target succeeds across a 15 pt window move (translating cached bounds).
    let semantic = engine.act(&ActRequest {
        lease_id: lease_id.clone(),
        snapshot_id: snap_id.clone(),
        generation: None,
        permission_fingerprint: None,
        delivery_mode: None,
        tool_call_id: None,
        kind: ActionKind::Click {
            held: None,
            target: ActionTarget::Element(target),
            button: MouseButton::Left,
            click_count: 1,
        },
    });
    assert_eq!(semantic.effect.refusal_code(), None);
    assert_eq!(driver.dispatched(), 1);

    // Explicit coordinate target refuses as WindowMoved after the 15 pt drift.
    let receipt = engine.act(&ActRequest {
        lease_id,
        snapshot_id: snap_id,
        generation: None,
        permission_fingerprint: None,
        delivery_mode: None,
        tool_call_id: None,
        kind: ActionKind::Click {
            held: None,
            target: ActionTarget::Point { x: 40.0, y: 40.0 },
            button: MouseButton::Left,
            click_count: 1,
        },
    });
    assert_eq!(receipt.effect.refusal_code(), Some(RefusalCode::WindowMoved));
    assert_eq!(driver.dispatched(), 1);
    Ok(())
}

#[test]
fn lease_fencing_permission_change_and_user_stop_memory() -> Result<(), String> {
    let driver = HarnessDriver::new();
    let engine = ComputerEngine::new(Arc::clone(&driver) as Arc<dyn SurfaceDriver>);
    let (lease_id, gen1, snap_id, target) = start_and_observe(&engine)?;

    let r = engine.act(&ActRequest {
        lease_id,
        snapshot_id: snap_id,
        generation: Some(gen1),
        permission_fingerprint: Some("fp-v2".to_string()),
        delivery_mode: None,
        tool_call_id: None,
        kind: ActionKind::TypeText { soft_line_breaks: false, target: Some(target), text: "Blocked".to_string() },
    });
    assert_eq!(r.effect.refusal_code(), Some(RefusalCode::LeaseRevoked));
    assert_eq!(driver.dispatched(), 0);

    let st2 = engine.start(&start_req()).map_err(|e| e.message)?;
    assert!(st2.generation > gen1);

    let stopped = engine
        .stop(&StopRequest {
            lease_id: st2.lease_id,
            reason: Some("user_clicked_stop".to_string()),
            user_initiated: true,
        })
        .map_err(|e| e.message)?;
    assert!(stopped.stopped);

    let retry = engine.start(&start_req());
    assert_eq!(retry.err().and_then(|e| e.refusal), Some(RefusalCode::LeaseRevoked));

    let st3 = engine.start(&StartRequest { reset_user_stop: true, ..start_req() }).map_err(|e| e.message)?;
    assert!(st3.generation > st2.generation);
    Ok(())
}

#[test]
fn human_activity_yield_aborts_and_returns_fresh_observe() -> Result<(), String> {
    let driver = HarnessDriver::new();
    let engine = ComputerEngine::new(Arc::clone(&driver) as Arc<dyn SurfaceDriver>);
    let (lease_id, _, snap_id, target) = start_and_observe(&engine)?;

    driver.human_active.store(true, Ordering::SeqCst);
    let receipt = engine.act(&ActRequest {
        lease_id,
        snapshot_id: snap_id.clone(),
        generation: None,
        permission_fingerprint: None,
        delivery_mode: None,
        tool_call_id: None,
        kind: ActionKind::TypeText {
            soft_line_breaks: false,
            target: Some(target),
            text: "Do not fight user".to_string(),
        },
    });
    assert_eq!(receipt.effect.refusal_code(), Some(RefusalCode::UserActive));
    assert_eq!(driver.dispatched(), 0);
    let fresh = receipt.fresh_observe.ok_or_else(|| "UserActive must include fresh_observe".to_string())?;
    assert_ne!(fresh.snapshot_id, snap_id);
    Ok(())
}

#[test]
fn list_windows_with_unknown_app_id_returns_empty_not_all_windows() -> Result<(), String> {
    let driver = HarnessDriver::new();
    let engine = ComputerEngine::new(Arc::clone(&driver) as Arc<dyn SurfaceDriver>);
    let all = engine
        .list_windows(&computah::WindowsRequest { lease_id: None, app_id: None, pid: None })
        .map_err(|e| e.message)?;
    assert!(!all.is_empty(), "sanity: harness exposes at least one window");
    let unknown = engine
        .list_windows(&computah::WindowsRequest {
            lease_id: None,
            app_id: Some("com.example.definitely-missing".to_string()),
            pid: None,
        })
        .map_err(|e| e.message)?;
    assert!(unknown.is_empty(), "unknown app_id must return empty window list, got {unknown:?}");
    Ok(())
}
