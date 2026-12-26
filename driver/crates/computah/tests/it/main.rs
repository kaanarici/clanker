#![allow(clippy::unwrap_used, clippy::expect_used)]

#[path = "../common/mod.rs"]
mod common;

mod contracts;
mod foreground_fencing;
mod lease_and_watchdog;
mod macos_events;
mod macos_live;
mod menu_policy;
mod platform_invariants;
mod policy_and_planners;
mod property_fuzz;
mod race_guards;
mod security_and_wire;
mod snapshot_and_calibration;
