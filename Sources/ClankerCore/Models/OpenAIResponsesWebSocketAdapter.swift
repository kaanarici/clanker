import CoreGraphics
import Foundation

/// One persistent Responses WebSocket to Terra. Warms up with `generate: false`, chains turns with
/// `previous_response_id`, streams tool arguments into `CommandUpdate`s, and steers with `response.steer`.
/// Terra never sees frame ids: every call is stamped with the screenshot it was grounded on.
public final class OpenAIResponsesWebSocketAdapter: LiveModelLifecycle, @unchecked Sendable {
    /// One response's function calls. Their outputs go back together in one `response.create`.
    typealias Batch = ToolCallBatch<[String: Any]>

    static let opening = "You are Clanker, a silent macOS agent. You act only through tools and never reply in text.\n"
    public static let instructions = opening + desktopInstructions(scripted: true)

    /// `scripted`: positions are pixels and ordinary input goes through `act`. The other providers and the native-audio
    /// model haven't been measured that way, so they keep fractions and one tool per action.
    static func desktopInstructions(scripted: Bool) -> String {
    """
    Read the desk map before acting. It lists running apps, frontmost app, keyboard focus, displays and windows front to back.
    The screenshot shows the display marked "shown". "composer" marks where the user typed; "cursor" marks their pointer.
    \(scripted ? pixelCoordinates : fractionCoordinates)
    With several displays, call look with a display id to switch the screenshot. Coordinates then refer to that display.
    click, drag and scroll act in the background on the window that is on top at that point; type and key go to the window you last clicked.
    To open or switch to an app, call open with its name. Prefer a running app matching the user's request (e.g. a running [browser] instead of launching Safari). To switch between windows of the app you are in, click the window with focus=true. cmd+tab is not available.
    ctrl+left or ctrl+right switches Spaces on the display you are looking at. cmd+w closes; cmd+c and cmd+v copy and paste.
    There are no pinch or rotate gestures: zoom with cmd+= and cmd+- (cmd+0 resets) or the app's zoom controls.
    \(scripted ? scriptInstruction : chainingInstruction)
    move, ink and clear only draw on the overlay and never touch apps. With a drawing, paint, design or whiteboard app in front, draw in that app with its own tools, never with ink. Moving cannot reveal the Dock. For Dock apps use open, for menu commands \(scripted ? "use menu in act (the menu bar can't be clicked)" : "use known shortcuts"), and for desktop files use Finder.
    For unconfirmed input, verify the effect on screen before continuing. Never repeat a boundary scroll or irreversible action.
    To open something that is visible on screen (a link, result, button or tab), click it. Type only into fields.
    Write a label only when the user asks for something written or drawn, when you must ask the user something, or when you can't do what was asked. Never narrate progress and never label routine steps. To answer a question about the screen, write one short label right beside the thing it is about, not on it; add a second point for a line only when the label has to sit away from that thing.
    Draw a panel, a rect or a filled shape only when the user asks for one; never put one behind a label otherwise. At the start of a new turn, clear any past-turn labels or drawings (by id, from the desk map) that no longer add to the conversation, and keep only what the user wants kept.
    One ink call takes many strokes. Give a drawing an id when you may change it later (a score, a counter, a checklist). To change it, send it again with that id and only what changes: it is edited in place and stays put unless you give points. Any colour, fill, opacity, width, size, font, weight or style the user asks for can be set on the stroke. Use ink shape "frost" with [[x1,y1],[x2,y2]] to spotlight a target; When the app in front can do it (a calculator, a graph, a sheet, an editor), do it in that app. Otherwise use show_widget with native SwiftUI blocks (metric, chart, slider, toggle, picker, checklist, actions, or html for custom SVG) for interactive visuals; use spawn_helper for an independent parallel task.
    \(scripted ? "" : titleInstruction)Call wait when something is loading. To catch something that keeps changing (a price, a countdown, buttons that light up), wait 1 second at a time and look.
    For reversible actions with a clear target (open, navigate, search, type a draft), act directly. Never ask just because you changed apps.
    Saving, exporting, renaming or changing a setting inside an app is routine when it was asked for: no review. Never rename, move or change a file the user didn't ask about, not even to repair your own slip: undo it, or say what went wrong.
    For a send, post, purchase, deletion or other consequential action, issue that call alone with review naming the effect and destination. The app waits for approval. Never also call confirm.
    Use confirm only for a decision without an action. After a denial, timeout or failed reviewed action, stop that step. Never try another route.
    The user may talk while you work. Fold additions in and keep going; on a correction, redo only what it changes (changed_by_user: that call never ran). Words clearly meant for someone else change nothing.
    If ordinary navigation fails, read the reason and try a different approach.
    Stop calling tools only when the latest screenshot shows the task is done.
    """
    }

    // Asked for fractions, Terra now and then reads the whole screen a tenth too short and keeps missing for the rest
    // of the task. In pixels it doesn't.
    private static let pixelCoordinates = "Coordinates are x and y in whole pixels of that screenshot, measured from its top-left corner. Its size comes with it."
    private static let fractionCoordinates = "Coordinates are x and y from 0 to 1, measured from the top-left corner of that screenshot."
    private static let titleInstruction = "For a task of more than a step or two, first set a short title for it.\n"

    private static let scriptInstruction = "Use act for all ordinary input. Every call costs the user a second, so write every line you can already aim from the current screenshot: "
        + "filling each field of a visible form and pressing its button, clicking several visible targets, a shortcut and the text that follows it. "
        + "End the script where the next target depends on what the screen will show (a page load, a menu, a dialog). Keys and type go only to a window you have clicked in this task, so begin with a click or fill there, in the same script. For an address bar: click it, then type, then key return. This is a Mac: cmd+left and cmd+right go to the start and end of a line, cmd+up and cmd+down to the start and end of the text; home and end only scroll. "
        + "Use the click, type, key and drag tools only for an action that needs review, or a click with focus=true."

