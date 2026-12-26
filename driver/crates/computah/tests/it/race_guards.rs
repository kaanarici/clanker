//! What happens when a stop, an Escape or a replacement races an action.

use crate::common;

use std::sync::Arc;
use std::sync::atomic::Ordering;

use computah::{
    ActRequest, ActionKind, ActionTarget, ComputerEngine, DeliveryMode, ForegroundRequest, RefusalCode, StartRequest,
    StopRequest, SurfaceDriver,
};

use common::{HarnessDriver, start_and_observe, start_req};

fn drag(lease: &str, generation: u64, snap: &str, mode: Option<DeliveryMode>) -> ActRequest {
    ActRequest {
        lease_id: lease.to_string(),
        snapshot_id: snap.to_string(),
        generation: Some(generation),
        permission_fingerprint: Some("fp-v1".to_string()),
        delivery_mode: mode,
        kind: ActionKind::Drag {
            via: Vec::new(),
            from: ActionTarget::Point { x: 100.0, y: 200.0 },
            to: ActionTarget::Point { x: 300.0, y: 250.0 },
        },
    }
}

/// Stops `lease` as the person would, from inside the driver.
fn stops(engine: &Arc<ComputerEngine>, lease: &str) -> common::Race {
    let (engine, lease_id) = (Arc::downgrade(engine), lease.to_string());
    Box::new(move || {
        if let Some(engine) = engine.upgrade() {
            drop(engine.stop(&StopRequest { lease_id, reason: None, user_initiated: true }));
        }
    })
}

#[test]
fn a_stop_mid_action_trips_the_fence_and_never_returns_success() -> Result<(), String> {
    let d = HarnessDriver::new();
    let e = Arc::new(ComputerEngine::new(Arc::clone(&d) as Arc<dyn SurfaceDriver>));
    let (lease, generation, snap, _) = start_and_observe(&e)?;
    *d.during_action.lock().map_err(|err| err.to_string())? = Some(stops(&e, &lease));

    let receipt = e.act(&drag(&lease, generation, &snap, None));
    assert!(d.fence_seen_revoked.load(Ordering::SeqCst), "driver must observe the fence trip mid-action");
    assert_eq!(receipt.effect.refusal_code(), Some(RefusalCode::LeaseRevoked));
    assert!(receipt.non_replayable_id.is_some(), "input may have been posted: the marker must stay attached");
    assert_eq!(e.leases().0, 0);
    Ok(())
}

#[test]
fn escape_mid_foreground_action_trips_fence_and_releases_lock() -> Result<(), String> {
    let d = HarnessDriver::new();
    let e = ComputerEngine::new(Arc::clone(&d) as Arc<dyn SurfaceDriver>);
    let (lease, generation, snap, _) = start_and_observe(&e)?;
    let fg = e
        .foreground(&ForegroundRequest {
            lease_id: lease.clone(),
            reason: "drag".to_string(),
            ..ForegroundRequest::default()
        })
        .map_err(|err| err.message)?;
    if let Ok(mut g) = d.escape_during_action.lock() {
        *g = Some(fg.foreground_id.clone());
    }

    let receipt = e.act(&drag(&lease, generation, &snap, Some(DeliveryMode::Foreground)));
    assert!(d.fence_seen_revoked.load(Ordering::SeqCst));
    assert_eq!(receipt.effect.refusal_code(), Some(RefusalCode::LeaseRevoked));
    assert_eq!(e.leases().1, None);
    assert_eq!(HarnessDriver::list(&d.left_ids), vec![fg.foreground_id], "teardown is keyed by the foreground_id");
    Ok(())
}

#[test]
fn a_stop_while_the_foreground_engages_never_leaks_the_native_lock() -> Result<(), String> {
    let d = HarnessDriver::new();
    let e = Arc::new(ComputerEngine::new(Arc::clone(&d) as Arc<dyn SurfaceDriver>));
    let (lease, _, _, _) = start_and_observe(&e)?;
    *d.during_enter.lock().map_err(|err| err.to_string())? = Some(stops(&e, &lease));

    let res = e.foreground(&ForegroundRequest {
        lease_id: lease,
        reason: "race".to_string(),
        ..ForegroundRequest::default()
    });
    assert_eq!(res.err().and_then(|err| err.refusal), Some(RefusalCode::LeaseRevoked), "must be refused, not active");
    let entered = HarnessDriver::list(&d.entered_ids);
    assert_eq!(entered.len(), 1);
    assert!(
        HarnessDriver::list(&d.left_ids).contains(&entered[0]),
        "the native lock engaged for the revoked reservation must be torn down by its foreground_id"
    );
    assert_eq!(e.leases().1, None);
    Ok(())
}

