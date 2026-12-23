//! `computah`: the macOS computer use driver.
//!
//! Provides a closed Observe -> Diff -> Act -> Receipt protocol with compile-time enforced
//! evidence-backed receipts, monotonic lease fencing, write-ahead `non_replayable` markers, and
//! id-keyed AX tree diffing & query projection.

pub(crate) mod diff;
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

pub use diff::{DIFF_CONTEXT_CHARS, NO_CHANGES_NOTICE, diff_trees, format_changed_line, format_id_ranges};
pub use driver::{ActionContext, DriverError, RevocationFence, SurfaceDriver, TreeRequest};
pub use engine::ComputerEngine;
pub use lease::{ForegroundAcquisition, ForegroundCommit, ForegroundLock, LeaseManager, LeaseRecord, MAX_RETAINED_SNAPSHOTS_PER_WINDOW, SnapshotRecord};
pub use platform::macos::MacOsDriver;
pub use protocol::{
    ActRequest, ActionKind, ActionTarget, AppInfo, AsyncEvent, CapturedImage, DeliveryMode, DisplayInfo,
    ElementSummary, ElementTarget, EndForegroundRequest, ForegroundRequest, HealthReport, MouseButton, NewlineMode,
    ObserveRequest, ObserveResponse, ObserveSurface, PROTOCOL_VERSION, PermissionStatus, ProtocolError, Rect, RootKind,
    ScrollDirection, ServerMessage, StartRequest, StopRequest, TextSelectionMode, TreeOutputMode, WindowInfo,
    WindowOperation, WindowsRequest,
};
pub use receipt::{
    ActionEffect, ActionReceipt, NonEmptyEvidence, ReadbackEvidence, ReceiptError, RefusalCode, TextWant, text_readback,
};
pub use server::NdjsonServer;
pub use tree::{
    AxFlags, AxNode, AxTree, EMPTY_TREE_NOTICE, MAX_LABEL_CHARS, MAX_QUERY_DESCENDANTS, MAX_VALUE_CHARS,
    NEEDS_RESTART_NOTICE, QueryProjection, RenderedTree, TREE_INCOMPLETE_NOTICE, format_node_line, project_query,
    render_tree, resolve_char_budget, summarize_elements,
};