    /// Several predictable actions go in one reply; only the last result carries a screenshot.
    static let chainingInstruction = "Save round trips: to fill a field, call type once with the field's x, y and submit=true when return should follow "
        + "(click, typing and return in one call). For an address bar: key cmd+l, then type with submit=true. "
        + "You may also call several tools in one reply when you can predict each result; they run in order, only the last one returns "
        + "a fresh screenshot, and if one fails the rest are skipped. Predictable key presses (moves in a game, arrows through a list) go in one key call as a comma-separated run. "
        + "Act one step at a time only when you can't predict what the screen will show next."

    /// Tools whose result normally carries a fresh screenshot.
    public static let screenshotTools: Set<TerraToolName> = [.click, .drag, .scroll, .type, .key, .open, .window, .menu, .look, .wait]

    /// Added for the native-audio model, which hears the user instead of reading their words.
    public static let nativeAudioInstructions = """
    The user talks to you directly: their speech is the task. A screenshot and desk map arrive when they start speaking, and again if the screen changes.
    Never answer out loud or in text; act only through tools.
    """

    /// The instructions this adapter sends: Terra's, plus the native-audio note for the Realtime model.
    public let instructions: String

    private static func tool(_ name: TerraToolName, _ description: String, _ props: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        var properties = props
        if [.click, .type, .key, .drag].contains(name) {
            properties["review"] = [
                "type": ["string", "null"],
                "description": "For external, destructive or otherwise consequential actions, describe the effect and destination for approval. For routine actions use null. Never use an empty string."
            ] as [String: Any]
        }
        return [
            "type": "function",
            "name": name.rawValue,
            "description": description,
            "parameters": ["type": "object", "properties": properties, "required": required, "additionalProperties": false] as [String: Any]
        ]
    }

    /// Tool definitions in a fixed order so the prompt prefix caches.
    public static var toolSchemas: [[String: Any]] { toolSchemas(includeHelpers: true) }

