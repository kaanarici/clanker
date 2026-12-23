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
pub use driver::{ActionContext, DriverError, RevocationFence, SurfaceDriver};
pub use engine::ComputerEngine;
pub use lease::{ForegroundAcquisition, ForegroundCommit, ForegroundLock, LeaseManager, LeaseRecord, MAX_RETAINED_SNAPSHOTS_PER_WINDOW, SnapshotRecord};
pub use platform::{StartupEnv, create_native_driver};
pub use protocol::{
    ActRequest, ActionKind, ActionTarget, AppInfo, AsyncEvent, CapturedImage, CommandEnvelope, CreateDisplayRequest,
    CreateDisplayResponse, DEFAULT_FOREGROUND_DURATION_MS, DEFAULT_IDLE_EXIT_SECS, DeliveryMode, DisplayInfo,
    ElementSummary, ElementTarget, EndForegroundRequest, ForegroundRequest, HEARTBEAT_TIMEOUT_SECS, HealthReport,
    KeepaliveRequest, MAX_FOREGROUND_DURATION_MS, MAX_NDJSON_LINE_BYTES, MouseButton, NewlineMode,
    OBSERVE_JPEG_QUALITY, ObserveRequest, ObserveResponse, ObserveSurface, PREVIEW_JPEG_QUALITY, PROTOCOL_VERSION,
    PermissionStatus, PlatformCapabilities, PreviewRequest, ProtocolError, Rect, RemoveDisplayRequest,
    RemoveDisplayResponse, RootKind, ScrollDirection, SelfTestReport, ServerMessage, ShutdownResponse, StartRequest,
    StatusResponse, StopRequest, TextSelectionMode, TreeOutputMode, UpdatePermissionsRequest,
    UpdatePermissionsResponse, WindowInfo, WindowOperation, WindowsRequest,
};
pub use receipt::{
    ActionEffect, ActionReceipt, NonEmptyEvidence, ReadbackEvidence, ReceiptError, RefusalCode, TextWant, text_readback,
};
pub use server::{NdjsonServer, proxy_stdio_to_unix_socket};
pub use tree::{
    AxFlags, AxNode, AxTree, EMPTY_TREE_NOTICE, MAX_LABEL_CHARS, MAX_QUERY_DESCENDANTS, MAX_VALUE_CHARS,
    NEEDS_RESTART_NOTICE, QueryProjection, RenderedTree, TREE_INCOMPLETE_NOTICE, format_node_line, project_query,
    render_tree, resolve_char_budget, summarize_elements,
};
