//! `computah`: the macOS computer use driver. See the README for its parts and its protocol.

pub(crate) mod driver;
pub(crate) mod engine;
pub(crate) mod lease;
#[doc(hidden)]
pub mod platform;
pub mod policy;
pub(crate) mod protocol;
pub(crate) mod receipt;
pub(crate) mod server;
pub(crate) mod tree;

pub use driver::{ActionContext, DriverError, RevocationFence, SurfaceDriver, TreeRequest};
pub use engine::ComputerEngine;
pub use lease::{
    ForegroundAcquisition, ForegroundCommit, ForegroundLock, LeaseManager, LeaseRecord,
    MAX_RETAINED_SNAPSHOTS_PER_WINDOW, SnapshotRecord,
};
pub use platform::macos::MacOsDriver;
pub use protocol::{
    ActRequest, ActionKind, ActionTarget, AppInfo, AsyncEvent, CapturedImage, DeliveryMode, DisplayInfo,
    ElementSummary, ElementTarget, EndForegroundRequest, ForegroundRequest, HealthReport, MouseButton, ObserveRequest,
    ObserveResponse, ObserveSurface, PROTOCOL_VERSION, PermissionStatus, ProtocolError, Rect, RootKind,
    ScrollDirection, ServerMessage, StartRequest, StopRequest, WindowInfo, WindowsRequest,
};
pub use receipt::{ActionEffect, ActionReceipt, ReadbackEvidence, RefusalCode, Typed};
pub use server::NdjsonServer;
pub use tree::{AxFlags, AxNode, AxTree, MAX_LABEL_CHARS, MAX_VALUE_CHARS, summarize_elements};