    public static func toolSchemas(includeHelpers: Bool, scripted: Bool = false) -> [[String: Any]] {
        let num: [String: Any] = ["type": "number"]
        let str: [String: Any] = ["type": "string"]
        let xy: [String: Any] = ["x": num, "y": num]
        var list: [[String: Any]] = [
            tool(.move, scripted ? "Point at something for the user. It only draws: to hover over something in an app, use hover in act." : "Move your pointer to a point. It only draws.", xy, required: ["x", "y"]),
            tool(.click, "Click a point.", xy.merging([
                "button": ["type": "string", "enum": ["left", "right"]],
                "count": ["type": "integer", "description": "2 for a double click"],
                "option": ["type": "string", "description": "On a dropdown or menu button: picks this option instead of clicking"],
                "focus": ["type": "boolean", "description": "true to bring that window's app to the front, to switch to it"]
            ]) { $1 }, required: ["x", "y"]),
            tool(.drag, "Drag from x, y to to_x, to_y.", xy.merging(["to_x": num, "to_y": num]) { $1 }, required: ["x", "y", "to_x", "to_y"]),
            tool(.scroll, "Scroll at a point.", xy.merging([
                "direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                "amount": ["type": "number", "description": "Steps (~1/6 viewport each), default 4.5 (~3/4 page); use 6-10 for fast long scrolls"]
            ]) { $1 }, required: ["x", "y", "direction"]),
            tool(.type, "Type text. With x, y it clicks that field first; otherwise it types into the window you last clicked. submit=true presses return after.",
                 xy.merging(["text": str, "submit": ["type": "boolean"]]) { $1 }, required: ["text"]),
            tool(.key, "Press keys in the focused app, e.g. cmd+c, return, escape. Several comma-separated keys (left,down,left) play back to back, up to 30.", ["keys": str], required: ["keys"]),
            tool(.ink, "Draw on the overlay, stroke by stroke. points is [[x, y], ...]. An arrow runs from its first point to its last. rect, circle, frost and panel take two corners [[x1,y1],[x2,y2]]. A label sits centred on its first point; give a second point only when it names something away from the label, and a line is drawn to it. eraser rubs out along its points. Every look property is optional and works on every shape it fits. Give a stroke an id to change it later: a stroke with an id already on screen edits that drawing in place, keeping whatever you leave out (no points keeps it where it is).", [
                "strokes": ["type": "array", "items": [
                    "type": "object",
                    "properties": [
                        "shape": ["type": "string", "enum": ["circle", "line", "rect", "arrow", "highlight", "frost", "label", "panel", "eraser"]],
                        "points": ["type": "array", "items": ["type": "array", "items": num]],
                        "id": ["type": "string", "description": "short name, e.g. score"],
                        "text": ["type": "string", "description": "label or panel text"],
                        "color": ["type": "string", "description": "line, highlight, frost rim or text colour: #RGB, #RRGGBB, #RRGGBBAA or a name (red, yellow, ...). Labels pick a readable text colour when left out"],
                        "fill": ["type": "string", "description": "inside colour of a rect, circle, label pill or panel, alpha allowed (#RRGGBBAA)"],
                        "opacity": ["type": "number", "description": "0..1 for the whole stroke, label or panel"],
                        "width": ["type": "number", "description": "line thickness in points (default 4); highlight band height (default 18); eraser diameter"],
                        "style": ["type": "string", "enum": ["light", "dark", "plain", "solid", "dashed", "dotted"], "description": "label: light pill (default), dark pill, or plain text with no pill; lines: solid (default), dashed, dotted"],
                        "size": ["type": "number", "description": "text size in points (default 17)"],
                        "font": ["type": "string", "description": "installed font family, e.g. Georgia or Menlo (default system)"],
                        "weight": ["type": "string", "enum": ["regular", "medium", "semibold", "bold", "heavy"]],
                        "radius": ["type": "number", "description": "corner radius of a label pill, panel or frost cut-out"]
                    ],
                    "required": ["shape"],
                    "additionalProperties": false
                ] as [String: Any]]
            ], required: ["strokes"]),
            tool(.clear, "Remove drawings, spotlights, or widgets: the ids listed under Drawings in the desk map, or every drawing on one display, or all=true only when the user asks to clear everything. Anything not named stays.", [
                "ids": ["type": "array", "items": str],
                "display": ["type": "integer"],
                "all": ["type": "boolean"]
            ]),
            tool(.confirm, "Ask a standalone question. For an action, set review on the action instead. Returns approved, cancelled or timeout.", xy.merging([
                "label": str,
                "width": ["type": "number", "description": "optional target button width in normalized 0..1 units"],
                "height": ["type": "number", "description": "optional target button height in normalized 0..1 units"]
            ]) { $1 }, required: ["label"]),
            tool(.cancelConfirm, "Withdraw the waiting confirm."),
            tool(.look, "Switch the screenshot to another display.", ["display": ["type": "integer"]], required: ["display"]),
            tool(.wait, "Wait, then get a fresh screenshot.", ["seconds": num], required: ["seconds"]),
            tool(.status, "Set the short task title shown to the user, e.g. Play 2048.", ["title": str], required: ["title"]),
            tool(.open, "Open an app, or switch to it if it is already running (even on another desktop/Space), and bring it to the front. Prefer a running app matching the user's request (e.g. an open [browser] instead of Safari); generic names like 'browser' also resolve to the running browser.", ["app": ["type": "string", "description": "App name as listed under Running apps (or a category like 'browser')"]], required: ["app"]),
            tool(.showWidget, "Show an interactive Liquid Glass card on screen using native macOS SwiftUI blocks. Prefer rich structured blocks (metric, checklist, chart, slider, toggle, picker, actions) instead of plain text paragraphs, and reuse the same id when updating an existing card so cards never stack. Remove widgets with clear(ids:).", xy.merging([
                "id": ["type": "string", "description": "stable id to update an existing widget in place (always reuse when refreshing)"],
                "title": ["type": "string", "description": "short title shown in the glass header"],
                "blocks": ["type": "array", "description": "native SwiftUI blocks rendered live as they stream; prefer metric + checklist/chart/controls over plain text walls. Each object has kind (metric|chart|slider|toggle|picker|checklist|text|actions|html): metric{label,value,badge}, checklist{items:[{text,done}]}, chart{style,points:[{x,y}]}, slider{id,label,min,max,step,value,format}, toggle{id,label,value}, picker{id,label,options,value}, actions{buttons:[{id,label,prominent}]}, text{text,icon}", "items": ["type": "object", "additionalProperties": true]],
                "html": ["type": "string", "description": "optional self-contained HTML/SVG/JS fallback when blocks alone aren't enough"],
                "width": ["type": "number", "description": "card width in points (240..720, default 390)"],
                "height": ["type": "number", "description": "card height in points (150..600, default 300)"]
            ]) { $1 }, required: ["title", "x", "y"])
        ]
        if scripted {
            // The pill titles itself; asking the model for one cost a whole round trip.
            list.removeAll { $0["name"] as? String == TerraToolName.status.rawValue }
            list.insert(tool(.act, ActScript.help, ["script": str], required: ["script"]), at: 0)
        }
        if includeHelpers {
            list.append(tool(.spawnHelper, "Launch a parallel helper agent with its own tinted cursor shard for an independent task. Returns helper_id and color immediately.", [
                "name": ["type": "string", "description": "short 1-2 word tag shown beside its cursor, e.g. Flights"],
                "task": ["type": "string", "description": "self-contained task for the helper agent"]
            ], required: ["name", "task"]))
            list.append(tool(.stopHelper, "Cancel a running helper agent by its helper_id or name.", [
                "helper_id": str
            ], required: ["helper_id"]))
            list.append(tool(.steerHelper, "Send a follow-up instruction to a running helper agent by name or helper_id.", [
                "name": ["type": "string", "description": "helper name or helper_id"],
                "text": ["type": "string", "description": "follow-up direction for that helper"]
            ], required: ["name", "text"]))
        }
        return list
    }

    let lock = NSLock()
    public let configuration: ModelConfiguration
    public let allowHelpers: Bool
    /// The model writes `act` scripts and gives positions in pixels.
    private let scripted: Bool

    let runtimeAPIKey: String?
    private let transport: LiveWebSocketTransport
    private let usesCustomTransport: Bool

    private var onUpdate: (@Sendable (CommandUpdate) -> Void)?
    public var onConnectionReset: (@Sendable (String) -> Void)?
    /// Terra finished a reply without asking for any action: the task is done.
    public var onTaskFinished: (@Sendable () -> Void)?
    /// The server refused the API key (handshake 401 or an invalid_api_key error).
    public var onAuthRejected: (@Sendable () -> Void)?
    /// The socket dropped without us closing it.
    public var onDisconnected: (@Sendable () -> Void)?
    /// A server error event or failed reply, with its code and message.
    public var onServerError: (@Sendable (_ code: String, _ message: String) -> Void)?
    /// Milliseconds from sending a turn to the model's first output.
    public var onReplyLatency: (@Sendable (Double) -> Void)?
    /// A turn that couldn't be sent (spend cap reached); `resendUnsent()` sends it later.
    public private(set) var unsentPayload: [String: Any]?
    public var hasUnsentTurn: Bool { lock.withLock { unsentPayload != nil } }
    private var closingOnPurpose = false
    var turnSentNS: UInt64?
    var lastServerEventNS: UInt64 = 0
    /// Observes every raw server event (for latency measurement and cost accounting).
    public var onRawEvent: (@Sendable (String, [String: Any]) -> Void)?
    public var budget: LiveBudget?

