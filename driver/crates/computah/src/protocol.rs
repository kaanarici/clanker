use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::receipt::RefusalCode;

pub const PROTOCOL_VERSION: u32 = 1;
pub const MAX_OBSERVE_SCREENSHOT_SIDE: u32 = 1440;
pub const OBSERVE_JPEG_QUALITY: f64 = 0.80;
pub const DEFAULT_IDLE_EXIT_SECS: u64 = 300;
pub const HEARTBEAT_TIMEOUT_SECS: u64 = 35;
pub const DEFAULT_FOREGROUND_DURATION_MS: u64 = 60_000;
pub const MAX_FOREGROUND_DURATION_MS: u64 = 300_000;
pub const MAX_NDJSON_LINE_BYTES: usize = 1_048_576;

/// Delivery mode for desktop actions. `Background` (zero focus steal) is always default.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeliveryMode {
    #[default]
    Background,
    Foreground,
}

/// Screen or window rectangle in logical display points.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    #[must_use]
    pub fn contains(&self, x: f64, y: f64) -> bool {
        x >= self.x && x <= self.x + self.width && y >= self.y && y <= self.y + self.height
    }

    #[must_use]
    pub fn center(&self) -> (f64, f64) {
        (self.x + self.width * 0.5, self.y + self.height * 0.5)
    }

    /// `pt` only when it is finite and inside this rect: the single in-window check every
    /// pointer target (snapshot center, live AX fallback, mapped screenshot point) must pass.
    #[must_use]
    pub fn contained_point(&self, pt: (f64, f64)) -> Option<(f64, f64)> {
        (pt.0.is_finite() && pt.1.is_finite() && self.contains(pt.0, pt.1)).then_some(pt)
    }

    /// True if any edge shifted beyond `tolerance` logical points (fails closed on non-finite values).
    #[must_use]
    pub fn moved_beyond(&self, other: &Self, tolerance: f64) -> bool {
        if !self.x.is_finite()
            || !self.y.is_finite()
            || !self.width.is_finite()
            || !self.height.is_finite()
            || !other.x.is_finite()
            || !other.y.is_finite()
            || !other.width.is_finite()
            || !other.height.is_finite()
            || !tolerance.is_finite()
        {
            return true;
        }
        (self.x - other.x).abs() > tolerance
            || (self.y - other.y).abs() > tolerance
            || (self.width - other.width).abs() > tolerance
            || (self.height - other.height).abs() > tolerance
    }

    /// True if both rectangles have positive area and strictly overlap.
    #[must_use]
    pub fn intersects(&self, other: &Self) -> bool {
        self.intersection(other).is_some()
    }

    /// Return the overlapping sub-rectangle if both rectangles intersect with positive area.
    #[must_use]
    pub fn intersection(&self, other: &Self) -> Option<Self> {
        if self.width <= 0.0 || self.height <= 0.0 || other.width <= 0.0 || other.height <= 0.0 {
            return None;
        }
        let x1 = self.x.max(other.x);
        let y1 = self.y.max(other.y);
        let x2 = (self.x + self.width).min(other.x + other.width);
        let y2 = (self.y + self.height).min(other.y + other.height);
        if x2 > x1 && y2 > y1 { Some(Self { x: x1, y: y1, width: x2 - x1, height: y2 - y1 }) } else { None }
    }
}

/// Incoming NDJSON line on helper stdin (`{ request_id, method, params? }`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CommandEnvelope {
    pub request_id: String,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

