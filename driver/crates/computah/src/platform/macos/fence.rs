//! Per-dispatch revocation fence installed on the dispatching thread for one `perform_action`.
//!
//! Every native post (mouse press/step, key event, Cmd+V, AX mutation) calls `check_fence` first;
//! mouse-up releases deliberately skip it so a pressed button is always released.
//!
//! An action on a window on another macOS Space also installs an [`OffSpaceScope`]: no hit-test can
//! prove what a point lands on there, so every pointer post refuses and only element actions run.

use std::cell::{Cell, RefCell};

use crate::driver::RevocationFence;
use crate::receipt::{ActionEffect, RefusalCode};

thread_local! {
    static ACTIVE: RefCell<Option<RevocationFence>> = const { RefCell::new(None) };
    static OFF_SPACE: Cell<bool> = const { Cell::new(false) };
}

pub(super) const OFF_SPACE_POINTER: &str =
    "the window is on another macOS Space, where a point can't be proven to land on it; use an element action \
     (click an element, set_value, or type/press_key with an element target)";

pub(super) struct OffSpaceScope;

impl OffSpaceScope {
    pub(super) fn install() -> Self {
        OFF_SPACE.with(|flag| flag.set(true));
        Self
    }
}

impl Drop for OffSpaceScope {
    fn drop(&mut self) {
        OFF_SPACE.with(|flag| flag.set(false));
    }
}

/// Refuse with `OffSpace` while the in-flight action targets a window on another Space.
pub(super) fn check_pointer_on_space() -> Result<(), ActionEffect> {
    if OFF_SPACE.with(Cell::get) {
        return Err(ActionEffect::refused(RefusalCode::OffSpace, OFF_SPACE_POINTER));
    }
    Ok(())
}

pub(super) struct FenceScope;

impl FenceScope {
    pub(super) fn install(fence: &RevocationFence) -> Self {
        ACTIVE.with(|active| *active.borrow_mut() = Some(fence.clone()));
        Self
    }
}

impl Drop for FenceScope {
    fn drop(&mut self) {
        ACTIVE.with(|active| *active.borrow_mut() = None);
    }
}

pub(super) fn active_fence() -> Option<RevocationFence> {
    ACTIVE.with(|active| active.borrow().clone())
}

/// Refuse with `LeaseRevoked` once the in-flight action's lease or foreground lock is revoked.
pub(super) fn check_fence() -> Result<(), ActionEffect> {
    ACTIVE.with(|active| active.borrow().as_ref().map_or(Ok(()), RevocationFence::check))
}