    private var isConnected = false
    private var connecting: Task<Void, Error>?
    var isWarmedUp = false
    private var receiveTask: Task<Void, Never>?
    /// A stopped create without a response ID cannot be distinguished from
    /// the next create. Never guess from arrival order or discard a new reply.
    private var replaceSocketBeforeSend = false
    private var contextLostAfterStop = false
    /// Replies in the current conversation, beyond warming up and pictures sent ahead.
    var repliesSoFar = 0
    private static let contextReset = "The previous request was stopped and earlier context is gone. Use the new request and current screen only. Ask if the target is unclear."
    var unattributedItems: Set<String> = []

    public internal(set) var previousResponseID: String?
    public internal(set) var activeResponseID: String?
    var supersededResponses: Set<String> = []

    /// Context of the last thing we sent; a newly created response (including a steered successor) adopts it.
    var lastSent = TurnContext()
    var active = TurnContext()
    var batches: [(responseID: String, batch: Batch)] = []
    /// User messages that arrived while tool outputs were pending; they go out with those outputs,
    /// or steer the next reply if it was already requested.
    var queuedUserItems: [[String: Any]] = []
    /// A turn was requested and its `response.created` hasn't arrived yet.
    var awaitingResponse = false
    /// Function calls Terra issued whose outputs have not been sent yet.
    var unansweredCallIDs: Set<String> = []
    /// Set by Stop: drop the rest of the current reply and send nothing back until the next task.
    var stoppedByUser = false
    var stream = ToolCallStream()

    /// `generate: false` requests sent and not created yet, oldest first, with the frame each one carries.
    var pendingPreloads: [(token: UUID, frameID: UInt64?)] = []
    /// Created `generate: false` responses not completed yet, with their frame.
    var openPreloads: [String: UInt64?] = [:]
    /// The screenshot the model already has from the latest preload; a turn on it sends just the words.
    public internal(set) var preloadedFrameID: UInt64?
    /// A tool call started streaming, its arguments are complete, or tool outputs went out (latency timing).
    public var onToolCallStarted: (@Sendable () -> Void)?
    public var onToolCallReady: (@Sendable (String) -> Void)?
    public var onOutputsSent: (@Sendable () -> Void)?
    /// Native audio: chunks kept from just before speech onset, and whether an utterance is streaming.
    private var audioPreroll: [Data] = []
    private var audioStreaming = false
    private var audioSender: Task<Void, Never>?

    /// True while Terra is replying or waiting on tool outputs: a new user message then steers the task.
    public var isBusy: Bool {
        lock.withLock { isBusyLocked }
    }

    /// A turn is out and the model hasn't started its answer.
    var isAwaitingFirstWord: Bool { lock.withLock { turnSentNS != nil } }

    public init(
        configuration: ModelConfiguration = .preferredTerraFast,
        runtimeAPIKey: String? = nil,
        transport: LiveWebSocketTransport? = nil,
        instructions custom: String? = nil,
        allowHelpers: Bool = true,
        scripted: Bool = true
    ) {
        self.configuration = configuration
        self.allowHelpers = allowHelpers
        self.scripted = scripted && !configuration.isRealtime
        self.runtimeAPIKey = runtimeAPIKey
        let base = transport ?? URLSessionLiveWebSocketTransport()
        let terra = custom ?? Self.opening + Self.desktopInstructions(scripted: self.scripted)
        stream.pixels = self.scripted
        let instructions = configuration.isRealtime ? terra + "\n" + Self.nativeAudioInstructions : terra
        self.instructions = instructions
        if configuration.isRealtime {
            var session: [String: Any] = ["model": configuration.modelID, "instructions": instructions, "tools": Self.toolSchemas(includeHelpers: allowHelpers), "parallel_tool_calls": true]
            if configuration.reasoningEffort != .none { session["reasoning"] = ["effort": configuration.reasoningEffort.rawValue] }
            self.transport = RealtimeDialectTransport(inner: base, sessionSource: session)
        } else {
            self.transport = base
        }
        self.usesCustomTransport = transport != nil
    }

    public func setUpdateHandler(_ handler: @escaping @Sendable (CommandUpdate) -> Void) {
        lock.withLock { onUpdate = handler }
    }

    // MARK: - Wire Payloads

    /// Envelope shared by warmup and every turn so the prompt prefix caches. No `stream` or `background` over WebSocket.
    public func buildTurnPayload(input: [[String: Any]], previousResponseID prevID: String?) -> [String: Any] {
        var payload: [String: Any] = [
            "type": "response.create",
            "stream_id": configuration.streamID,
            "model": configuration.modelID,
            "store": false,
            "instructions": instructions,
            "tools": Self.toolSchemas(includeHelpers: allowHelpers, scripted: scripted),
            "parallel_tool_calls": true,
            "prompt_cache_key": configuration.promptCacheKey
        ]
        // Sent even for none: leaving it out means the model's default (medium for Terra).
        payload["reasoning"] = ["effort": configuration.reasoningEffort.rawValue]
        if configuration.speedTier != .default {
            payload["service_tier"] = configuration.speedTier.rawValue
        }
        if let prevID, !prevID.isEmpty {
            payload["previous_response_id"] = prevID
        }
        payload["input"] = input
        return payload
    }