/// Outgoing NDJSON message on helper stdout. The helper fills in `T`; a reader can leave it as any JSON.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerMessage<T = Value> {
    Result {
        request_id: String,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        result: Option<T>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<ProtocolError>,
    },
    Event(AsyncEvent),
    ProtocolError {
        message: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProtocolError {
    pub code: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub refusal: Option<RefusalCode>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum AsyncEvent {
    LeaseStopped { lease_id: String, reason: String },
    ForegroundEnded { lease_id: String, foreground_id: String, reason: String },
    ShutdownAck,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PermissionStatus {
    pub accessibility_trusted: bool,
    pub screen_recording_trusted: bool,
    pub input_monitoring_trusted: bool,
    pub screen_locked: bool,
    pub secure_input_active: bool,
    pub responsible_self: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HealthReport {
    pub ok: bool,
    pub protocol_version: u32,
    pub pid: u32,
    pub uptime_ms: u64,
    pub active_leases: usize,
    pub idle: bool,
    pub permissions: PermissionStatus,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppInfo {
    pub app_id: String,
    pub name: String,
    pub pid: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bundle_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code_identity: Option<String>,
    pub active: bool,
    pub hidden: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DisplayInfo {
    pub display_id: u32,
    pub bounds: Rect,
    pub scale: f64,
    pub is_main: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WindowInfo {
    pub window_id: u64,
    pub pid: u32,
    pub title: String,
    pub bounds: Rect,
    pub focused: bool,
    pub selectable: bool,
    pub minimized: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub off_space: bool,
    pub on_screen: bool,
    pub layer: i32,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowsRequest {
    #[serde(default)]
    pub pid: Option<u32>,
    #[serde(default)]
    pub app_id: Option<String>,
    #[serde(default)]
    pub lease_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShutdownResponse {
    pub ok: bool,
    pub shutdown: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StartRequest {
    #[serde(default = "default_session_id")]
    pub session_id: String,
    #[serde(default)]
    pub app_id: Option<String>,
    #[serde(default)]
    pub pid: Option<u32>,
    #[serde(default)]
    pub window_id: Option<u64>,
    #[serde(default = "default_permission_fingerprint")]
    pub permission_fingerprint: String,
    #[serde(default)]
    pub delivery_mode: DeliveryMode,
    #[serde(default)]
    pub reset_user_stop: bool,
}

fn default_session_id() -> String {
    "default".to_string()
}

fn default_permission_fingerprint() -> String {
    "default".to_string()
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StartResponse {
    pub lease_id: String,
    pub generation: u64,
    pub app: AppInfo,
    pub window_id: Option<u64>,
    pub delivery_mode: DeliveryMode,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StopRequest {
    pub lease_id: String,
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub user_initiated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StopResponse {
    pub stopped: bool,
    pub lease_id: String,
    pub stop_generation: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ObserveRequest {
    pub lease_id: String,
    #[serde(default)]
    pub generation: Option<u64>,
    #[serde(default)]
    pub permission_fingerprint: Option<String>,
    #[serde(default)]
    pub window_id: Option<u64>,
    #[serde(default)]
    pub whole: bool,
    #[serde(default)]
    pub include_screenshot: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RootKind {
    Window,
    Menu,
}

fn is_false(v: &bool) -> bool {
    !*v
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ElementSummary {
    pub element_id: u32,
    pub element_token: String,
    pub role: String,
    pub label: String,
    #[serde(default)]
    pub depth: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bounds: Option<Rect>,
    pub secure: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub sensitive: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shortcut: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub flags: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub verbs: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CapturedImage {
    pub data_url: String,
    pub width: u32,
    pub height: u32,
    pub scale_x: f64,
    pub scale_y: f64,
    pub window_id: u64,
    pub captured_bounds: Rect,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture_backend: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ObserveResponse {
    pub snapshot_id: String,
    pub lease_id: String,
    pub generation: u64,
    pub window_id: u64,
    pub title: String,
    pub bounds: Rect,
    pub scale_x: f64,
    pub scale_y: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image_width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image_height: Option<u32>,
    pub root_kind: RootKind,
    pub elements: Vec<ElementSummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screenshot: Option<CapturedImage>,
    pub elapsed_ms: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ForegroundRequest {
    pub lease_id: String,
    #[serde(default)]
    pub window_id: Option<u64>,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub max_duration_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ForegroundResponse {
    pub foreground_id: String,
    pub lease_id: String,
    pub active: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct EndForegroundRequest {
    #[serde(default)]
    pub lease_id: String,
    #[serde(default)]
    pub foreground_id: Option<String>,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EndForegroundResponse {
    pub ended: bool,
    pub lease_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ElementTarget {
    pub element_id: u32,
    pub element_token: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ActionTarget {
    Element(ElementTarget),
    Point { x: f64, y: f64 },
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MouseButton {
    #[default]
    Left,
    Right,
    Middle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScrollDirection {
    Up,
    Down,
    Left,
    Right,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum ActionKind {
    Click {
        target: ActionTarget,
        #[serde(default)]
        button: MouseButton,
        #[serde(default = "default_click_count")]
        click_count: u8,
        /// Command adds to a selection, Shift extends it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        held: Option<HeldKey>,
    },
    Hover {
        target: ActionTarget,
    },
    /// Picks an option of the dropdown at a point, without opening its menu.
    ChooseOption {
        target: ActionTarget,
        value: String,
    },
    TypeText {
        text: String,
        /// Line breaks go in as Shift-Return: in a chat box plain Return sends what is there so far.
        #[serde(default)]
        soft_line_breaks: bool,
        #[serde(default)]
        target: Option<ElementTarget>,
    },
    PressKey {
        chord: String,
        /// Where the chord's letter is on the keyboard in use. Without it, where a US keyboard has it.
        #[serde(default)]
        key_code: Option<u16>,
        #[serde(default)]
        target: Option<ElementTarget>,
    },
    Scroll {
        target: ActionTarget,
        direction: ScrollDirection,
        #[serde(default = "default_scroll_amount")]
        amount: f64,
    },
    Drag {
        from: ActionTarget,
        /// Points the stroke goes through on its way: one curve, one press.
        #[serde(default)]
        via: Vec<ActionTarget>,
        to: ActionTarget,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HeldKey {
    Cmd,
    Shift,
}

fn default_click_count() -> u8 {
    1
}

fn default_scroll_amount() -> f64 {
    3.0
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ActRequest {
    pub lease_id: String,
    pub snapshot_id: String,
    #[serde(default)]
    pub generation: Option<u64>,
    #[serde(default)]
    pub permission_fingerprint: Option<String>,
    #[serde(default)]
    pub delivery_mode: Option<DeliveryMode>,
    pub kind: ActionKind,
}
