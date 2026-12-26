//! `ComputerEngine::act`: check the target against its snapshot, dispatch under a fence, and report what happened.

use std::time::{Duration, Instant};

use crate::driver::ActionContext;
use crate::lease::{LeaseManager, SnapshotRecord, WINDOW_MOVED_TOLERANCE_PT};
use crate::policy::blocked_app_info_reason;
use crate::protocol::{ActRequest, DeliveryMode, ElementSummary, Rect};
use crate::receipt::{ActionEffect, ActionReceipt, RefusalCode};

use super::ComputerEngine;
use super::validate::{elapsed_ms, refuse, validate_action_targets};

/// `(screen_locked, secure_input_active)` once a short spell of secure input has passed. Nothing is ever sent during one.
fn settled_security(patience: Duration, read: impl Fn() -> (bool, bool)) -> (bool, bool) {
    let deadline = Instant::now() + patience;
    loop {
        let (locked, secure) = read();
        if locked || !secure || Instant::now() >= deadline {
            return (locked, secure);
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

impl ComputerEngine {
    pub fn act(&self, req: &ActRequest) -> ActionReceipt {
        self.inner.touch_activity();
        let started = Instant::now();
        let req_mode = req.delivery_mode.unwrap_or(DeliveryMode::Background);

        self.inner.check_expired_foreground_now();

        // Escape is attributed to the reservation whose lock saw it, never to whichever lease acts next.
        if let Some(fg_id) = self.inner.driver.take_escape_triggered()
            && self.inner.handle_escape_abort(&fg_id).as_deref() == Some(req.lease_id.as_str())
        {
            return refuse(req, 0, req_mode, RefusalCode::LeaseRevoked, "user pressed Escape", started);
        }

        let (lease, snapshot, fg_holder, fg_engaging) = match self.inner.leases.lock() {
            Ok(mut guard) => match guard.validate_snapshot(
                &req.lease_id,
                &req.snapshot_id,
                req.generation,
                req.permission_fingerprint.as_deref(),
            ) {
                Ok((l, s)) => {
                    let lease = l.clone();
                    let fg_holder = guard.foreground_lease_id().map(ToString::to_string);
                    let fg_engaging = guard.is_foreground_engaging(&lease.lease_id);
                    guard.renew_foreground_on_activity(&lease.lease_id);
                    (lease, s, fg_holder, fg_engaging)
                }
                Err(v) => return refuse(req, 0, req_mode, v.code, v.reason, started),
            },
            Err(_) => {
                return refuse(req, 0, req_mode, RefusalCode::LeaseRevoked, "lease lock poisoned", started);
            }
        };
        let owns_foreground = fg_holder.as_deref() == Some(lease.lease_id.as_str());
        let mode =
            req.delivery_mode.unwrap_or(if owns_foreground { DeliveryMode::Foreground } else { lease.delivery_mode });
        let fail = |code, reason: String| refuse(req, lease.generation, mode, code, reason, started);
        if fg_engaging {
            return fail(RefusalCode::ForegroundBusy, "foreground lock is still engaging".to_string());
        }
        if mode == DeliveryMode::Foreground && !owns_foreground {
            return fail(
                RefusalCode::ForegroundBusy,
                "foreground delivery requires an explicit foreground lock first".to_string(),
            );
        }

        if let Some(reason) = blocked_app_info_reason(&lease.app) {
            return fail(RefusalCode::BlockedApp, format!("application {} is blocked: {reason}", lease.app.app_id));
        }
        let (screen_locked, secure_input_active) =
            settled_security(self.inner.driver.secure_input_wait(), || self.inner.driver.session_security());
        if screen_locked {
            return fail(RefusalCode::ScreenLocked, "screen is locked".to_string());
        }
        if secure_input_active {
            return fail(RefusalCode::SecureInput, "OS Secure Event Input is active; input refused".to_string());
        }
        if let Err(code) = self.inner.driver.verify_app_identity(&lease.app) {
            return fail(code, "application code identity changed since lease started".to_string());
        }

        let mut resolved = match validate_action_targets(&snapshot, &req.kind, mode) {
            Ok(res) => res,
            Err(v) => return fail(v.code, v.reason),
        };

        let uses_point_target = (resolved.point.is_some() && resolved.element.is_none())
            || resolved.secondary_point.is_some()
            || !resolved.via.is_empty();
        let mut shifted_element: Option<ElementSummary> = None;
        let mut shifted_snapshot: Option<SnapshotRecord> = None;
        match self.inner.driver.window_bounds(lease.app.pid, snapshot.window_id) {
            Ok(Some(live_bounds)) => {
                match LeaseManager::check_window_bounds(&snapshot, &live_bounds) {
                    Ok(()) => {}
                    Err(moved) if uses_point_target => return fail(moved.code, moved.reason),
                    // An element (or untargeted keyboard action) follows its moved window: update
                    // live window bounds and shift cached element/point geometry by the move delta.
                    Err(_) => {
                        let old = snapshot.window_bounds;
                        let (dx, dy) = (live_bounds.x - old.x, live_bounds.y - old.y);
                        let same_size = (live_bounds.width - old.width).abs() <= WINDOW_MOVED_TOLERANCE_PT
                            && (live_bounds.height - old.height).abs() <= WINDOW_MOVED_TOLERANCE_PT;
                        let follow = |(x, y)| same_size.then_some((x + dx, y + dy));
                        resolved.point = resolved.point.and_then(follow);
                        if let Some(el) = resolved.element {
                            let mut moved = el.clone();
                            moved.bounds = if same_size {
                                moved.bounds.map(|b| Rect { x: b.x + dx, y: b.y + dy, ..b })
                            } else {
                                None
                            };
                            shifted_element = Some(moved);
                        }
                        let mut moved_snap = (*snapshot).clone();
                        moved_snap.window_bounds = live_bounds;
                        shifted_snapshot = Some(moved_snap);
                    }
                }
            }
            Ok(None) => {
                return fail(RefusalCode::WindowMoved, format!("window {} is no longer present", snapshot.window_id));
            }
            Err(err) => {
                return fail(err.refusal.unwrap_or(RefusalCode::WindowMoved), err.message);
            }
        }

        if self.inner.driver.human_interacted_since(lease.app.pid, snapshot.window_id, snapshot.observed_at_ms) {
            return fail(
                RefusalCode::UserActive,
                format!("human interacted with {} after last observe; input aborted", lease.app.name),
            );
        }

        // Arm the in-flight fence and allocate its non-replayable marker under one lock acquisition.
        let (fence, marker_id) = match self.inner.leases.lock() {
            Ok(mut guard) => match guard.arm_fence(&lease.lease_id, mode == DeliveryMode::Foreground) {
                Ok(fence) => (fence, guard.non_replayable_id(&lease)),
                Err(v) => return fail(v.code, v.reason),
            },
            Err(_) => return fail(RefusalCode::LeaseRevoked, "lease lock poisoned".to_string()),
        };

        let ctx = ActionContext {
            lease: &lease,
            snapshot: shifted_snapshot.as_ref().unwrap_or(&snapshot),
            delivery_mode: mode,
            kind: &req.kind,
            resolved_element: shifted_element.as_ref().or(resolved.element),
            resolved_point: resolved.point,
            secondary_point: resolved.secondary_point,
            via: &resolved.via,
            fence: &fence,
        };
        if let Err(err) = self.inner.driver.preflight_action(&ctx) {
            return fail(err.refusal.unwrap_or(RefusalCode::InvalidAction), err.message);
        }

        let mut effect = self.inner.driver.perform_action(&ctx);
        if fence.is_revoked()
            && effect.refusal_code().is_none()
            && !matches!(
                effect,
                ActionEffect::Partial { .. } | ActionEffect::Unverifiable { delivery_uncertain: true, .. }
            )
        {
            effect = ActionEffect::refused(
                RefusalCode::LeaseRevoked,
                "lease or foreground lock was revoked during dispatch; input may be partially delivered, do not replay",
            );
        }

        // Only attach `non_replayable_id` when input may actually have been delivered; pure pre-delivery
        // refusals from `perform_action` (e.g. `CoveredTarget`, `StaleElement`, `UserActive`) are safe to recover from.
        let maybe_delivered = !matches!(effect, ActionEffect::Refused { .. }) || fence.is_revoked();
        ActionReceipt {
            snapshot_id: snapshot.snapshot_id.clone(),
            lease_id: lease.lease_id,
            generation: lease.generation,
            delivery_mode: mode,
            effect,
            non_replayable_id: maybe_delivered.then_some(marker_id),
            elapsed_ms: elapsed_ms(started),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Duration, settled_security};
    use std::cell::Cell;

    #[test]
    fn a_short_spell_of_secure_input_is_waited_out_and_a_lasting_one_still_refuses() {
        let reads = Cell::new(0);
        let brief = || {
            reads.set(reads.get() + 1);
            (false, reads.get() < 4)
        };
        assert_eq!(settled_security(Duration::from_secs(5), brief), (false, false));
        assert_eq!(settled_security(Duration::from_millis(50), || (false, true)), (false, true));
        assert_eq!(
            settled_security(Duration::from_secs(5), || (true, true)),
            (true, true),
            "a locked screen is not waited for"
        );
    }
}