    /// `response.create` with `generate: false`: warms the connection and prompt prefix without generating.
    public func buildWarmupPayload() -> [String: Any] {
        var payload = buildTurnPayload(input: [], previousResponseID: nil)
        payload["generate"] = false
        return payload
    }

    /// `response.steer` accepts only `type`, `previous_response_id` and `input`.
    public static func buildSteerPayload(previousResponseID: String, input: [[String: Any]]) -> [String: Any] {
        ["type": "response.steer", "previous_response_id": previousResponseID, "input": input]
    }

    /// Image detail for screenshots ("high", "auto" or "low").
    nonisolated(unsafe) public static var imageDetail = "high"

    private static func image(_ jpeg: Data, detail: String = imageDetail) -> [String: Any] {
        ["type": "input_image", "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())", "detail": detail]
    }

    /// The desk map that rides along with every screenshot.
    private static func screenContext(_ observation: Observation?, pixels: Bool) -> String {
        guard let observation else { return "" }
        let size = observation.transform.imagePixelSize
        return (pixels ? String(format: "\nScreenshot: %.0f x %.0f pixels.", size.width, size.height) : "") + (observation.desktopContext.map { "\n" + $0 } ?? "")
    }

    /// Tool result. Actions carry a fresh screenshot and the desk map; drawing results are plain text.
    public static func buildFunctionCallOutputItem(
        callID: String,
        outputJSON: String,
        postActionFrame: CapturedFrame?,
        observation: Observation? = nil,
        pixels: Bool = false
    ) -> [String: Any] {
        guard let jpeg = postActionFrame?.jpegData else {
            return ["type": "function_call_output", "call_id": callID, "output": outputJSON]
        }
        return [
            "type": "function_call_output",
            "call_id": callID,
            "output": [["type": "input_text", "text": outputJSON + screenContext(observation, pixels: pixels)], image(jpeg)]
        ]
    }

    public static func buildUserMessageItem(
        instruction: String,
        observation: Observation?,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?,
        pixels: Bool = false,
        imageSize: CGSize? = nil
    ) -> [String: Any] {
        var text = instruction
        if let d = deicticCrop {
            let size = pixels ? imageSize ?? observation?.transform.imagePixelSize ?? CGSize(width: 1, height: 1) : CGSize(width: 1, height: 1)
            text += String(format: "\n(\"%@\" points at x=%.*f y=%.*f; the crop shows that spot.)", d.phrase, pixels ? 0 : 3, d.normalizedPoint.x * size.width,
                           pixels ? 0 : 3, d.normalizedPoint.y * size.height)
        }
        var content: [[String: Any]] = [["type": "input_text", "text": text + screenContext(observation, pixels: pixels)]]
        if let crop = deicticCrop?.cropJPEGData { content.append(image(crop)) }
        if let jpeg = frame?.jpegData { content.append(image(jpeg)) }
        return ["type": "message", "role": "user", "content": content]
    }

    // MARK: - Connection

    public func validateConnectionPreconditions() throws -> (url: URL, headers: [String: String]) {
        if !usesCustomTransport {
            guard configuration.allowNetworkTransmission else { throw ModelAdapterError.networkTransmissionDisabled }
            guard let key = runtimeAPIKey, !key.isEmpty else { throw ModelAdapterError.missingRuntimeAPIKey }
        }
        guard let url = URL(string: configuration.endpointURL), url.scheme == "wss" || url.scheme == "ws" else {
            throw ModelAdapterError.invalidEndpointURL(configuration.endpointURL)
        }
        var headers: [String: String] = [:]
        if let key = runtimeAPIKey, !key.isEmpty {
            headers["Authorization"] = "Bearer \(key)"
        }
        return (url, headers)
    }

    public func ensureConnected() async throws {
        // Speech onset, screen preload and the turn commit share a handshake.
        let pending: Task<Void, Error>? = lock.withLock {
            if let connecting { return connecting }
            guard !isConnected || replaceSocketBeforeSend else { return nil }
            let task = Task {
                defer { lock.withLock { connecting = nil } }
                if lock.withLock({ replaceSocketBeforeSend }) { closeConnection(keepingAudio: true) }
                try Task.checkCancellation()
                try await openConnection()
            }
            connecting = task
            return task
        }
        try await pending?.value
    }