#[test]
fn replacing_a_lease_tells_the_driver_the_old_one_stopped() -> Result<(), String> {
    let d = HarnessDriver::new();
    let e = ComputerEngine::new(Arc::clone(&d) as Arc<dyn SurfaceDriver>);
    let start =
        |reset| StartRequest { reset_user_stop: reset, ..start_req("sess-1", "com.example.notes", Some(42), "fp-v1") };
    let first = e.start(&start(false)).map_err(|err| err.message)?;
    let second = e.start(&start(false)).map_err(|err| err.message)?;
    assert_ne!(first.lease_id, second.lease_id);
    assert!(second.generation > first.generation);
    assert_eq!(
        HarnessDriver::list(&d.stopped_leases),
        vec![first.lease_id],
        "replaced lease must get on_lease_stopped"
    );
    assert_eq!(e.leases().0, 1);
    Ok(())
}

#[test]
fn mid_action_fence_revocation_preserves_partial_delivery_and_drag_caps_via() -> Result<(), String> {
    struct PartialOnRevoke {
        inner: Arc<HarnessDriver>,
    }
    impl SurfaceDriver for PartialOnRevoke {
        crate::delegate!(
            inner: permissions, list_apps, list_windows, window_bounds, verify_app_identity, observe_tree, capture_window, enter_foreground, leave_foreground
        );
        fn human_interacted_since(&self, _: u32, _: u64, _: u64) -> bool {
            false
        }
        fn perform_action(&self, ctx: &computah::ActionContext<'_>) -> computah::ActionEffect {
            drop(self.inner.perform_action(ctx));
            computah::ActionEffect::partial(3, "revoked after 3 characters")
        }
    }

    let inner = HarnessDriver::new();
    let e = Arc::new(ComputerEngine::new(
        Arc::new(PartialOnRevoke { inner: Arc::clone(&inner) }) as Arc<dyn SurfaceDriver>
    ));
    let (lease, generation, snap, _) = start_and_observe(&e)?;
    *inner.during_action.lock().map_err(|err| err.to_string())? = Some(stops(&e, &lease));

    let receipt = e.act(&drag(&lease, generation, &snap, None));
    assert!(matches!(
        receipt.effect,
        computah::ActionEffect::Partial { delivered_count, .. } if delivered_count.get() == 3
    ));
    assert!(receipt.non_replayable_id.is_some());

    // Drag with > 16 via waypoints is refused before dispatch.
    let e2 = ComputerEngine::new(Arc::clone(&inner) as Arc<dyn SurfaceDriver>);
    let (lease2, gen2, snap2, _) = start_and_observe(&e2)?;
    let too_many = ActRequest {
        lease_id: lease2,
        snapshot_id: snap2,
        generation: Some(gen2),
        permission_fingerprint: Some("fp-v1".to_string()),
        delivery_mode: None,
        kind: ActionKind::Drag {
            from: ActionTarget::Point { x: 100.0, y: 200.0 },
            via: vec![ActionTarget::Point { x: 150.0, y: 200.0 }; 17],
            to: ActionTarget::Point { x: 300.0, y: 250.0 },
        },
    };
    let refused = e2.act(&too_many);
    assert_eq!(refused.effect.refusal_code(), Some(RefusalCode::InvalidAction));

    // A pure pre-delivery refusal returned from perform_action (e.g. CoveredTarget) without fence revocation
    // must NOT carry non_replayable_id, so the app can recover (retarget / raise / retry).
    struct CoveredDriver {
        inner: Arc<HarnessDriver>,
    }
    impl SurfaceDriver for CoveredDriver {
        crate::delegate!(
            inner: permissions, list_apps, list_windows, window_bounds, verify_app_identity, observe_tree, capture_window, enter_foreground, leave_foreground
        );
        fn human_interacted_since(&self, _: u32, _: u64, _: u64) -> bool {
            false
        }
        fn perform_action(&self, _: &computah::ActionContext<'_>) -> computah::ActionEffect {
            computah::ActionEffect::refused(RefusalCode::CoveredTarget, "covered before posting")
        }
    }
    let cov_inner = HarnessDriver::new();
    let e3 = ComputerEngine::new(Arc::new(CoveredDriver { inner: cov_inner }) as Arc<dyn SurfaceDriver>);
    let (lease3, gen3, snap3, _) = start_and_observe(&e3)?;
    let cov = e3.act(&drag(&lease3, gen3, &snap3, None));
    assert_eq!(cov.effect.refusal_code(), Some(RefusalCode::CoveredTarget));
    assert!(cov.non_replayable_id.is_none(), "pre-delivery refusal must not mark non_replayable_id");
    Ok(())
}