    private func openConnection() async throws {
        let (url, headers) = try validateConnectionPreconditions()
        let started = LiveClock.monotonicNanoseconds()
        try await transport.connect(url: url, headers: headers)
        let took = LiveClock.elapsedMilliseconds(since: started)
        if took > 1_500 { LiveCompanionController.log(String(format: "slow connection: opened in %.0fms", took)) }
        try Task.checkCancellation()
        lock.withLock {
            isConnected = true
            closingOnPurpose = false
        }
        let reader = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let event = try await self.transport.receiveText()
                    guard !Task.isCancelled else { return }
                    self.handleServerEventJSON(event)
                } catch {
                    guard !Task.isCancelled else { return }
                    self.lock.withLock { self.isConnected = false }
                    let onPurpose = self.lock.withLock { self.closingOnPurpose }
                    if self.transport.handshakeStatus == 401 { self.onAuthRejected?() }
                    else if !onPurpose { self.onDisconnected?() }
                    break
                }
            }
        }
        lock.withLock { receiveTask = reader }
    }

    public func warmUp() async {
        guard !lock.withLock({ isWarmedUp && isConnected }) else { return }
        do {
            try await ensureConnected()
            let token = UUID()
            lock.withLock { pendingPreloads.append((token, nil)) }
            do { try await sendJSON(buildWarmupPayload()) } catch {
                lock.withLock { pendingPreloads.removeAll { $0.token == token } }
                throw error
            }
            lock.withLock { isWarmedUp = true }
        } catch {
            // Network stays off until the user opts in.
        }
    }

    /// Sends the screenshot and desk map ahead of the words (`generate: false`, chained on the conversation)
    /// so the model has read the screen by the time the user finishes. Only while idle. Returns whether it went out.
    @discardableResult
    public func preload(observation: Observation, frame: CapturedFrame?) async -> Bool {
        guard frame?.jpegData != nil, (try? await ensureConnected()) != nil else { return false }
        let token = UUID()
        let prepared: (payload: [String: Any], clearedCallIDs: Set<String>)? = lock.withLock {
            guard !isBusyLocked, preloadedFrameID != observation.frameID else { return nil }
            // Calls left open by a Stop need outputs before the chain can continue.
            let cleared = unansweredCallIDs
            let outputs = cleared.sorted().map { Self.output($0, "{\"ok\":false,\"stopped_by_user\":true}") }
            unansweredCallIDs.removeAll()
            let screen = Self.buildUserMessageItem(instruction: "The screen now.", observation: observation, frame: frame, deicticCrop: nil, pixels: stream.pixels)
            var p = buildTurnPayload(input: outputs + [screen], previousResponseID: previousResponseID)
            // `prompt_cache_options.prewarm` is refused on this request (live check), so the screenshot is
            // uploaded and prepared here, and written to the prompt cache by the turn itself.
            p["generate"] = false
            pendingPreloads.append((token, observation.frameID))
            return (p, cleared)
        }
        guard let prepared else { return false }
        do { try await sendJSON(prepared.payload) } catch {
            lock.withLock {
                pendingPreloads.removeAll { $0.token == token }
                unansweredCallIDs.formUnion(prepared.clearedCallIDs)
            }
            return false
        }
        return true
    }

    private var isBusyLocked: Bool {
        !stoppedByUser && (activeResponseID != nil || awaitingResponse || !batches.isEmpty)
    }

    /// Max wait for in-flight preloads to settle before sending a new turn (tests lower this).
    public var preloadWaitTimeoutMS: Int = 1_500

    /// Waits until every preload sent has completed, so the next turn chains on it.
    private func awaitPreloads() async {
        let deadline = LiveClock.monotonicNanoseconds() + UInt64(preloadWaitTimeoutMS) * 1_000_000
        while lock.withLock({ !pendingPreloads.isEmpty || !openPreloads.isEmpty }) {
            guard LiveClock.monotonicNanoseconds() < deadline else {
                lock.withLock { pendingPreloads.removeAll(); openPreloads.removeAll(); preloadedFrameID = nil }
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: - Native Audio (Realtime)

    /// Streams mic audio to the Realtime session from just before speech onset until the turn is committed.
    /// Call in capture order; chunks go out in that order on one sender.
    public func streamAudio(_ chunk: AudioChunk, speechOnset: Bool) {
        guard configuration.isRealtime, lock.withLock({ isConnected || connecting != nil }) else { return }
        let toSend: [Data] = lock.withLock {
            if speechOnset && !audioStreaming {
                audioStreaming = true
                defer { audioPreroll.removeAll() }
                return audioPreroll + [chunk.pcm16Data]
            }
            if audioStreaming { return [chunk.pcm16Data] }
            audioPreroll.append(chunk.pcm16Data)
            if audioPreroll.count > 15 { audioPreroll.removeFirst() }
            return []
        }
        guard !toSend.isEmpty else { return }
        lock.withLock {
            let previous = audioSender
            audioSender = Task { [weak self] in
                await previous?.value
                // An interrupted native request can require a fresh socket.
                // Reconnect before the next utterance's first buffered samples.
                guard let self, !Task.isCancelled else { return }
                if self.lock.withLock({ self.replaceSocketBeforeSend || self.connecting != nil }) {
                    guard (try? await self.ensureConnected()) != nil else { return }
                }
                for pcm in toSend {
                    try? await self.sendJSON(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
                }
            }
        }
    }

    /// Ends a spoken turn: commits the audio and asks for a reply (or, while busy, leaves it for the next reply).
    public func submitAudioTurn(observation: Observation, steeringRevision: UInt64, displayGeneration: UInt64, connectionNamespace: UInt64) async {
        guard configuration.isRealtime else { return }
        // The first chunk may need to reopen the session. Finish sending every
        // buffered sample before committing, even on a short utterance.
        await lock.withLock { audioSender }?.value
        guard (try? await ensureConnected()) != nil else { return }
        await awaitPreloads()
        let ctx = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
        let payload: [String: Any] = lock.withLock {
            audioStreaming = false
            lastSent = ctx
            if !stoppedByUser && isBusyLocked { return ["type": "input_audio_buffer.commit"] }
            let lostContext = contextLostAfterStop
            let outputs = startTurnLocked(ctx, audio: true)
            var p = buildTurnPayload(input: outputs, previousResponseID: previousResponseID)
            if lostContext { p["instructions"] = instructions + "\n" + Self.contextReset }
            p["commit_audio"] = true
            return p
        }
        await sendTurn(payload)
    }

    // MARK: - LiveModelAdapter

    static func output(_ callID: String, _ json: String) -> [String: Any] {
        ["type": "function_call_output", "call_id": callID, "output": json]
    }

    /// Start a typed or spoken request. While its creation is pending, corrections
    /// must queue here, never steer a stopped response that is still draining.
    private func startTurnLocked(_ ctx: TurnContext, audio: Bool = false) -> [[String: Any]] {
        let reason = stoppedByUser ? "{\"ok\":false,\"stopped_by_user\":true}" : "{\"ok\":false,\"interrupted\":true}"
        let outputs = unansweredCallIDs.sorted().map { Self.output($0, reason) }
        stoppedByUser = false
        unansweredCallIDs.removeAll()
        batches.removeAll()
        queuedUserItems.removeAll()
        active = ctx
        if let activeResponseID { supersededResponses.insert(activeResponseID) }
        activeResponseID = nil
        awaitingResponse = true
        guard contextLostAfterStop else { return outputs }
        contextLostAfterStop = false
        guard !audio else { return outputs }
        let reset = Self.buildUserMessageItem(instruction: Self.contextReset, observation: nil, frame: nil, deicticCrop: nil)
        return outputs + [reset]
    }

    public func submitInstruction(
        _ instruction: String,
        observation: Observation,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {
        guard (try? await ensureConnected()) != nil else { return }
        await awaitPreloads()
        let ctx = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
        // Only a completed preload on the current connection can stand in for an upload.
        let uploaded = lock.withLock { preloadedFrameID }
        let sameFrame = uploaded == observation.frameID
        let samePixels = uploaded != nil && frame?.identicalPreloadID == uploaded
        let message = Self.buildUserMessageItem(instruction: instruction,
            observation: sameFrame ? nil : observation, frame: sameFrame || samePixels ? nil : frame, deicticCrop: deicticCrop,
            pixels: stream.pixels, imageSize: observation.transform.imagePixelSize)
        enum Route { case steer(String), queued, create([[String: Any]]) }
        let route = lock.withLock { () -> Route in
            lastSent = ctx
            if !stoppedByUser, let inFlight = activeResponseID { return .steer(inFlight) }
            if !stoppedByUser, !batches.isEmpty || awaitingResponse {
                queuedUserItems.append(message)
                return .queued
            }
            return .create(startTurnLocked(ctx))
        }
        switch route {
        case .steer(let responseID):
            await steer(responseID, input: [message])
        case .queued:
            break
        case .create(let outputs):
            await sendTurn(buildTurnPayload(input: outputs + [message], previousResponseID: lock.withLock { previousResponseID }))
        }
    }

    public func submitToolOutput(
        callID: String,
        outputJSON: String,
        postActionFrame: CapturedFrame?,
        observation: Observation,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {
        guard (try? await ensureConnected()) != nil else { return }
        let item = Self.buildFunctionCallOutputItem(callID: callID, outputJSON: outputJSON, postActionFrame: postActionFrame, observation: observation, pixels: stream.pixels)
        let payload: [String: Any]? = lock.withLock {
            guard !stoppedByUser, let i = batches.firstIndex(where: { $0.batch.callIDs.contains(callID) }) else { return nil }
            batches[i].batch.outputs[callID] = item
            // The next response is grounded on the latest screenshot we report.
            lastSent = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            return readyBatchPayloadLocked()
        }
        if let payload { await sendOutputs(payload) }
    }

    func steer(_ responseID: String, input: [[String: Any]]) async {
        do { try await sendJSON(Self.buildSteerPayload(previousResponseID: responseID, input: input)) } catch { sayAgain(input) }
    }

    /// Words the running reply couldn't take in go with the next turn, or start one if nothing is running. Queued at once:
    /// the reply may end with the very next event.
    func sayAgain(_ input: [[String: Any]]) {
        let payload: [String: Any]? = lock.withLock {
            guard !stoppedByUser else { return nil }
            queuedUserItems += input
            return activeResponseID == nil && batches.isEmpty && !awaitingResponse ? queuedTurnLocked() : nil
        }
        if let payload { Task { await sendTurn(payload) } }
    }

    /// The words still waiting, as a turn of their own.
    func queuedTurnLocked() -> [String: Any]? {
        guard !queuedUserItems.isEmpty else { return nil }
        defer { queuedUserItems.removeAll() }
        active = lastSent
        awaitingResponse = true
        return buildTurnPayload(input: queuedUserItems, previousResponseID: previousResponseID)
    }

    private func sendOutputs(_ payload: [String: Any]) async {
        guard await sendTurn(payload) else { return }
        onOutputsSent?()
    }

    /// Sends a turn that asks for a reply. If it can't go out, it's kept for `resendUnsent()` and the
    /// adapter stops waiting for a reply that will never come.
    @discardableResult
    func sendTurn(_ payload: [String: Any]) async -> Bool {
        lock.withLock { turnSentNS = LiveClock.monotonicNanoseconds() }
        do {
            try await sendJSON(payload)
            lock.withLock { unsentPayload = nil }
            return true
        } catch {
            lock.withLock {
                unsentPayload = payload
                awaitingResponse = false
                turnSentNS = nil
            }
            return false
        }
    }

    /// Sends the turn that was held back (after the spend cap was raised). Returns whether it went out.
    public func resendUnsent() async -> Bool {
        guard let payload = lock.withLock({ () -> [String: Any]? in
            guard let p = unsentPayload else { return nil }
            awaitingResponse = true
            return p
        }) else { return false }
        return await sendTurn(payload)
    }

    /// Drops the socket and opens a new one, then checks the server answers within `timeoutMS`.
    /// The conversation starts over: the old chain lived only on the old socket.
    public func reconnect(timeoutMS: Int = 5_000) async -> Bool {
        await disconnect()
        let start = LiveClock.monotonicNanoseconds()
        await warmUp()
        let deadline = start + UInt64(timeoutMS) * 1_000_000
        while LiveClock.monotonicNanoseconds() < deadline {
            let (connected, heard) = lock.withLock { (isConnected, lastServerEventNS > start) }
            if heard { return true }
            if !connected { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    public func forgetConversation() -> Bool {
        lock.withLock {
            defer { repliesSoFar = 0 }
            previousResponseID = nil
            preloadedFrameID = nil
            unansweredCallIDs.removeAll()
            batches.removeAll()
            contextLostAfterStop = true
            return repliesSoFar > 0
        }
    }

    public func laterActions(after callID: String, all: Bool, timeoutMS: Int) async -> [String] {
        await Batch.laterActions(after: callID, all: all, timeoutMS: timeoutMS) { id in
            lock.withLock { batches.first(where: { $0.batch.callIDs.contains(id) })?.batch }
        }
    }

    /// Answers every call still waiting for an output (its action was dropped, e.g. by a display change),
    /// grounding the next reply on `observation`.
    public func answerPendingCalls(_ json: String, observation: Observation, steeringRevision: UInt64, displayGeneration: UInt64, connectionNamespace: UInt64) async {
        let payload: [String: Any]? = lock.withLock {
            guard !stoppedByUser else { return nil }
            lastSent = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            for i in batches.indices {
                for id in batches[i].batch.callIDs where batches[i].batch.outputs[id] == nil {
                    batches[i].batch.outputs[id] = Self.output(id, json)
                }
            }
            return readyBatchPayloadLocked()
        }
        if let payload { await sendOutputs(payload) }
    }

    /// The oldest finished response whose calls all have outputs, as one `response.create`.
    private func readyBatchPayloadLocked() -> [String: Any]? {
        guard let first = batches.first, first.batch.isReady else { return nil }
        batches.removeFirst()
        unansweredCallIDs.subtract(first.batch.callIDs)
        unansweredCallIDs.subtract(first.batch.lines.keys)
        let payload = buildTurnPayload(input: Self.answers(first.batch) + queuedUserItems,
                                       previousResponseID: first.responseID)
        queuedUserItems.removeAll()
        awaitingResponse = true
        return payload
    }

    /// One output per call the model made: the results of a script go back together, with the last screenshot.
    static func answers(_ batch: Batch) -> [[String: Any]] {
        let owner = Dictionary(batch.lines.flatMap { outer, ids in ids.map { ($0, outer) } }) { $1 }   // A server can use a call ID twice.
        var done: Set<String> = []
        return batch.callIDs.compactMap { id in
            guard let outer = owner[id] else { return batch.outputs[id] }
            guard done.insert(outer).inserted else { return nil }
            var texts: [String] = [], screen: [String: Any]?
            for (n, step) in batch.lines[outer]!.enumerated() {
                let out = batch.outputs[step]?["output"]
                let parts = out as? [[String: Any]] ?? []
                texts.append("\(n + 1): " + (out as? String ?? parts.first?["text"] as? String ?? "{}"))
                screen = parts.first { $0["type"] as? String == "input_image" } ?? screen
            }
            let text: [String: Any] = ["type": "input_text", "text": texts.joined(separator: "\n")]
            return ["type": "function_call_output", "call_id": outer, "output": [text] + (screen.map { [$0] } ?? [])]
        }
    }

    func finishBatch(responseID: String) {
        let payload: [String: Any]? = lock.withLock {
            if let i = batches.firstIndex(where: { $0.responseID == responseID }) {
                batches[i].batch.finished = true
            }
            return stoppedByUser ? nil : readyBatchPayloadLocked()
        }
        if let payload {
            Task { await self.sendOutputs(payload) }
        }
    }

    public func silenceImmediately() {
        lock.withLock {
            if awaitingResponse { replaceSocketBeforeSend = true }
            stoppedByUser = true
            awaitingResponse = false
            batches.removeAll()
            queuedUserItems.removeAll()
        }
    }

    public func cancelInFlight(steeringRevision: UInt64) async {
        silenceImmediately()
        cancelOpenCalls(responseID: nil).forEach(emit)
    }

    public func disconnect() async {
        let opening = lock.withLock { connecting }
        opening?.cancel()
        if let opening {
            transport.close()
            _ = await opening.result
        }
        closeConnection(keepingAudio: false)
    }

    private func closeConnection(keepingAudio: Bool) {
        let reader = lock.withLock { () -> Task<Void, Never>? in
            closingOnPurpose = true
            replaceSocketBeforeSend = false
            isConnected = false
            isWarmedUp = false
            activeResponseID = nil
            supersededResponses.removeAll()
            unattributedItems.removeAll()
            contextLostAfterStop = keepingAudio
            previousResponseID = nil
            repliesSoFar = 0
            stream.reset()
            unansweredCallIDs.removeAll()
            batches.removeAll()
            queuedUserItems.removeAll()
            awaitingResponse = false
            pendingPreloads.removeAll()
            openPreloads.removeAll()
            preloadedFrameID = nil
            if !keepingAudio {
                audioStreaming = false
                audioPreroll.removeAll()
                audioSender?.cancel()
                audioSender = nil
            }
            defer { receiveTask = nil }
            return receiveTask
        }
        reader?.cancel()
        transport.close()
    }

    func sendJSON(_ obj: [String: Any]) async throws {
        if let budget, !budget.allowsMore {
            throw ModelAdapterError.budgetExhausted(spentUSD: budget.spentUSD, capUSD: budget.capUSD)
        }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await transport.send(text: str)
    }

    func emit(_ update: CommandUpdate) {
        lock.withLock { onUpdate }?(update)
    }
}
