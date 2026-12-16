import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO
import Network

public enum ControllerHaltState: Equatable, Sendable {
    case active
    case pausedByTakeover
    case stopped
}

/// Wires the session coordinator, Terra adapter, transcriber, overlay and the `computah` driver.
/// Live mode is screen-first: Terra sees one display at a time and acts on whatever window is under a point.
/// The overlay's per-frame picture, published on its own so only the overlays redraw every frame.
@MainActor
public final class OverlayFrame: ObservableObject {
    @Published public var snapshot: OverlayRenderSnapshot
    public init(_ snapshot: OverlayRenderSnapshot) { self.snapshot = snapshot }
}

@MainActor
public final class LiveCompanionController: ObservableObject {
    public let coordinator: LiveSessionCoordinator
    public let overlayEngine: OverlayStageEngine
    public let capturePipeline: ScreenCapturePipeline
    public let audioPipeline: AudioVoicePipeline
    public let fixtureDriver: FixtureComputahDriver
    public let cursorLog: CursorTrajectoryLog
    public let deicticResolver: DeicticPointerResolver

    public private(set) var modelAdapter: LiveModelAdapter
    public private(set) var transcriber: StreamingTranscriber
    public private(set) var activeDriver: ComputahDriverBridge

    /// Latest full screenshot, used to crop what the user points at ("this one").
    public var latestFrameCGImage: CGImage?

    @Published private var currentPreferences: CompanionPreferences
    public var preferences: CompanionPreferences {
        get { currentPreferences }
        set { applyPreferences(newValue) }
    }

    private func applyPreferences(_ value: CompanionPreferences, credentialsChanged: Bool = false) {
        let oldValue = currentPreferences
        var next = value
        next.sharedApplicationID = capturePipeline.sharedApplicationID
        next.excludedApplicationIDs = capturePipeline.excludedApplicationIDs
        next.readOnlyGuidanceOnly = next.readOnlyGuidanceOnly || oldValue.readOnlyGuidanceOnly || capturePipeline.restricted
        currentPreferences = next
        if !next.speakReplies || credentialsChanged || next.model != oldValue.model { stopReply() }
        if let preferencesFile, preferences != oldValue { PreferencesStore.save(preferences, to: preferencesFile) }
        coordinator.updatePreferences(preferences)
        if preferences.guideOnly && !oldValue.guideOnly {
            // Invalidate approved and queued input before the next guided turn.
            halt(.stopped, reason: .stopButton)
        }
        overlayEngine.cursorEngine.setTreatment(preferences.cursorTreatment)
        computahClient?.foregroundPerAction = preferences.preferForegroundControl
        if credentialsChanged || oldValue.model != next.model || oldValue.voiceMode != next.voiceMode
            || oldValue.enableHelpers != next.enableHelpers {
            setModelAdapter(Self.makeAdapter(preferences.model, voiceMode: preferences.voiceMode, allowHelpers: preferences.enableHelpers, key: runtimeAPIKey, budget: budget))
        }
        audioPipeline.meter.endSilenceMS = preferences.endOfSpeechSilenceMS
        audioPipeline.meter.holdSilenceMS = preferences.endOfSpeechHoldMS
        budget?.capUSD = preferences.spendCapUSD
        if oldValue.spendCapUSD != preferences.spendCapUSD {
            spendLimitRaised()
            checkSpendLimit()
        }
        if next.transcriptionBackend != oldValue.transcriptionBackend ||
            (next.transcriptionBackend == .appleOnDevice && next.speechLocaleIdentifier != oldValue.speechLocaleIdentifier) ||
            (credentialsChanged && next.transcriptionBackend == .gptLiveTranscribe) {
            let key = effectiveOpenAIAPIKey
            setTranscriber(Self.makeTranscriber(for: next.transcriptionBackend, locale: next.speechLocaleIdentifier,
                allowNetwork: next.model.allowNetworkTransmission && key?.isEmpty == false, key: key))
        }
        if oldValue.wakeWordEnabled != preferences.wakeWordEnabled || oldValue.wakeWords != preferences.wakeWords
            || oldValue.wakeWordSensitivity != preferences.wakeWordSensitivity {
            syncWakeWord()
        }
    }

    @Published public var promptText: String = "" {
        didSet { if oldValue.isEmpty && !promptText.isEmpty { beginTurn(mode: "typed") } }
    }
    @Published public var liveTranscript: String = ""
    /// Visual-only cleaned speech text for the top pill (never mutates the real transcript sent to Terra).
    @Published public var liveSpeechDisplay: String = ""
    public let pillSummarizer = PillSummarizer()
    private var pillSummaryTask: Task<Void, Never>?
    private var speechCleanTask: Task<Void, Never>?
    internal var pendingHelperReports: [String] = []
    @Published public var lastDeicticCrop: DeicticCropAttachment?
    @Published public var isCompactVoiceMode: Bool = false
    @Published public var isSessionRunning: Bool = false { didSet { updatePhase() } }
    /// One plain sentence about the last refused, blocked or declined step; cleared by a new task.
    @Published public private(set) var lastProblem: String?
    /// Idle, waiting on the model, or running an action.
    @Published public private(set) var phase: AgentPhase = .idle
    /// What the person should know right now (connection, permissions, key, limit), or nil.
    @Published public internal(set) var issue: LiveIssue? {
        didSet {
            // A dismissed kind stays hidden until a different kind comes up.
            guard let kind = issue?.kind else { return }
            if kind == dismissedIssueKind { issue = nil } else { dismissedIssueKind = nil }
        }
    }
    private var dismissedIssueKind: LiveIssue.Kind?
    /// Live model spending so far, mirrored from the budget.
    @Published public private(set) var spentUSD: Double = 0
    private var actionsRunning = 0

    // MARK: Recovery state
    /// Where preference changes are saved (set by the app; tests leave it nil and nothing is written).
    public var preferencesFile: URL?
    /// Where per-app notes are saved (set by the app; tests leave it nil and nothing is written).
    public var appNotesFile: URL?
    /// Per-app preferences included in context only when a matching app is visible or targeted.
    @Published public var appNotes: [String: [String]] = [:] {
        didSet {
            if let appNotesFile, appNotes != oldValue { AppNotesStore.save(appNotes, to: appNotesFile) }
        }
    }
    /// Recover from drops, takeovers, the spend cap and driver crashes on its own (set by the app).
    public var autoRecover = false
    /// Makes a new driver client after a crash (tests inject a scripted one; nil finds the bundled binary).
    public var makeDriver: (() -> ComputahProcessClient?)?
    /// The text the person typed or said for the current task, kept to resume it and to hand back when it can't be sent.
    private(set) var taskText: String?
    /// Text that couldn't be sent (too long, screen couldn't be captured), for the person to edit.
    @Published public internal(set) var unsentText: String?
    private var internetAvailable = true
    private var usesInternet: Bool {
        let model = modelAdapter.configuration
        return model.provider != .offlineRehearsal && !model.isLocalEndpoint
    }
    private var isOnline: Bool { !usesInternet || internetAvailable }
    /// The task to resume once the connection, driver or spend limit allows.
    private var resumeTaskText: String?
    private var voiceStoppedForConnection = false
    private var reconnectTask: Task<Void, Never>?
    private var reconnectFailures = 0
    private var slowStreak = 0
    private var takeoverResumeTask: Task<Void, Never>?
    private var driverRestarts = 0
    private var pathMonitor: NWPathMonitor?
    /// Seconds in a reconnect countdown, its tick length, and the attempts before giving up.
    public var reconnectCountdownSeconds = 3
    public var countdownTickNS: UInt64 = 1_000_000_000
    public var maxReconnectAttempts = 4
    public var reconnectTimeoutMS = 5_000
    /// Replies slower than this, twice in a row, mean a slow connection.
    public var slowReplyMS: Double = 4_000
    /// Quiet time after the person's last input before a paused task resumes.
    public var takeoverQuietSeconds: Double = 1.0
    /// Seconds since the person's last mouse or key input (tests inject it).
    public var userIdleSeconds: () -> Double = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }
    @Published public var taskLabel: String = "Ready"
    @Published public var voiceState: VoiceState = .off { didSet { voiceSessionChanged() } }
    /// Listens for "computer" while no voice session is running.
    public let wakeWordEngine = WakeWordEngine()
    @Published public private(set) var wakeWordState: WakeWordState = .off
    /// Pause after a voice session ends before the wake word listens again (tests use 0).
    public var wakeRearmDelay: TimeInterval = 0.6
    private var wakeRearmTask: Task<Void, Never>?
    private var wakeStateSink: AnyCancellable?
    @Published public var voiceLevel: Float = 0
    @Published public var voiceBands: [Float] = Array(repeating: 0, count: 8)
    @Published public var isUserSpeaking: Bool = false
    @Published public var captureState: CapturePipelineState = .idle
    @Published public var pendingReview: ActionReviewRequest?
    @Published public var lastReceipt: ComputahActionReceipt?
    @Published public var telemetry: LiveTelemetrySnapshot = LiveTelemetrySnapshot()
    @Published public var permissions: PermissionSnapshot = PermissionSnapshot.currentReadOnly()
    @Published public var driverHealth = ComputahHealthSummary(ok: true, protocolVersion: 1, backend: "fixture-computah-driver", detail: "Ready")
    @Published public var practiceDocumentText: String = "Quarterly review notes:\n- Export final deck\n- Confirm Q4 milestones"
    @Published public var practiceLastButtonClicked: String = ""
    @Published public var practiceMutationRevision: UInt64 = 1
    /// The overlay's picture for this frame. Not @Published: it changes every frame, and publishing it
    /// here made every view watching the controller (the whole composer) redraw at the frame rate.
    /// Overlays watch `frame` instead.
    public var renderSnapshot: OverlayRenderSnapshot { didSet { frame.snapshot = renderSnapshot } }
    public let frame: OverlayFrame
    /// True once the `computah` driver is connected and healthy.
    @Published public private(set) var isLiveCapture = false
    /// Active task, physical takeover pause (mic unchanged), or full Stop (mic off, idle).
    @Published public private(set) var haltState: ControllerHaltState = .active
    /// Active concurrent helper shards (published for the composer orb dots and per-helper × stop).
    @Published public internal(set) var activeHelpers: [HelperSummary] = []
    /// Interactive on-screen glass widgets (`show_widget`), observed by the floating widget panel manager.
    @Published public internal(set) var activeWidgets: [OverlayWidgetState] = []
    /// Serializes scarce physical resources (foreground focus, Tab confirms, same-window actions) across agents.
    public let arbitrator = ForegroundArbitrator()
    /// Only a real pointing target or pen path should lift the cursor from the orb.
    @Published public private(set) var cursorActionRevision: UInt64 = 0
    /// Returns the orb's current desktop CG center so helper shards flick off the orb.
    public var orbHomeCG: (() -> CGPoint?)?
    /// Fired when the user interacts with an on-screen widget via `window.computah.send(...)`.
    public var onWidgetInteraction: ((_ widgetID: String, _ payload: String) -> Void)?
    /// Injectable WebSocket transport factory for helper agents (used by tests).
    public var helperTransportFactory: (() -> LiveWebSocketTransport)?
    internal var helperRunners: [String: HelperSessionRunner] = [:]
    internal var nextHelperSeq: Int = 1

    /// Window after a voice submission during which resumed speech (before any visible action)
    /// cancels the early turn and merges the continued words into one request.
    public static let voiceContinuationWindowNS: UInt64 = 1_500_000_000
    /// How long the pointer must stay on a different display before fading stale marks on the old display.
    public static let displaySwitchDwellNS: UInt64 = 500_000_000
    private var lastVoiceSubmit: (text: String, submittedAtNS: UInt64, crop: DeicticCropAttachment?, hasVisibleAction: Bool)?
    private var pendingVoiceContinuation: (text: String, crop: DeicticCropAttachment?)?
    private var continuationFlushTask: Task<Void, Never>?
    private var activePointerDisplayRect: CGRect?
    private var pendingDisplaySwitch: (rect: CGRect, enteredAtNS: UInt64)?

    // Practice window (offline rehearsal)
    public var targetWindowID: UInt64 = 9001
    public var targetWindowTitle: String = "Practice Studio"
    public var targetWindowBoundsCG: CGRect = CGRect(x: 160, y: 120, width: 960, height: 600)
    public var primaryDisplayHeight: CGFloat = 1080
    private var leaseID: String = "lease-practice-1"

    internal var runtimeAPIKey: String?
    /// Optional OpenAI key kept separately so OpenAI voice transcription & pill polish stay available
    /// (and never receive another provider's API key) when Anthropic, Gemini, OpenRouter, or a local model is active.
    internal var openAIAPIKey: String?
    public var effectiveOpenAIAPIKey: String? {
        guard !preferences.model.isLocalEndpoint else { return nil }
        return preferences.model.provider == .openAIResponses ? runtimeAPIKey : openAIAPIKey
    }
    /// Injectable HTTP stream transport factory for helper agents on HTTP providers (used by tests).
    public var helperHTTPTransportFactory: (() -> LiveHTTPStreamTransport)?
    public let budget: LiveBudget?
    public private(set) var computahClient: ComputahProcessClient?
    /// Fired whenever an action receipt is recorded (probes and tests).
    public var onActionReceipt: ((ComputahActionReceipt) -> Void)?
    /// Display screenshot override for offline tests.
    public var displayScreenshotProvider: ((CGDirectDisplayID) async throws -> (jpegData: Data, width: Int, height: Int, boundsCG: CGRect))?
    /// Display names, rotation and mirroring override for offline tests.
    /// A synthetic screen must never be paired with the user's real application list.
    public var fixtureDesktopContext: String?
    public var displayDescriptorsOverride: [ComputahDisplayDescriptor]?
    /// Window numbers of our own windows Terra may see and act on (practice surfaces). Set by the app.
    public var agentVisibleOwnWindowNumbers: (() -> Set<UInt32>)?
    /// The display the user is working on (the composer's screen). Set by the app.
    public var displayForNewTask: (() -> CGDirectDisplayID)?
    /// The display Terra currently sees; every action maps through the screenshot it was grounded on.
    public private(set) var shownDisplayID: UInt32?
    /// Confirmation prompt waiting for the user (nil when none waits).
    public private(set) var activeConfirm: (id: String, anchorCG: CGPoint, label: String)?
    public private(set) var lastConfirmOutcome: ConfirmToolOutcome?
    /// Radius in points around a confirm target where a physical click approves it.
    public var confirmClickApproveRadiusPts: CGFloat = 84.0
    /// Confirm countdown in milliseconds; timing out cancels.
    public var defaultConfirmDurationMS: Int = 5_000
    public var hasWaitingConfirm: Bool { activeConfirm != nil }

    /// Set by Stop or takeover: nothing executes or goes to Terra until the next prompt.
    private var stoppedByUser = false
    /// The last task ended with Stop, Esc or the user taking over (not by finishing).
    public var wasStoppedByUser: Bool { stoppedByUser }
    private var nextScreenFrameID: UInt64 = 10_000
    private var cachedDisplays: [ComputahDisplayInfo] = []
    private var cachedApps: [ComputahAppInfo] = []
    /// Leases by window id, reused across actions and dropped when an action on that window fails.
    private var leases: [UInt64: ComputahStartResponse] = [:]
    private var inFlightTasks: [UUID: Task<Void, Never>] = [:]
    /// Strokes and labels waiting for the pen, played back to back.
    private var drawQueue: [ActivePreviewCommand] = []
    /// Commands already drawn live while streaming; their final form replaces the preview in place.
    private var previewedCommandIDs: Set<String> = []
    /// App actions, confirms, looks and waits run one at a time, in the order Terra issued them.
    private var actionTail: Task<Void, Never>?
    /// Bumped when a confirm is not approved, so actions queued behind it are refused.
    private var confirmDenials = 0
    private var screenReconfigObserver: NSObjectProtocol?

    /// Speech onset or the first typed character sends the screen ahead; speech end re-checks it.
    private var preloadTask: Task<Void, Never>?
    private var preloadRefreshTask: Task<Void, Never>?
    private var preloadedScreen: (observation: Observation, frame: CapturedFrame)?
    /// The preloaded screen was already compared with the screen at speech end.
    private var preloadChecked = false
    /// Timing of the current turn, logged once its first action is done.
    public private(set) var timeline = TurnTimeline()
    /// The last step whose result went back to the model, logged when its next tool call is complete.
    public private(set) var pendingStep: StepTiming?
    /// When a reply holds several actions, only the last one's result carries a screenshot.
    public var screenshotLastActionOnly = true
    /// Actions refused because an earlier action in the same reply failed.
    private var skippedCallIDs: Set<String> = []

    public init(
        preferences: CompanionPreferences = CompanionPreferences(),
        deltaIntervalMS: UInt64 = 24,
        modelAdapter: LiveModelAdapter? = nil,
        transcriber: StreamingTranscriber? = nil,
        runtimeAPIKey: String? = nil,
        openAIAPIKey: String? = nil,
        budget: LiveBudget? = nil
    ) {
        self.runtimeAPIKey = runtimeAPIKey
        self.openAIAPIKey = openAIAPIKey ?? (preferences.model.provider == .openAIResponses ? runtimeAPIKey : nil)
        self.budget = budget
        self.currentPreferences = preferences
        self.coordinator = LiveSessionCoordinator(preferences: preferences)
        self.overlayEngine = OverlayStageEngine()
        self.capturePipeline = ScreenCapturePipeline(sharedApplicationID: preferences.sharedApplicationID, excludedApplicationIDs: preferences.excludedApplicationIDs)
        self.audioPipeline = AudioVoicePipeline(audioWindowSeconds: preferences.audioWindowSeconds)
        self.fixtureDriver = FixtureComputahDriver()
        self.cursorLog = CursorTrajectoryLog()
        self.deicticResolver = DeicticPointerResolver()
        self.activeDriver = fixtureDriver
        self.modelAdapter = modelAdapter ?? Self.makeAdapter(preferences.model, voiceMode: preferences.voiceMode, allowHelpers: preferences.enableHelpers, key: runtimeAPIKey, budget: budget, deltaIntervalMS: deltaIntervalMS)
        let voiceKey = preferences.model.isLocalEndpoint ? nil : (preferences.model.provider == .openAIResponses ? runtimeAPIKey : self.openAIAPIKey)
        self.transcriber = transcriber ?? Self.makeTranscriber(for: preferences.transcriptionBackend, locale: preferences.speechLocaleIdentifier, allowNetwork: preferences.model.allowNetworkTransmission && (voiceKey?.isEmpty == false), key: voiceKey)
        self.renderSnapshot = overlayEngine.tick()
        self.frame = OverlayFrame(renderSnapshot)
        spentUSD = budget?.spentUSD ?? 0
        budget?.onChange = { [weak self] total in
            Task { @MainActor [weak self] in
                self?.spentUSD = total
                self?.checkSpendLimit()
            }
        }
        audioPipeline.meter.endSilenceMS = preferences.endOfSpeechSilenceMS
        audioPipeline.meter.holdSilenceMS = preferences.endOfSpeechHoldMS
        budget?.capUSD = preferences.spendCapUSD
        wireCallbacks()
        publishFreshFixtureObservation(signature: "practice-initial")
        wakeStateSink = wakeWordEngine.$state.sink { [weak self] in self?.wakeWordState = $0 }
        wakeWordEngine.onWakeTriggered = { [weak self] phrase in self?.wakeWordHeard(phrase) }
        syncWakeWord()
    }

    // MARK: - Wake word

    public func syncWakeWord() {
        wakeWordEngine.configure(enabled: preferences.wakeWordEnabled, wakeWords: preferences.wakeWords,
                                 sensitivity: preferences.wakeWordSensitivity)
    }

    private var isVoiceSessionActive: Bool { voiceState != .off && voiceState != .unavailable }

    /// The engine has already closed its tap; the app shows the composer and starts listening.
    private func wakeWordHeard(_ phrase: String) {
        NotificationCenter.default.post(name: .wakeWordSummonVoice, object: self, userInfo: ["phrase": phrase])
        if !isVoiceSessionActive { voiceSessionChanged() }
    }

    private func voiceSessionChanged() {
        wakeRearmTask?.cancel()
        wakeRearmTask = nil
        if isVoiceSessionActive || replyID != nil { wakeWordEngine.setVoiceSessionActive(true); return }
        guard wakeRearmDelay > 0 else { wakeWordEngine.setVoiceSessionActive(false); return }
        let delay = wakeRearmDelay
        wakeRearmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.isVoiceSessionActive else { return }
            self.wakeWordEngine.setVoiceSessionActive(false)
        }
    }

    /// The display under the user's pointer, so the UI can summon the composer there.
    public func preferredDisplayForComposerSummon() -> CGDirectDisplayID {
        let loc = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? primaryDisplayHeight
        if let id = ComputahDesktopContext.displayID(containingCGPoint: CGPoint(x: loc.x, y: primaryHeight - loc.y), displays: cachedDisplays) {
            return id
        }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(loc) }) ?? NSScreen.main,
           let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return num.uint32Value
        }
        return CGMainDisplayID()
    }

    @discardableResult
    private func trackTask(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.inFlightTasks.removeValue(forKey: id) }
            await body()
        }
        inFlightTasks[id] = task
        return task
    }

    private var instantCallID: String?

    private func cancelAllInFlightTasks() {
        instantCallID = nil
        inFlightTasks.values.forEach { $0.cancel() }
        inFlightTasks.removeAll()
    }

    // MARK: - Live Session (computah driver)

    /// Connects to the `computah` driver (inheriting the host app's TCC permissions).
    public func startLiveSession(driver: ComputahProcessClient? = nil) async {
        await capturePipeline.stop()
        guard let client = driver ?? ComputahProcessClient.locateBinary().map(ComputahProcessClient.init(binaryURL:)) else {
            driverHealth = ComputahHealthSummary(ok: false, protocolVersion: 1, backend: "computah-process", detail: "computah binary not found (run cargo build --release)")
            isLiveCapture = false
            taskLabel = "Couldn't start. Check Accessibility."
            refreshUIState()
            return
        }

        client.onAsyncEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch event {
                case .leaseStopped(let leaseID, let reason):
                    self.leases = self.leases.filter { $0.value.leaseID != leaseID }
                    if reason.lowercased().contains("escape") { self.pauseForPhysicalTakeover(reason: .escapeKey) }
                case .foregroundEnded(_, _, let reason):
                    if reason.lowercased().contains("escape") { self.pauseForPhysicalTakeover(reason: .escapeKey) }
                case .shutdownAck:
                    self.leases.removeAll()
                }
            }
        }
        client.foregroundPerAction = preferences.preferForegroundControl
        client.onUnexpectedExit = { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleDriverExit() }
        }

        computahClient = client
        activeDriver = client
        driverHealth = await client.health()
        isLiveCapture = driverHealth.ok

        if screenReconfigObserver == nil {
            screenReconfigObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleDisplayReconfiguration() }
            }
        }
        if isLiveCapture {
            await refreshDisplays()
            targetWindowTitle = "Ready (computah)"
        } else {
            primaryDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        }
        refreshUIState()
    }

    /// Stops every cached lease and shuts down the driver process.
    public func stopLiveSession() async {
        resetRecovery()
        cancelAllInFlightTasks()
        if let obs = screenReconfigObserver {
            NotificationCenter.default.removeObserver(obs)
            screenReconfigObserver = nil
        }
        if let client = computahClient {
            for lease in leases.values {
                _ = try? await client.stopLease(leaseID: lease.leaseID, reason: "app_shutdown", userInitiated: false)
            }
            leases.removeAll()
            await client.shutdown()
        }
        computahClient = nil
        isLiveCapture = false
    }

    /// Bumps the display generation (rejecting in-flight actions), refreshes displays and re-observes.
    public func handleDisplayReconfiguration() {
        coordinator.registerDisplayReconfiguration()
        cancelAllInFlightTasks()
        Task { await self.capturePipeline.stopWarmStream() }
        actionTail = nil
        overlayEngine.cancelActiveInProgress(immediateRemove: false)
        if let primary = NSScreen.screens.first?.frame.height {
            primaryDisplayHeight = primary
        }
        guard isLive, !stoppedByUser else { return refreshUIState() }
        let shownBefore = shownDisplayID
        trackTask { [weak self] in
            guard let self else { return }
            await self.refreshDisplays()
            if let shownBefore, !self.cachedDisplays.contains(where: { $0.displayID == shownBefore }) {
                self.shownDisplayID = nil
                self.showBriefly(LiveIssue(.displayChanged))
            }
            if self.isSessionRunning && !self.stoppedByUser, let screen = try? await self.observeScreen() {
                await (self.modelAdapter as? LiveModelLifecycle)?.answerPendingCalls(
                    Self.json(ok: false, error: "display_changed: the displays changed; check the desk map and screenshot again"),
                    observation: screen.observation, steeringRevision: self.coordinator.steeringRevision,
                    displayGeneration: self.coordinator.displayGeneration, connectionNamespace: self.coordinator.connectionNamespace)
            }
            self.refreshUIState()
        }
    }

    internal var isLive: Bool { isLiveCapture && computahClient != nil }

    private func refreshDisplays() async {
        guard let displays = try? await computahClient?.listDisplays(), !displays.isEmpty else { return }
        cachedDisplays = displays
        if let main = displays.first(where: \.isMain) {
            primaryDisplayHeight = CGFloat(main.bounds.height)
        }
    }

    /// Our own windows (composer, overlays) stay hidden from Terra unless the app marks them as practice surfaces.
    private func hiddenFromAgent(_ w: ComputahWindowInfo) -> Bool {
        w.pid == UInt32(ProcessInfo.processInfo.processIdentifier)
            && !(agentVisibleOwnWindowNumbers?() ?? []).contains(UInt32(truncatingIfNeeded: w.windowID))
    }

    private func actionable(_ w: ComputahWindowInfo) -> Bool {
        !hiddenFromAgent(w) && w.onScreen && w.selectable && !w.minimized && !w.offSpace
    }

    /// A standard window on another Space (the user swiped away, or it went full screen). The driver
    /// reaches it with element actions only, in the background.
    private func reachableOffSpace(_ w: ComputahWindowInfo) -> Bool {
        !hiddenFromAgent(w) && w.offSpace && w.selectable && w.layer == 0
    }

    /// The agent's work window while it sits on another Space. Terra then sees that window's own
    /// screenshot instead of the display, and its clicks become element actions in it.
    public private(set) var offSpaceWorkWindow: ComputahWindowInfo?
    /// Cleared by `look(display)` so Terra sees the display it asked for; the next click sets it again.
    private var followWorkWindow = true

    /// macOS's own answer for which window is on top at a global point (panels like the system search
    /// field included), and which app has keyboard focus. Set by the app; tests leave them nil.
    public var systemWindowAt: ((CGPoint) -> ComputahWindowInfo?)?
    public var systemFocusedPID: (() -> UInt32?)?
    public var systemFrontWindow: ((UInt32) -> ComputahWindowInfo?)?

    /// Front-to-back on-screen windows from the window server, skipping our own (unless practice surfaces),
    /// the menu bar, the Dock and other system chrome (layer 20 and above).
    public static func windowServerTopmost(at p: CGPoint, ownVisible: Set<UInt32>) -> ComputahWindowInfo? {
        windowServerFront(ownVisible: ownVisible) { $0.contains(p) }
    }

    /// The frontmost on-screen window of `pid` from the window server.
    public static func windowServerFrontWindow(pid: UInt32) -> ComputahWindowInfo? {
        // A full-screen browser can place a separate 68 pt toolbar above its actual window.
        windowServerFront(ownVisible: [], pid: pid) { $0.width > 90 && $0.height > 90 }
    }

    /// Passive floating overlay windows (e.g. voice-dictation HUDs like Aqua Voice at layer > 0 owned by
    /// non-regular accessory apps that do not hold keyboard focus) must never steal clicks or typing from
    /// real app windows underneath them. Focused accessory panels (Spotlight, Raycast) remain clickable.
    public nonisolated static func isPassiveOverlayWindow(
        layer: Int,
        ownerName: String,
        isRegularApp: Bool,
        isFocusedApp: Bool
    ) -> Bool {
        if passThroughOwners.contains(ownerName) { return true }
        if layer > 0 && !isRegularApp && !isFocusedApp { return true }
        return false
    }

    private static func windowServerFront(ownVisible: Set<UInt32>, pid only: UInt32? = nil, where match: (CGRect) -> Bool) -> ComputahWindowInfo? {
        let own = Int(ProcessInfo.processInfo.processIdentifier)
        let focusedPID = only == nil ? accessibilityFocusedPID() : nil
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int, let num = w[kCGWindowNumber as String] as? Int,
                  let layer = w[kCGWindowLayer as String] as? Int, layer < 1000,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  only.map({ UInt32(pid) == $0 }) ?? true,
                  match(CGRect(x: x, y: y, width: width, height: height)) else { continue }
            if only != nil && layer != 0 { continue }
            if pid == own && !ownVisible.contains(UInt32(num)) { continue }
            if only == nil {
                let owner = w[kCGWindowOwnerName as String] as? String ?? ""
                let isRegular = layer == 0 || NSRunningApplication(processIdentifier: pid_t(pid))?.activationPolicy == .regular
                if isPassiveOverlayWindow(layer: layer, ownerName: owner, isRegularApp: isRegular, isFocusedApp: focusedPID == UInt32(pid)) {
                    continue
                }
            }
            return ComputahWindowInfo(windowID: UInt64(num), pid: UInt32(pid), title: w[kCGWindowName as String] as? String ?? "",
                                      bounds: ComputahRect(x: x, y: y, width: width, height: height), layer: Int32(layer))
        }
        return nil
    }

    /// System processes whose windows sit above apps but never take clicks for them.
    nonisolated private static let passThroughOwners: Set<String> = [
        "Window Server", "Dock", "SystemUIServer", "Control Center", "Notification Center",
        "NotificationCenter", "ControlCenter", "WindowManager", "screencaptureui", "Screenshot",
    ]

    /// The app that currently has keyboard focus, which can be a panel that never becomes frontmost.
    /// Uses the focused UI element (what keystrokes actually reach), falling back to the focused app.
    public static func accessibilityFocusedPID() -> UInt32? {
        let system = AXUIElementCreateSystemWide()
        for attribute in [kAXFocusedUIElementAttribute, kAXFocusedApplicationAttribute] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(system, attribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { continue }
            var pid: pid_t = 0
            if AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 { return UInt32(pid) }
        }
        return nil
    }

    /// The window under a global point. The driver lists standard windows front to back, then floating
    /// ones, so a higher layer wins and list order breaks ties. Open/Save panels are drawn by a helper
    /// process the driver doesn't list; the point lands on the host app's panel window, whose lease acts for it.
    func topmostWindow(at pointCG: CGPoint, in windows: [ComputahWindowInfo]) -> ComputahWindowInfo? {
        if let sys = systemWindowAt?(pointCG) {
            return windows.first { $0.windowID == sys.windowID } ?? sys
        }
        return windows.enumerated()
            .filter { actionable($0.element) && $0.element.bounds.contains(x: Double(pointCG.x), y: Double(pointCG.y)) }
            .min { ($1.element.layer, $0.offset) < ($0.element.layer, $1.offset) }?
            .element
    }

    /// Where `type` and `key` go: the frontmost app's focused window.
    func focusedWindow(in windows: [ComputahWindowInfo]) -> ComputahWindowInfo? {
        if let pid = systemFocusedPID?(), pid != UInt32(ProcessInfo.processInfo.processIdentifier) {
            let own = windows.filter { $0.pid == pid && actionable($0) && $0.layer == 0 }
            // A focused system panel (search) isn't leasable; keystrokes reach it through the frontmost app's lease.
            if let w = own.first(where: \.focused) ?? own.first { return w }
        }
        let eligible = windows.filter { actionable($0) && $0.layer == 0 }
        guard let front = eligible.first else { return nil }
        return eligible.first { $0.pid == front.pid && $0.focused } ?? front
    }

    private func deskMap(windows: [ComputahWindowInfo], shownDisplayID: UInt32) -> String {
        if let app = capturePipeline.sharedApplicationID {
            return "Sharing only \(app). Guide-only mode is active. Explain and annotate only."
        }
        if capturePipeline.restricted { return "Some apps are hidden. Guide only. Explain and annotate only." }
        if displayScreenshotProvider != nil, let fixtureDesktopContext { return fixtureDesktopContext }
        let descriptors = displayDescriptorsOverride ?? ComputahDesktopContext.describeLiveDisplays(cachedDisplays)
        let displayNames = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.info.displayID, $0.name) })
        let map = ComputahDesktopContext.format(
            displays: cachedDisplays,
            descriptors: displayDescriptorsOverride,
            windows: windows.filter { !hiddenFromAgent($0) },
            apps: cachedApps,
            focusedWindowID: focusedWindow(in: windows)?.windowID,
            shownDisplayID: shownDisplayID,
            composerDisplayID: displayForNewTask?(),
            cursorDisplayID: preferredDisplayForComposerSummon()
        )
        // An app can be frontmost with no windows (just launched); say so, plus where keystrokes go.
        let defaultBrowserID = AppLaunch.defaultBrowserBundleID()
        let appName = { (pid: UInt32?) in pid.flatMap { p in NSRunningApplication(processIdentifier: pid_t(p))?.localizedName } }
        let taggedAppName = { (pid: UInt32?) -> String? in
            guard let p = pid, let app = NSRunningApplication(processIdentifier: pid_t(p)) else { return nil }
            return AppLaunch.annotatedAppName(for: app, defaultBrowserID: defaultBrowserID)
        }
        var lines = [map]
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            .compactMap { AppLaunch.annotatedAppName(for: $0, defaultBrowserID: defaultBrowserID) }
        if !running.isEmpty { lines.append("Running apps: \(running.joined(separator: ", "))") }
        if let front = taggedAppName(NSWorkspace.shared.frontmostApplication.map { UInt32($0.processIdentifier) }) {
            lines.append("Frontmost app: \(front)")
        }
        if let focus = appName(systemFocusedPID?()) { lines.append("Keyboard focus: \(focus)") }
        let elsewhere = windows.filter(reachableOffSpace).prefix(8).compactMap { w -> String? in
            guard let name = taggedAppName(w.pid) else { return nil }
            let disp = ComputahWindowSelector.ownerDisplayID(for: w, displays: cachedDisplays).flatMap { displayNames[$0] }
            let onDisp = disp.map { " on \($0)" } ?? ""
            return w.title.isEmpty ? "\(name)\(onDisp)" : "\(name) (\(w.title.prefix(40)))\(onDisp)"
        }
        if !elsewhere.isEmpty { lines.append("Windows on other desktops (open brings one here): \(elsewhere.joined(separator: ", "))") }
        if let w = offSpaceWorkWindow { lines.append(Self.offSpaceLine(app: appName(w.pid) ?? "the app", title: w.title)) }
        if preferences.appNotesEnabled, !appNotes.isEmpty {
            var visibleNames: [String] = []
            if let front = appName(NSWorkspace.shared.frontmostApplication.map { UInt32($0.processIdentifier) }) {
                visibleNames.append(front)
            }
            if let focus = appName(systemFocusedPID?()) { visibleNames.append(focus) }
            if let kt = keyboardTarget, let targetName = appName(kt.pid) { visibleNames.append(targetName) }
            for w in windows where !hiddenFromAgent(w) && w.onScreen {
                if let name = appName(w.pid) ?? cachedApps.first(where: { $0.pid == w.pid })?.name {
                    visibleNames.append(name)
                }
            }
            if let section = AppNotesStore.promptSection(forActiveApps: visibleNames, notes: appNotes) {
                lines.append(section)
            }
        }
        if preferences.guideOnly {
            lines.append("Guide-only mode is active: explain, point, circle, spotlight, label, or show widgets only; never open apps, click, drag, scroll, type, or press keys.")
        }
        if let drawings = drawingsSummary() { lines.append(drawings) }
        return lines.joined(separator: "\n")
    }

    private func captureScreen(_ id: UInt32, minFrameNS: UInt64 = 0) async throws -> (jpegData: Data, width: Int, height: Int, boundsCG: CGRect) {
        if let provider = displayScreenshotProvider { return try await provider(id) }
        return try await capturePipeline.captureDisplaySnapshot(
            displayID: id,
            maxSide: 1280,
            keepingOwnWindows: agentVisibleOwnWindowNumbers?() ?? [],
            minFrameNS: minFrameNS
        )
    }

    /// Captures the display Terra is looking at, builds the desk map, and registers the screenshot
    /// as the observation every following tool call is grounded on.
    @discardableResult
    public func observeScreen(displayID: UInt32? = nil, minFrameNS: UInt64 = 0) async throws -> (observation: Observation, frame: CapturedFrame) {
        guard let client = computahClient else {
            throw ComputahClientError.binaryNotFound("Live computah driver is not started")
        }
        if cachedDisplays.isEmpty { await refreshDisplays() }
        let target = displayID ?? shownDisplayID ?? displayForNewTask?() ?? cachedDisplays.first(where: \.isMain)?.displayID ?? CGMainDisplayID()

        let windows: [ComputahWindowInfo]
        let shot: (jpegData: Data, width: Int, height: Int, boundsCG: CGRect)
        if capturePipeline.restricted {
            windows = []
            shot = try await captureScreen(target, minFrameNS: minFrameNS)
        } else if displayID == nil, followWorkWindow, let kt = keyboardTarget {
            windows = (try? await client.listWindows()) ?? []
            if let work = windows.first(where: { $0.windowID == kt.windowID && reachableOffSpace($0) }),
               let seen = try? await observeOffSpaceWindow(work, windows: windows, client: client) {
                return seen
            }
            shot = try await captureScreen(target, minFrameNS: minFrameNS)
        } else {
            // Overlap window listing with warm display capture so both complete together instead of serially.
            async let windowsTask = client.listWindows()
            async let shotTask = captureScreen(target, minFrameNS: minFrameNS)
            windows = (try? await windowsTask) ?? []
            shot = try await shotTask
        }
        offSpaceWorkWindow = nil
        if !Set(windows.map(\.pid)).isSubset(of: cachedApps.map(\.pid)), let apps = try? await client.listApps() {
            cachedApps = apps
        }
        shownDisplayID = target

        let display = cachedDisplays.first { $0.displayID == target }
        let boundsCG = display?.bounds.cgRect ?? shot.boundsCG
        let name = capturePipeline.sharedApplicationID ?? (displayDescriptorsOverride ?? ComputahDesktopContext.describeLiveDisplays(cachedDisplays))
            .first { $0.info.displayID == target }?.name ?? "Display \(target)"
        nextScreenFrameID += 1
        let frameID = nextScreenFrameID
        latestFrameCGImage = CGImageSourceCreateWithData(shot.jpegData as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }

        let frame = CapturedFrame(
            frameID: frameID, width: shot.width, height: shot.height,
            windowID: UInt64(target), windowBoundsCG: boundsCG, displayID: target,
            displayScale: CGFloat(display?.scale ?? 2.0),
            lumaGrid16x16: [], targetCropHash: frameID, jpegData: shot.jpegData
        )
        capturePipeline.mailbox.publish(frame)
        let obs = Observation(
            frameID: frameID,
            epoch: coordinator.stateEpoch,
            displayGeneration: coordinator.displayGeneration,
            windowID: UInt64(target),
            windowTitle: name,
            windowBoundsCG: boundsCG,
            transform: CoordinateTransform(
                displayGeneration: coordinator.displayGeneration, displayID: target,
                primaryDisplayHeight: primaryDisplayHeight, targetBoundsCG: boundsCG,
                imagePixelSize: CGSize(width: shot.width, height: shot.height),
                backingScaleFactor: CGFloat(display?.scale ?? 2.0)
            ),
            snapshotID: "screen-\(target)-\(frameID)",
            regionRevision: frameID,
            targetRegionHash: frameID,
            desktopContext: deskMap(windows: windows, shownDisplayID: target)
        )
        coordinator.registerObservation(obs)
        return (obs, frame)
    }

    /// Reads and moves the real pointer (set by the app; tests inject fakes so nothing moves).
    public var currentPointer: (() -> CGPoint)?
    public var movePointer: ((CGPoint) -> Void)?

    nonisolated static func isSpacesChord(_ chord: String?) -> Bool {
        guard let c = chord?.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "control", with: "ctrl") else { return false }
        return ["ctrl+left", "ctrl+right", "ctrl+up", "ctrl+down"].contains(c)
    }

    /// The kinds of physical input the takeover monitor sees.
    public enum PhysicalInput: Sendable { case pointerMove, click, keystroke }

    /// Whether the user's own input collides with the agent and should pause it. The agent works in
    /// the background, so the user can keep using other apps; input only collides while the agent holds
    /// real control for an action, or when it lands in the app the agent is working in.
    public nonisolated static func inputCollides(_ input: PhysicalInput, agentHoldsControl: Bool,
                                                 workPID: UInt32?, inputPID: UInt32?) -> Bool {
        if agentHoldsControl { return true }
        switch input {
        case .pointerMove: return false
        case .click, .keystroke: return workPID != nil && inputPID == workPID
        }
    }

    public var agentHoldsControl: Bool { computahClient?.holdingForeground ?? false }
    public var agentWorkPID: UInt32? { keyboardTarget?.pid }

    /// Where typing goes in this task: the window last clicked or typed into.
    private var keyboardTarget: ComputahWindowInfo?
    private var keysFollowFocus = false
    private var focusBeforeChord: UInt32?

    /// Shortcuts that act on the system rather than an app: open search, switch apps or Spaces.
    nonisolated static func isSystemChord(_ chord: String?) -> Bool {
        guard let c = chord?.lowercased().replacingOccurrences(of: " ", with: "") else { return false }
        let normalized = c.replacingOccurrences(of: "command", with: "cmd").replacingOccurrences(of: "control", with: "ctrl")
        return ["cmd+space", "ctrl+left", "ctrl+right", "ctrl+up", "ctrl+down"].contains(normalized)
    }

    /// The window id the driver reports as actually on top in a covered_target refusal.
    nonisolated static func coveringWindowID(_ message: String?) -> UInt64? {
        guard let message else { return nil }
        for pattern in [#"same-app window (\d+)"#, #"covered by window Some\(\(\d+, (\d+)\)\)"#] {
            if let r = message.range(of: pattern, options: .regularExpression) {
                let digits = message[r].split(whereSeparator: { !$0.isNumber }).last
                if let digits, let id = UInt64(digits) { return id }
            }
        }
        return nil
    }

    /// Short stable ids ("d1", "d2", ...) for drawings, so the agent can name exactly what to remove.
    private var drawingAliases: [String: String] = [:]
    private var nextDrawingAlias = 0

    private func alias(for engineID: String) -> String {
        if let a = drawingAliases[engineID] { return a }
        nextDrawingAlias += 1
        let a = "d\(nextDrawingAlias)"
        drawingAliases[engineID] = a
        return a
    }

    /// Removes only the named drawings (or one display's, or all when asked). Returns -1 if nothing was named.
    private func clearDrawings(_ p: CommandPayload) -> Int {
        if p.clearAll {
            drawQueue.removeAll()
            overlayEngine.clearAllAnnotations()
            drawingAliases.removeAll()
            dismissAllWidgets()
            return 0
        }
        if let ids = p.clearIDs, !ids.isEmpty {
            let wanted = Set(ids)
            let queued = drawQueue.count
            drawQueue.removeAll { command in
                wanted.contains(command.commandID) || command.payload.drawingID.map(wanted.contains) == true
            }
            var removed = overlayEngine.removeAnnotations { id, _ in wanted.contains(drawingAliases[id] ?? "") || wanted.contains(id) }
            removed += queued - drawQueue.count
            for wid in wanted where activeWidgets.contains(where: { $0.id == wid }) {
                dismissWidget(id: wid)
                removed += 1
            }
            return removed
        }
        if let display = p.targetDisplayID, let bounds = cachedDisplays.first(where: { $0.displayID == display })?.bounds.cgRect {
            var removed = overlayEngine.removeAnnotations { _, c in bounds.contains(c) }
            for w in activeWidgets where bounds.contains(w.anchorCG) {
                dismissWidget(id: w.id)
                removed += 1
            }
            return removed
        }
        return -1
    }

    /// Drawings currently on screen, grouped by display, for the desk map.
    private func drawingsSummary() -> String? {
        let items = overlayEngine.annotationSummaries()
        let widgetLines = activeWidgets.filter { $0.phase != .dismissing }.map { w in
            "  \(w.id) widget \"\(w.title.prefix(40))\""
        }
        guard !items.isEmpty || !widgetLines.isEmpty else { return nil }
        let names = Dictionary(uniqueKeysWithValues: (displayDescriptorsOverride ?? ComputahDesktopContext.describeLiveDisplays(cachedDisplays)).map { ($0.info.displayID, $0.name) })
        let lines = items.map { item -> String in
            let display = cachedDisplays.first { $0.bounds.cgRect.contains(item.centerCG) }
            let place = display.map { names[$0.displayID] ?? "Display \($0.displayID)" } ?? "off screen"
            let text = item.text.map { " \"\($0.prefix(40))\"" } ?? ""
            let look = overlayEngine.label(id: item.id).map { " \(Int($0.fontSize))pt \($0.colorHex) \($0.style.rawValue)" } ?? ""
            return "  \(alias(for: item.id)) \(item.kind)\(text)\(look) on \(place)"
        }
        return (["Drawings:"] + lines + widgetLines).joined(separator: "\n")
    }

    /// Last observed snapshot per window. The driver keeps a ring of recent snapshots, so actions reuse
    /// this one and only re-observe when the driver calls it stale or the window moved.
    private var windowSnapshots: [UInt64: Observation] = [:]
    private static let reobserveRefusals: Set<String> = ["stale_snapshot", "window_moved", "stale_element", "lease_revoked", "unknown_lease", "user_active"]

    /// Appends one line per action to ~/Library/Logs/ComputahLive/live.log (timings and outcomes, never typed text).
    nonisolated static func log(_ line: String) {
        // Tests never write to the user's log.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              !Bundle.main.bundlePath.hasSuffix(".xctest"), NSClassFromString("XCTestCase") == nil else { return }
        let url = ProcessInfo.processInfo.environment["COMPUTAH_LIVE_LOG"].map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ComputahLive/live.log")
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        appendLogLine("\(stamp.string(from: Date())) \(line)\n", to: url)
    }

    /// Plain words for a refusal code, for the person rather than the model.
    nonisolated static func plainProblem(_ code: String?) -> String {
        switch code ?? "" {
        case "foreground_disabled": return "Turn on Take focus for actions to use this shortcut."
        case "covered_target": return "That window is covered by another window."
        case "no_window_at_point": return "There's no app window at that spot."
        case "no_focused_window": return "There's no window to type into yet."
        case "focus_unchanged": return "The shortcut didn't move the focus."
        case "stale_input_context", "stale_snapshot", "stale_element", "window_moved", "target_moved_or_content_changed":
            return "The screen changed before that step could run."
        case "user_active": return "You were using that app, so the step waited."
        case "blocked_app": return "That app is off limits."
        case "secure_input", "password_field", "sensitive_field", "secure_input_or_locked", "screen_locked":
            return "A password field or the lock screen blocked that step."
        case "blocked_key_chord": return "That key combination is blocked."
        case "off_space": return "That window is on another desktop, where that step can't reach it."
        case "permission_denied": return "macOS permissions blocked that step."
        case "app_not_found": return "That app isn't installed."
        case "read_only_mode": return "Read-only mode is on, so nothing was clicked or typed."
        default: return "That step didn't work."
        }
    }

    /// Hides a dismissible issue; the same kind stays hidden until a different issue comes up.
    public func dismissIssue() {
        guard let current = issue, current.dismissible else { return }
        dismissedIssueKind = current.kind
        issue = nil
    }

    /// Acts on an issue's button.
    public func perform(_ action: LiveIssue.Action) {
        if let url = action.settingsURL {
            NSWorkspace.shared.open(url)
            return
        }
        switch action {
        case .enterKey, .chooseModel: NotificationCenter.default.post(name: .liveIssueEnterKey, object: nil)
        case .openSpendLimit: NotificationCenter.default.post(name: .liveIssueOpenSpendLimit, object: nil)
        case .retry: retryConnection()
        case .cancelReconnect: cancelReconnect()
        default: break
        }
    }

    /// The server refused the API key: stop and say so.
    func handleKeyRejected() {
        let provider = preferences.model.provider
        issue = LiveIssue.keyRejected(for: provider)
        isSessionRunning = false
        taskLabel = "Your \(provider == .offlineRehearsal ? "OpenAI" : provider.shortName) key was rejected. Check Settings."
        refreshUIState()
    }

    /// A task title fit for the status pill: plain words, no underscores, at most 40 characters.
    nonisolated static func pillTitle(_ raw: String) -> String {
        let words = raw.replacingOccurrences(of: "_", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count > 40 ? String(words.prefix(39)) + "…" : words
    }

    nonisolated private static let logLock = NSLock()
    /// live.log stays under this size; the previous file is kept once as live.log.1.
    nonisolated static let logCapBytes = 5 * 1024 * 1024

    /// Appends a line, first moving a full log aside as `<name>.1` (replacing the older backup).
    nonisolated static func appendLogLine(_ line: String, to url: URL, capBytes: Int = logCapBytes) {
        logLock.lock()
        defer { logLock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size + line.utf8.count > capBytes {
            let backup = url.appendingPathExtension("1")
            try? fm.removeItem(at: backup)
            try? fm.moveItem(at: url, to: backup)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    nonisolated static func offSpaceLine(app: String, title: String) -> String {
        let name = title.isEmpty ? app : "\(app) — \"\(title.prefix(48))\""
        return "Working in \(name) on another desktop: the screenshot shows only that window. "
            + "Clicks press its controls and typing goes to it; dragging and hovering can't reach it there."
    }

    /// Shows Terra the off-Space work window: the driver's screenshot of that window becomes the
    /// observation, and the window's accessibility snapshot is kept for turning clicks into element actions.
    private func observeOffSpaceWindow(_ w: ComputahWindowInfo, windows: [ComputahWindowInfo],
                                       client: ComputahProcessClient) async throws -> (observation: Observation, frame: CapturedFrame) {
        let (windowObs, image) = try await observeWindowWithImage(w, client: client, screenshot: true)
        guard let image, let jpeg = Self.imageData(fromDataURL: image.dataURL) else {
            throw ComputahClientError.invalidResponse("no screenshot of the off-Space window")
        }
        windowSnapshots[w.windowID] = windowObs
        offSpaceWorkWindow = w
        let bounds = image.capturedBounds.cgRect.isEmpty ? windowObs.windowBoundsCG : image.capturedBounds.cgRect
        let displayID = ComputahWindowSelector.ownerDisplayID(for: w, displays: cachedDisplays) ?? shownDisplayID ?? 0
        let scale = CGFloat(cachedDisplays.first { $0.displayID == displayID }?.scale ?? 2.0)
        nextScreenFrameID += 1
        let frameID = nextScreenFrameID
        latestFrameCGImage = CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        let size = CGSize(width: Int(image.width), height: Int(image.height))
        let frame = CapturedFrame(
            frameID: frameID, width: Int(size.width), height: Int(size.height),
            windowID: w.windowID, windowBoundsCG: bounds, displayID: displayID, displayScale: scale,
            lumaGrid16x16: [], targetCropHash: frameID, jpegData: jpeg
        )
        capturePipeline.mailbox.publish(frame)
        let obs = Observation(
            frameID: frameID, epoch: coordinator.stateEpoch, displayGeneration: coordinator.displayGeneration,
            windowID: w.windowID, windowTitle: w.title, windowBoundsCG: bounds,
            transform: CoordinateTransform(
                displayGeneration: coordinator.displayGeneration, displayID: displayID,
                primaryDisplayHeight: primaryDisplayHeight, targetBoundsCG: bounds,
                imagePixelSize: size, backingScaleFactor: scale
            ),
            snapshotID: "\(Self.offSpacePrefix)\(w.windowID)-\(frameID)",
            regionRevision: frameID, targetRegionHash: frameID,
            desktopContext: deskMap(windows: windows, shownDisplayID: shownDisplayID ?? displayID)
        )
        coordinator.registerObservation(obs)
        return (obs, frame)
    }

    nonisolated static let offSpacePrefix = "offspace-"

    nonisolated static func imageData(fromDataURL url: String) -> Data? {
        guard let comma = url.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...]))
    }

    /// The control under `point` in an off-Space window's snapshot, as the element its action targets.
    /// Prefers real controls (buttons, links, fields, checkboxes) over the groups and text around them,
    /// then the smallest. Scrolling takes the smallest scrollable container instead.
    nonisolated static func offSpaceElement(at point: CGPoint, kind: CommandKind, in elements: [ComputahElementSummary]) -> ComputahElementSummary? {
        let under = elements.filter { $0.bounds?.contains(x: Double(point.x), y: Double(point.y)) ?? false }
        let role = { (e: ComputahElementSummary) in e.role.lowercased().replacingOccurrences(of: "ax", with: "", options: .anchored) }
        let candidates: [ComputahElementSummary]
        switch kind {
        case .scroll:
            candidates = under.filter { $0.flags.contains("scrollable") || ["table", "outline", "list", "scrollarea", "webarea"].contains(role($0)) }
        case .click, .doubleClick, .rightClick:
            candidates = under.filter { $0.verbs.contains("click") }
        default:
            return nil
        }
        let controls: Set<String> = ["button", "link", "checkbox", "radiobutton", "textfield", "textarea", "searchfield", "combobox",
                                     "popupbutton", "menubutton", "menuitem", "tab", "disclosuretriangle", "slider", "cell", "row", "switch"]
        return candidates.min { a, b in
            let ca = controls.contains(role(a)) ? 0 : 1, cb = controls.contains(role(b)) ? 0 : 1
            return ca != cb ? ca < cb : (a.bounds?.area ?? .infinity) < (b.bounds?.area ?? .infinity)
        }
    }

    /// Turns a point action grounded on the off-Space window's screenshot into an element action on its
    /// snapshot `obs`, or names why it can't reach that window.
    private func offSpacePayload(_ payload: CommandPayload, kind: CommandKind, point: CGPoint?, obs: Observation) -> Result<CommandPayload, ComputahProtocolError> {
        func refuse(_ why: String) -> Result<CommandPayload, ComputahProtocolError> {
            .failure(ComputahProtocolError(code: "off_space", message: "\(why) The window is on another desktop.", refusal: "off_space"))
        }
        var out = payload
        out.activateTarget = false
        switch kind {
        case .text, .hotkey:
            guard kind == .text, let point else { return .success(out) }
            guard let field = obs.editableElement(atCGPoint: point) else { return refuse("No text field is at that point.") }
            out.elementToken = field.elementToken; out.elementID = field.elementID
            return .success(out)
        case .click, .doubleClick, .rightClick, .scroll:
            guard let point, let el = Self.offSpaceElement(at: point, kind: kind, in: obs.computahElements) else {
                return refuse(kind == .scroll ? "Nothing scrollable is at that point." : "No control is at that point.")
            }
            out.elementToken = el.elementToken; out.elementID = el.elementID
            return .success(out)
        default:
            return refuse("Dragging and hovering can't reach it.")
        }
    }

    private func observeWindow(_ w: ComputahWindowInfo, client: ComputahProcessClient) async throws -> Observation {
        try await observeWindowWithImage(w, client: client, screenshot: false).0
    }

    /// Leases (cached per window) and observes the window an action targets. Without a screenshot the
    /// driver still calibrates points to window coordinates, and the fresh snapshot id passes its stale checks.
    private func observeWindowWithImage(_ w: ComputahWindowInfo, client: ComputahProcessClient,
                                        screenshot: Bool) async throws -> (Observation, ComputahCapturedImage?) {
        var lastError: Error = ComputahClientError.missingLease
        for _ in 0..<2 {
            do {
                let lease: ComputahStartResponse
                if let cached = leases[w.windowID] {
                    lease = cached
                } else {
                    lease = try await client.startLease(ComputahStartRequest(
                        sessionID: "computah-live", pid: w.pid, windowID: w.windowID, deliveryMode: .background, resetUserStop: true
                    ))
                    leases[w.windowID] = lease
                }
                let resp = try await client.observe(ComputahObserveRequest(
                    leaseID: lease.leaseID, generation: lease.generation, windowID: w.windowID, disableDiffing: true, includeScreenshot: screenshot
                ))
                let bounds = resp.bounds.cgRect
                return (Observation(
                    frameID: 0, epoch: coordinator.stateEpoch, displayGeneration: coordinator.displayGeneration,
                    windowID: resp.windowID, windowTitle: resp.title, windowBoundsCG: bounds,
                    transform: CoordinateTransform(
                        displayGeneration: coordinator.displayGeneration, displayID: 0, primaryDisplayHeight: primaryDisplayHeight,
                        targetBoundsCG: bounds, imagePixelSize: bounds.size
                    ),
                    leaseID: resp.leaseID, leaseGeneration: resp.generation, snapshotID: resp.snapshotID,
                    regionRevision: 0, targetRegionHash: 0,
                    computahElements: resp.elements, computahScaleX: resp.scaleX, computahScaleY: resp.scaleY,
                    computahImageWidth: resp.imageWidth, computahImageHeight: resp.imageHeight
                ), resp.screenshot)
            } catch {
                lastError = error
                leases[w.windowID] = nil
            }
        }
        throw lastError
    }

    /// Runs one pointer or keyboard action: map the point through the screenshot it was grounded on,
    /// pick the window on top there (or the focused window for keys), lease and observe it, act with the
    /// foreground lock held for this action only, then reply with a fresh screenshot.
    private func executeLiveAction(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        func refused(_ code: String, _ message: String) -> ComputahActionReceipt {
            ComputahActionReceipt(ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: proposal.kind.rawValue,
                                  elapsedMS: LiveClock.elapsedMilliseconds(since: startNS), refusalCode: code, message: message, effectKind: "refused")
        }
        let source = proposal.sourceObservation
        let pointsCG = proposal.payload.points.map { source.transform.normalizedToCGDesktop($0) }
        // type with x, y clicks that field first, so it targets the window under the point like a click.
        let usesPointer = proposal.kind != .text && proposal.kind != .hotkey || (proposal.kind == .text && proposal.targetPointCG != nil)
        var receipt: ComputahActionReceipt
        do {
            // An earlier action may have changed the screen since this one was issued.
            guard let latest = coordinator.latestObservation, source.matchesLiveTarget(latest) else {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "stale_input_context", message: "The screen changed after this action was issued; use the new screenshot."))
            }
            let windows = try await client.listWindows()
            let tList = LiveClock.elapsedMilliseconds(since: startNS)
            let anchor = proposal.kind == .drag ? pointsCG.first : proposal.targetPointCG
            let systemChord = proposal.kind == .hotkey && Self.isSystemChord(proposal.payload.hotkeyChord)
            if systemChord && !preferences.preferForegroundControl {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "foreground_disabled", message: "System shortcuts require Take focus for actions."))
            }
            // Spaces switch on the display under the pointer: put it on the display Terra is looking at.
            if systemChord, Self.isSpacesChord(proposal.payload.hotkeyChord), let shown = shownDisplayID,
               let bounds = cachedDisplays.first(where: { $0.displayID == shown })?.bounds.cgRect,
               !bounds.contains(currentPointer?() ?? .zero) {
                movePointer?(CGPoint(x: bounds.midX, y: bounds.midY))
            }
            // Typing and app shortcuts go to the window the agent last worked in (delivered in the
            // background, whatever has the user's focus); system shortcuts go to the real focus.
            // A dialog the work app opened (Save, Open, an alert) sits in front of its window: keys go there.
            let workWindow = keyboardTarget.flatMap { kt -> ComputahWindowInfo? in
                guard let i = windows.firstIndex(where: { $0.windowID == kt.windowID && (actionable($0) || reachableOffSpace($0)) }) else { return nil }
                return windows[..<i].first { $0.pid == kt.pid && $0.layer == 0 && actionable($0) } ?? windows[i]
            }
            // Grounded on the off-Space window's own screenshot: act on that window, never on whatever
            // window sits at the same coordinates on the user's current desktop.
            let groundedOffSpace = source.snapshotID.hasPrefix(Self.offSpacePrefix)
            let offSpaceTarget = groundedOffSpace ? windows.first { $0.windowID == source.windowID && reachableOffSpace($0) } : nil
            if groundedOffSpace, offSpaceTarget == nil {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "stale_input_context", message: "That window is back on screen or gone; use the new screenshot."))
            }
            // Never type into whatever the user happens to have focused: keys go to the agent's work
            // window, or follow focus only right after the agent itself moved it with a system shortcut.
            if !usesPointer, !systemChord, proposal.toolCallID != instantCallID, keysFollowFocus, let before = focusBeforeChord, systemFocusedPID?() == before {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "focus_unchanged", message: "Focus didn't move after the shortcut; check the screenshot before typing."))
            }
            if systemChord { focusBeforeChord = systemFocusedPID?() }
            let target: ComputahWindowInfo?
            if proposal.toolCallID == instantCallID, proposal.kind == .hotkey {
                let visible = windows.filter { $0.bounds.cgRect.intersects(source.windowBoundsCG) }
                target = offSpaceTarget ?? focusedWindow(in: visible)
            } else {
                target = (systemChord ? nil : offSpaceTarget) ?? (usesPointer
                    ? anchor.flatMap { topmostWindow(at: $0, in: windows) }
                    : (systemChord || keysFollowFocus ? focusedWindow(in: windows) : workWindow))
            }
            if let target {
                // Snapshots from before a Stop, takeover or display change belong to a dead epoch and lease.
                let cached = windowSnapshots[target.windowID].flatMap { $0.epoch == coordinator.stateEpoch ? $0 : nil }
                var windowObs: Observation
                if let cached { windowObs = cached } else { windowObs = try await observeWindow(target, client: client) }
                windowSnapshots[target.windowID] = windowObs
                let tObserve = LiveClock.elapsedMilliseconds(since: startNS)
                guard isCurrent(epoch) else { return }
                var payload = proposal.payload
                payload.points = pointsCG
                payload.normalizedCoordinates = false
                let offSpace = reachableOffSpace(target)
                func forOffSpace(_ obs: Observation) throws -> CommandPayload {
                    guard offSpace else { return payload }
                    switch offSpacePayload(payload, kind: proposal.kind, point: proposal.targetPointCG, obs: obs) {
                    case .success(let p): return p
                    case .failure(let err): throw ComputahClientError.driverError(err)
                    }
                }
                let windowProposal = ValidatedActionProposal(
                    commandID: proposal.commandID, toolCallID: proposal.toolCallID, kind: proposal.kind,
                    sourceObservation: windowObs, validatedAtMonotonicNS: proposal.validatedAtMonotonicNS,
                    payload: try forOffSpace(windowObs), targetPointCG: usesPointer ? proposal.targetPointCG : nil,
                    approvedByReview: proposal.approvedByReview, stayInBackground: offSpace || !preferences.preferForegroundControl
                )
                receipt = await client.execute(proposal: windowProposal, liveObservation: windowObs, coordinator: coordinator)
                var acted = target
                if !receipt.ok, Self.reobserveRefusals.contains(receipt.refusalCode ?? ""), isCurrent(epoch) {
                    windowObs = try await observeWindow(target, client: client)
                    windowSnapshots[target.windowID] = windowObs
                    let retry = ValidatedActionProposal(
                        commandID: proposal.commandID, toolCallID: proposal.toolCallID, kind: proposal.kind,
                        sourceObservation: windowObs, validatedAtMonotonicNS: proposal.validatedAtMonotonicNS,
                        payload: try forOffSpace(windowObs), targetPointCG: usesPointer ? proposal.targetPointCG : nil,
                        approvedByReview: proposal.approvedByReview, stayInBackground: offSpace || !preferences.preferForegroundControl)
                    receipt = await client.execute(proposal: retry, liveObservation: windowObs, coordinator: coordinator)
                }
                if !receipt.ok, !offSpace, receipt.refusalCode == "covered_target", isCurrent(epoch),
                   let topID = Self.coveringWindowID(receipt.message), topID != target.windowID,
                   let top = windows.first(where: { $0.windowID == topID && actionable($0) }) {
                    // The driver saw a different window on top (overlapping windows): act on that one.
                    let topObs = try await observeWindow(top, client: client)
                    windowSnapshots[top.windowID] = topObs
                    let retry = ValidatedActionProposal(
                        commandID: proposal.commandID, toolCallID: proposal.toolCallID, kind: proposal.kind,
                        sourceObservation: topObs, validatedAtMonotonicNS: proposal.validatedAtMonotonicNS,
                        payload: payload, targetPointCG: usesPointer ? proposal.targetPointCG : nil,
                        approvedByReview: proposal.approvedByReview, stayInBackground: !preferences.preferForegroundControl)
                    receipt = await client.execute(proposal: retry, liveObservation: topObs, coordinator: coordinator)
                    acted = top
                }
                if !receipt.ok, preferences.preferForegroundControl, !offSpace, receipt.refusalCode == "covered_target", isCurrent(epoch), usesPointer {
                    // Another app's window overlaps the target: bring the target's app forward for this one click.
                    var raised = payload
                    raised.activateTarget = true
                    let retry = ValidatedActionProposal(
                        commandID: proposal.commandID, toolCallID: proposal.toolCallID, kind: proposal.kind,
                        sourceObservation: windowObs, validatedAtMonotonicNS: proposal.validatedAtMonotonicNS,
                        payload: raised, targetPointCG: proposal.targetPointCG, approvedByReview: proposal.approvedByReview)
                    receipt = await client.execute(proposal: retry, liveObservation: windowObs, coordinator: coordinator)
                    acted = target
                }
                if !receipt.ok { Self.log("refused \(receipt.refusalCode ?? "unknown")") }
                if !receipt.ok { leases[target.windowID] = nil; windowSnapshots[target.windowID] = nil }
                if receipt.ok {
                    // A system shortcut moves focus somewhere new (search, another app); keys follow focus
                    // until the agent clicks somewhere, which makes that window the work window.
                    if systemChord { keyboardTarget = nil; keysFollowFocus = true }
                    else if usesPointer { keyboardTarget = acted; keysFollowFocus = false; followWorkWindow = true }
                }
                Self.log(String(format: "%@%@ pid=%u wid=%llu list=%.0fms observe=%.0fms%@ total=%.0fms ok=%@ %@ chars=%d",
                                proposal.kind.rawValue, proposal.payload.hotkeyChord.map { " " + $0 } ?? "",
                                target.pid, target.windowID, tList, tObserve - tList, cached == nil ? "" : "(cached)",
                                LiveClock.elapsedMilliseconds(since: startNS), receipt.ok ? "true" : "false",
                                receipt.refusalCode ?? "", proposal.payload.text?.count ?? 0))
            } else if usesPointer {
                receipt = refused("no_window_at_point", "No app window is under that point (menu bar, Dock and desktop are not clickable here). Use key instead.")
            } else {
                receipt = refused("no_focused_window", "Click the field or window you want to type into first.")
            }
        } catch let ComputahClientError.driverError(err) {
            receipt = refused(err.refusal ?? err.code, err.message)
        } catch {
            receipt = refused("driver_error", error.localizedDescription)
        }
        guard isCurrent(epoch) else { return }
        let doneNS = LiveClock.monotonicNanoseconds()
        let settleNS: UInt64 = [.click, .doubleClick, .rightClick, .drag].contains(proposal.kind) ? 30_000_000 : 18_000_000
        try? await Task.sleep(nanoseconds: settleNS)
        // Background input leaves focus where it was; only a system shortcut or a focus click moves it.
        let movesFocus = proposal.kind == .hotkey && Self.isSystemChord(proposal.payload.hotkeyChord) || proposal.payload.activateTarget
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: receipt.ok && movesFocus, doneNS: doneNS,
                              minFrameNS: doneNS + settleNS, kind: proposal.kind.rawValue)
    }

    /// Launches an app by name if needed (set by the app; tests inject a fake). Returns its pid.
    public var launchApp: ((String) async -> UInt32?)?

    /// `open(app)`: launch or switch to an app and bring its front window forward through the driver,
    /// on whatever display or Space it is on. Keys then follow focus into it.
    private func executeOpenApp(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        let name = (proposal.payload.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var receipt = ComputahActionReceipt(ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "open",
                                            elapsedMS: 0, refusalCode: "app_not_found", message: "No app named \(name).")
        if let pid = await launchApp?(name) {
            var window: ComputahWindowInfo?
            func usable(_ w: ComputahWindowInfo) -> Bool {
                w.pid == pid && w.layer == 0 && w.bounds.width > 90 && w.bounds.height > 90
            }
            for _ in 0..<24 {
                guard isCurrent(epoch) else { return }
                if frontAppPID() == pid, let front = systemFrontWindow?(pid), usable(front), actionable(front) {
                    window = front
                    break
                }
                let windows = (try? await client.listWindows()) ?? []
                // Windows on another desktop count too: bringing the app forward switches to that desktop.
                window = windows.first { usable($0) && actionable($0) }
                    ?? windows.first { usable($0) && reachableOffSpace($0) }
                if window != nil || !isCurrent(epoch) { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            var raised = false
            var openedWindow: ComputahWindowInfo?
            if let window, isCurrent(epoch) {
                let alreadyFrontOnScreen = actionable(window)
                    && (systemFocusedPID?() == pid || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid_t(pid))
                if alreadyFrontOnScreen {
                    raised = true
                    openedWindow = window
                } else if let obs = try? await observeWindow(window, client: client), let lease = obs.leaseID,
                          let fg = try? await client.foreground(leaseID: lease, windowID: window.windowID, reason: "open_app", maxDurationMS: 2_000) {
                    _ = try? await client.endForeground(leaseID: lease, foregroundID: fg.foregroundID, reason: "open_app_done")
                    raised = true
                } else {
                    // A Space switch can finish after the driver's foreground request returns.
                    let landed = await Navigation.verify(pid: pid, valid: { self.isCurrent(epoch) },
                        focused: frontAppPID, window: { self.systemFrontWindow?(pid) }, attempts: 24)
                    guard isCurrent(epoch) else { return }
                    let refreshedWindows = (try? await client.listWindows()) ?? []
                    let onScreenNow = landed ?? refreshedWindows.first { usable($0) && actionable($0) }
                    let isFront = systemFocusedPID?() == pid
                        || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid_t(pid)
                    if let onScreenNow, isFront || landed != nil {
                        raised = true
                        openedWindow = onScreenNow
                    }
                }
                if raised {
                    offSpaceWorkWindow = nil
                    windowSnapshots[window.windowID] = nil
                    let finalWindow: ComputahWindowInfo
                    if let known = openedWindow {
                        finalWindow = known
                    } else {
                        finalWindow = (try? await client.listWindows())?.first { $0.windowID == window.windowID } ?? window
                    }
                    keyboardTarget = finalWindow
                    // Immediately point Terra's view at the display holding the opened app so it never wastes a separate `look` turn.
                    if let ownerDisplay = ComputahWindowSelector.ownerDisplayID(for: finalWindow, displays: cachedDisplays) {
                        shownDisplayID = ownerDisplay
                    }
                }
            }
            if !raised {
                keyboardTarget = nil
            }
            keysFollowFocus = keyboardTarget == nil
            focusBeforeChord = nil
            receipt = ComputahActionReceipt(ok: raised, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "open",
                                            elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                                            refusalCode: raised ? nil : "no_window",
                                            message: raised ? nil : "\(name) is running but I could not verify its window. Do not cycle Spaces, send shortcuts to another app, or switch to another browser. Report the issue if the requested window is still absent.")
        }
        Self.log(String(format: "open ok=%@ total=%.0fms", receipt.ok ? "true" : "false", LiveClock.elapsedMilliseconds(since: startNS)))
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: receipt.ok)
    }

    /// `look(display)`: switch which display Terra sees; later actions map through that display.
    private func executeLook(_ proposal: ValidatedActionProposal) async {
        let epoch = coordinator.stateEpoch
        await refreshDisplays()
        let ids = cachedDisplays.map(\.displayID)
        guard let wanted = proposal.payload.targetDisplayID, ids.contains(wanted) else {
            let asked = proposal.payload.targetDisplayID.map(String.init) ?? "?"
            return reply(proposal.toolCallID, Self.json(ok: false, error: "No display \(asked). Displays: \(ids.map(String.init).joined(separator: ", "))"))
        }
        shownDisplayID = wanted
        followWorkWindow = false
        let receipt = ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "look", elapsedMS: 0)
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch)
    }

    /// Replies to a tool call with a fresh screenshot of the shown display (live) or the practice frame.
    private func replyWithScreen(_ receipt: ComputahActionReceipt, callID: String, epoch: UInt64, followFocus: Bool = false,
                                 doneNS: UInt64 = LiveClock.monotonicNanoseconds(), minFrameNS: UInt64 = 0, kind: String? = nil) async {
        guard isCurrent(epoch) else { return }
        lastReceipt = receipt
        onActionReceipt?(receipt)
        let json = Self.json(ok: receipt.ok, error: receipt.ok ? nil : [receipt.refusalCode, receipt.message].compactMap { $0 }.joined(separator: ": "))
        if !receipt.ok {
            lastProblem = Self.plainProblem(receipt.refusalCode)
            if receipt.refusalCode == "permission_denied" { return pauseForPermission(.accessibilityOff) }
        }
        if callID == instantCallID {
            instantCallID = nil
            markFirstActionDone()
            finishTask()
            return
        }
        var step = StepTiming(kind: kind ?? receipt.method, actionMS: receipt.elapsedMS, doneNS: doneNS)
        step.actions = (pendingStep?.sentNS == nil ? pendingStep?.actions ?? 0 : 0) + 1
        // More actions follow in this reply: the screenshot waits for the last of them. A failure skips them.
        let later = (screenshotLastActionOnly || receipt.refusalCode == "interrupted") ? await (modelAdapter as? LiveModelLifecycle)?.laterActions(after: callID) ?? [] : []
        guard isCurrent(epoch) else { return }
        if !later.isEmpty {
            if receipt.ok {
                pendingStep = step
                reply(callID, json)
                return refreshUIState()
            }
            skippedCallIDs.formUnion(later)
        }
        if isLive {
            // Eyes follow focus when an action moved it; otherwise stay on the display Terra was working on.
            let screen = try? await observeScreen(displayID: followFocus ? displayHoldingFocus() : nil, minFrameNS: minFrameNS)
            guard isCurrent(epoch) else { return }
            step.capturedNS = LiveClock.monotonicNanoseconds()
            step.jpegBytes = screen?.frame.jpegData?.count
            pendingStep = step
            reply(callID, json, obs: screen?.observation, frame: screen?.frame)
        } else {
            reply(callID, json, frame: capturePipeline.mailbox.peekLatest())
        }
        refreshUIState()
    }

    /// The display containing the focused app's front window, when the system can tell.
    private func displayHoldingFocus() -> UInt32? {
        guard let pid = systemFocusedPID?(), pid != UInt32(ProcessInfo.processInfo.processIdentifier),
              let w = systemFrontWindow?(pid) else { return nil }
        let center = CGPoint(x: w.bounds.x + w.bounds.width / 2, y: w.bounds.y + w.bounds.height / 2)
        return cachedDisplays.first { $0.bounds.cgRect.contains(center) }?.displayID
    }

    static func json(ok: Bool, error: String? = nil) -> String {
        var obj: [String: Any] = ["ok": ok]
        if let error, !error.isEmpty { obj["error"] = error }
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":\(ok)}"
    }

    private func isCurrent(_ epoch: UInt64) -> Bool {
        !stoppedByUser && !Task.isCancelled && coordinator.stateEpoch == epoch
    }

    /// Sends a tool result to Terra unless Stop or a takeover happened since.
    private func reply(_ callID: String?, _ json: String, obs: Observation? = nil, frame: CapturedFrame? = nil) {
        guard !stoppedByUser, let callID, let obs = obs ?? coordinator.latestObservation else { return }
        markFirstActionDone()
        let adapter = modelAdapter
        let rev = coordinator.steeringRevision, dispGen = coordinator.displayGeneration, ns = coordinator.connectionNamespace
        let epoch = coordinator.stateEpoch
        trackTask { [weak self] in
            guard let self, self.isCurrent(epoch) else { return }
            await adapter.submitToolOutput(callID: callID, outputJSON: json, postActionFrame: frame, observation: obs,
                                           steeringRevision: rev, displayGeneration: dispGen, connectionNamespace: ns)
        }
    }

    // MARK: - Adapter & Transcriber Wiring

    private static func makeAdapter(_ config: ModelConfiguration, voiceMode: VoiceMode = .transcribe, allowHelpers: Bool = false, key: String?, budget: LiveBudget?, deltaIntervalMS: UInt64 = 24) -> LiveModelAdapter {
        guard config.provider != .offlineRehearsal else {
            return RehearsalScriptAdapter(configuration: config, deltaIntervalMS: deltaIntervalMS)
        }
        var config = config
        if config.provider == .openAIResponses {
            if voiceMode == .native {
                let network = config.allowNetworkTransmission
                config = .realtimeNative
                config.allowNetworkTransmission = network
            }
            log("model: \(config.modelID)")
            let adapter = OpenAIResponsesWebSocketAdapter(configuration: config, runtimeAPIKey: key, allowHelpers: allowHelpers)
            adapter.budget = budget
            return adapter
        }
        log("model: \(config.provider.rawValue)/\(config.modelID)")
        let adapter = HTTPStreamingModelAdapter(configuration: config, runtimeAPIKey: key, allowHelpers: allowHelpers)
        adapter.budget = budget
        return adapter
    }

    private static func makeTranscriber(for backend: TranscriptionBackendKind, locale: String, allowNetwork: Bool, key: String?) -> StreamingTranscriber {
        log("voice: \(backend.rawValue)")
        switch backend {
        case .appleOnDevice: return AppleOnDeviceTranscriber(localeIdentifier: locale)
        case .gptLiveTranscribe: return GPTLiveTranscribeClient(allowNetworkTransmission: allowNetwork, runtimeAPIKey: key)
        case .offlineStub: return OfflineStubTranscriber()
        }
    }

    public func setModelAdapter(_ adapter: LiveModelAdapter) {
        let previous = modelAdapter
        Task { await previous.disconnect() }
        resetRecovery()
        modelAdapter = adapter
        slowStreak = 0
        switch issue?.kind {
        case .offline, .reconnecting, .connectionFailed, .slowConnection:
            issue = isOnline ? nil : LiveIssue(.offline)
        default: break
        }
        wireModelAdapterCallbacks()
    }

    /// Replaces the API key in place for the current provider (or switches from offline rehearsal to OpenAI).
    public func setAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        var modelCfg = preferences.model
        if modelCfg.provider == .offlineRehearsal {
            modelCfg = .preferredTerraFast
        }
        setProviderConfiguration(modelCfg, apiKey: trimmed.isEmpty ? nil : trimmed)
    }

    /// Switches provider, model ID, endpoint URL, and key cleanly in place, keeping voice and visuals working.
    public func setProviderConfiguration(_ config: ModelConfiguration, apiKey: String?) {
        let switchingProvider = config.provider != preferences.model.provider
        if isSessionRunning || coordinator.pendingReview != nil || reconnectTask != nil || resumeTaskText != nil {
            halt(.stopped, reason: .stopButton)
        }
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        runtimeAPIKey = trimmed.isEmpty ? nil : trimmed
        if config.provider == .openAIResponses {
            openAIAPIKey = runtimeAPIKey
        }
        let hasValidTarget = config.provider == .offlineRehearsal
            ? false
            : (!config.requiresAPIKey || !trimmed.isEmpty) && !config.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var modelCfg = config
        modelCfg.allowNetworkTransmission = hasValidTarget

        if issue?.kind == .keyRejected || issue?.kind == .keyMissing || issue?.kind == .modelUnavailable {
            if config.requiresAPIKey && trimmed.isEmpty {
                issue = LiveIssue.keyMissing(for: config.provider)
            } else {
                issue = nil
            }
        } else if config.requiresAPIKey && trimmed.isEmpty && config.provider != .offlineRehearsal {
            issue = LiveIssue.keyMissing(for: config.provider)
        }

        var next = preferences
        next.model = modelCfg
        if !modelCfg.provider.supportsNativeAudio { next.voiceMode = .transcribe }
        next.useOfflinePractice = config.provider == .offlineRehearsal
        next.compatibleServerIsKeyless = config.provider == .customCompatible && trimmed.isEmpty
        if next.useOfflinePractice {
            next.transcriptionBackend = .offlineStub
        } else if modelCfg.provider == .openAIResponses {
            if !trimmed.isEmpty && (switchingProvider || next.transcriptionBackend == .offlineStub) { next.transcriptionBackend = .gptLiveTranscribe }
        } else if switchingProvider || modelCfg.isLocalEndpoint || (openAIAPIKey ?? "").isEmpty {
            next.transcriptionBackend = .appleOnDevice
        }
        applyPreferences(next, credentialsChanged: true)

        if hasValidTarget {
            if autoRecover && usesInternet { startNetworkWatch() }
            Task { @MainActor [weak self] in
                guard let self, self.preferences.model == modelCfg else { return }
                if !self.isLiveCapture { await self.startLiveSession() }
                guard self.preferences.model == modelCfg else { return }
                self.warmUpModelConnection()
            }
        } else if config.provider == .offlineRehearsal {
            halt(.stopped, reason: .stopButton)
            activeDriver = fixtureDriver
            Task { @MainActor [weak self] in
                guard let self, self.preferences.useOfflinePractice else { return }
                await self.stopLiveSession()
            }
        }
        refreshUIState()
    }

    public func setTranscriber(_ newTranscriber: StreamingTranscriber) {
        let previous = transcriber
        transcriber = newTranscriber
        wireTranscriberCallbacks()
        Task { [weak self] in
            await previous.stop()
            guard let self, self.transcriber === newTranscriber, self.nativeAdapter == nil,
                  self.voiceState == .listening || self.voiceState == .muted else { return }
            await self.startTranscriber(newTranscriber)
        }
    }

    private func startTranscriber(_ source: StreamingTranscriber) async {
        guard transcriber === source, voiceState == .listening || voiceState == .muted else { return }
        do {
            try await source.start()
        } catch {
            guard transcriber === source, voiceState == .listening || voiceState == .muted else { return }
            audioPipeline.stopMicrophone(playCue: false)
            voiceState = .unavailable
            isCompactVoiceMode = false
            switch error {
            case AppleOnDeviceTranscriber.StartError.permission:
                issue = LiveIssue(kind: .speechUnavailable, title: "Speech Recognition is off",
                                  detail: "Allow speech recognition to dictate on this Mac.",
                                  actions: [.openSpeechSettings], dismissible: true)
            case AppleOnDeviceTranscriber.StartError.language:
                issue = LiveIssue(kind: .speechUnavailable, title: "Language unavailable on this Mac",
                                  detail: "Choose another voice language or download it in Dictation settings.", dismissible: true)
            default:
                issue = LiveIssue(.speechUnavailable)
            }
            refreshUIState()
            await source.stop()
        }
    }

    private func wireCallbacks() {
        wireModelAdapterCallbacks()
        wireTranscriberCallbacks()

        capturePipeline.setCallbacks(
            onFrame: { _ in },
            onStateChange: { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.captureState = newState
                    // Locking halts everything; unlocking lets the next commands through again.
                    let locked = newState == .pausedScreenLocked || newState == .pausedSecureInput
                    self.coordinator.setScreenLockOrSecureInput(locked, reason: .screenLocked)
                    if locked { self.overlayEngine.cancelActiveInProgress(immediateRemove: false) }
                    self.refreshUIState()
                }
            }
        )

        audioPipeline.onMeterUpdate = { [weak self] level, bands, speaking in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasSpeaking = self.isUserSpeaking
                self.voiceLevel = level
                self.voiceBands = bands
                self.isUserSpeaking = speaking
                if wasSpeaking && !speaking {
                    self.flushHelperReportsIfIdle()
                }
            }
        }
        // The mic is input only: audio goes to the transcriber, never to Terra.
        audioPipeline.onAudioChunk = { [weak self] chunk, speechOnset in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if speechOnset {
                    self.handleSpeechOnset(atMonotonicNS: chunk.captureMonotonicNS)
                    self.beginTurn(mode: self.nativeAdapter == nil ? "transcribe" : "native")
                }
                // Native: the realtime model hears the mic. Otherwise audio goes only to the transcriber.
                if let native = self.nativeAdapter {
                    native.streamAudio(chunk, speechOnset: speechOnset)
                } else {
                    await self.transcriber.appendAudioChunk(chunk, speechOnset: speechOnset)
                }
            }
        }
        audioPipeline.onSpeechEnd = { [weak self] endNS in
            Task { @MainActor [weak self] in self?.handleSpeechEnd(endNS) }
        }
        fixtureDriver.onDocumentChanged = { [weak self] text in
            Task { @MainActor [weak self] in self?.practiceDocumentText = text }
        }
        fixtureDriver.onButtonClicked = { [weak self] label in
            Task { @MainActor [weak self] in self?.practiceLastButtonClicked = label }
        }
    }

    /// The task is done: the pill and agent cursor settle once queued drawing and actions finish.
    private func finishTask() {
        logStep(nextNS: LiveClock.monotonicNanoseconds(), next: "done")
        pillSummaryTask?.cancel()
        pillSummaryTask = nil
        guard isSessionRunning else {
            flushHelperReportsIfIdle()
            return
        }
        isSessionRunning = false
        taskLabel = "Done"
        if !isUserSpeaking {
            liveTranscript = ""
            liveSpeechDisplay = ""
        }
        refreshUIState()
        flushHelperReportsIfIdle()
    }

    var replySpeech: ReplySpeech?
    private var replyID: UUID?

    func stopReply() {
        guard replyID != nil else { return }
        replyID = nil
        replySpeech?.stop()
        audioPipeline.setPlayingReply(false)
        voiceSessionChanged()
    }

    func speakReply(_ text: String) {
        guard preferences.speakReplies, !isUserSpeaking, !stoppedByUser, !text.isEmpty else { return }
        stopReply()
        let id = UUID()
        replyID = id
        voiceSessionChanged()
        audioPipeline.setPlayingReply(true)
        if replySpeech == nil { replySpeech = MacReplySpeech() }
        replySpeech?.speak(String(text.prefix(1500)), language: preferences.speechLocaleIdentifier) { [weak self] in
            guard let self, self.replyID == id else { return }
            self.replyID = nil
            self.audioPipeline.setPlayingReply(false)
            self.voiceSessionChanged()
        }
    }

    private func showTextReply(_ text: String, context: TurnContext) {
        guard !stoppedByUser, isSessionRunning, context.rev == coordinator.steeringRevision,
              context.ns == coordinator.connectionNamespace, context.dispGen == coordinator.displayGeneration,
              let transform = context.obs?.transform else { return }
        let anchor = transform.normalizedToCGDesktop(CGPoint(x: 0.5, y: 0.28))
        overlayEngine.upsertLabel(id: "assistant-reply", anchorCG: anchor, text: text, reduceMotion: effectiveReduceMotion)
        speakReply(text)
        refreshUIState()
    }

    private func wireModelAdapterCallbacks() {
        // A provider can change between the network callback and its turn on the main actor.
        let deliver: @Sendable (@escaping @MainActor @Sendable (LiveCompanionController) -> Void) -> Void = {
            [weak self, weak source = modelAdapter] body in
            Task { @MainActor [weak self, weak source] in
                guard let self, let source, self.modelAdapter === source else { return }
                body(self)
            }
        }
        modelAdapter.setUpdateHandler { update in deliver { $0.handleIncomingUpdate(update) } }
        guard let live = modelAdapter as? LiveModelLifecycle else { return }
        live.onConnectionReset = { _ in
            deliver { controller in
                controller.coordinator.beginNewConnectionNamespace()
                controller.pendingReview = nil
                controller.cancelConfirm()
                controller.handleSocketDropped(immediate: true)
            }
        }
        (live as? HTTPStreamingModelAdapter)?.onTextReply = { text, context in
            deliver { $0.showTextReply(text, context: context) }
        }
        live.onTaskFinished = { deliver { $0.finishTask() } }
        live.onAuthRejected = { deliver { $0.handleKeyRejected() } }
        live.onDisconnected = { deliver { $0.handleSocketDropped() } }
        live.onServerError = { code, message in deliver { $0.handleServerError(code: code, message: message) } }
        live.onReplyLatency = { ms in deliver { $0.noteReplyLatency(ms) } }
        live.onOutputsSent = {
            let now = LiveClock.monotonicNanoseconds()
            deliver { controller in
                if controller.pendingStep?.sentNS == nil { controller.pendingStep?.sentNS = now }
            }
        }
        live.onToolCallReady = { tool in
            let now = LiveClock.monotonicNanoseconds()
            deliver { $0.logStep(nextNS: now, next: tool) }
        }
        live.onToolCallStarted = {
            let now = LiveClock.monotonicNanoseconds()
            deliver { controller in
                guard controller.timeline.submitNS != nil, controller.timeline.firstToolCallNS == nil else { return }
                controller.timeline.firstToolCallNS = now
            }
        }
    }

    private func wireTranscriberCallbacks() {
        transcriber.setHandlers(
            onDelta: { [weak self, weak source = transcriber] partial in
                Task { @MainActor [weak self, weak source] in
                    guard let self, let source, self.transcriber === source else { return }
                    self.audioPipeline.meter.transcriptLooksUnfinished = SpeechEndpointer.looksUnfinished(partial.text)
                    self.updateLiveSpeechVisual(partial.text)
                }
            },
            onFinal: { [weak self, weak source = transcriber] utterance in
                Task { @MainActor [weak self, weak source] in
                    guard let self, let source, self.transcriber === source else { return }
                    self.handleFinalTranscript(utterance)
                }
            }
        )
    }

    /// Updates live speech shown in the pill immediately and schedules a non-blocking Luna visual polish
    /// (without ever modifying the real transcript sent to Terra).
    private func updateLiveSpeechVisual(_ text: String) {
        liveTranscript = text
        liveSpeechDisplay = text
        speechCleanTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferences.model.provider == .openAIResponses, preferences.model.allowNetworkTransmission,
              let key = effectiveOpenAIAPIKey, !key.isEmpty,
              trimmed.split(whereSeparator: \.isWhitespace).count >= 3 else { return }
        let summarizer = pillSummarizer
        speechCleanTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard let self, !Task.isCancelled, self.liveTranscript == text else { return }
            if let polished = await summarizer.cleanSpeech(trimmed, apiKey: key),
               !Task.isCancelled, self.liveTranscript == text {
                self.liveSpeechDisplay = polished
            }
        }
    }

    /// Sets an immediate crisp 1–3 word pill label and refines it asynchronously via `gpt-6-luna` in live mode.
    private func summarizeTaskForPill(_ raw: String, fallback: String? = nil) {
        pillSummaryTask?.cancel()
        let immediate = fallback ?? PillSummarizer.localTaskLabel(for: raw)
        taskLabel = immediate
        guard preferences.model.provider == .openAIResponses, preferences.model.allowNetworkTransmission,
              let key = effectiveOpenAIAPIKey, !key.isEmpty else { return }
        let expectedRev = coordinator.steeringRevision
        let summarizer = pillSummarizer
        pillSummaryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let label = await summarizer.summarizeTask(raw, apiKey: key),
                  !Task.isCancelled,
                  self.isSessionRunning,
                  !self.stoppedByUser,
                  self.coordinator.steeringRevision == expectedRev,
                  self.taskLabel == immediate else { return }
            self.taskLabel = label
        }
    }

    public func refreshPermissions() {
        permissions = PermissionSnapshot.currentReadOnly()
        wakeWordEngine.refresh()
    }

    public func checkComputahHealth(repoRoot: URL? = nil) async {
        if let client = computahClient {
            driverHealth = await client.health()
            return
        }
        if let bin = ComputahProcessClient.locateBinary(repoRoot: repoRoot) {
            let client = ComputahProcessClient(binaryURL: bin)
            let health = await client.health()
            client.terminate()
            if health.ok {
                driverHealth = health
                return
            }
        }
        driverHealth = await activeDriver.health()
    }

    // MARK: - Voice & "This One"

    public func recordUserCursor(
        cgPoint: CGPoint,
        displayID: UInt32 = CGMainDisplayID(),
        atMonotonicNS timestampNS: UInt64 = LiveClock.monotonicNanoseconds()
    ) {
        cursorLog.record(pointCG: cgPoint, displayID: displayID, atMonotonicNS: timestampNS)
        updatePointerDisplay(cgPoint: cgPoint, atMonotonicNS: timestampNS)
    }

    /// When the pointer slides onto another monitor and settles there for 0.5 s, smoothly fade out
    /// finished marks and unpinned widgets left behind on the old display (keeping active work intact).
    private func updatePointerDisplay(cgPoint: CGPoint, atMonotonicNS nowNS: UInt64) {
        let displays = overlayEngine.displayBoundsCG
        guard displays.count > 1,
              let currentRect = displays.first(where: { $0.contains(cgPoint) }) else { return }
        guard let previousRect = activePointerDisplayRect else {
            activePointerDisplayRect = currentRect
            return
        }
        if previousRect == currentRect {
            pendingDisplaySwitch = nil
            return
        }
        if let pending = pendingDisplaySwitch, pending.rect == currentRect {
            guard nowNS >= pending.enteredAtNS, nowNS - pending.enteredAtNS >= Self.displaySwitchDwellNS else { return }
            activePointerDisplayRect = currentRect
            pendingDisplaySwitch = nil
            // Keep marks intact while a task, helper, or confirmation is actively running.
            guard !isSessionRunning, activeHelpers.isEmpty, !hasWaitingConfirm else { return }
            let faded = overlayEngine.fadeAnnotations(in: previousRect, keepingInFlight: true)
            let beforeWidgets = activeWidgets.count
            activeWidgets.removeAll { !$0.pinned && $0.phase == .ready && $0.ownerID == nil && previousRect.contains($0.anchorCG) }
            if faded > 0 || activeWidgets.count != beforeWidgets {
                renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
            }
        } else {
            pendingDisplaySwitch = (rect: currentRect, enteredAtNS: nowNS)
        }
    }

    /// If the user resumes speaking within 1.5 s of an early voice submission before any visible
    /// action has occurred, cancel the early turn and hold its words to merge into the continuation.
    internal func handleSpeechOnset(atMonotonicNS nowNS: UInt64 = LiveClock.monotonicNanoseconds()) {
        continuationFlushTask?.cancel()
        continuationFlushTask = nil
        guard let recent = lastVoiceSubmit,
              !recent.hasVisibleAction,
              nowNS >= recent.submittedAtNS,
              nowNS - recent.submittedAtNS <= Self.voiceContinuationWindowNS else { return }
        lastVoiceSubmit = nil
        let merged = pendingVoiceContinuation.map { "\($0.text) \(recent.text)" } ?? recent.text
        pendingVoiceContinuation = (text: merged, crop: recent.crop ?? pendingVoiceContinuation?.crop)
        cancelAllInFlightTasks()
        let adapter = modelAdapter
        let rev = coordinator.steeringRevision
        Task { await adapter.cancelInFlight(steeringRevision: rev) }
        isSessionRunning = false
        liveTranscript = merged
        refreshUIState()
    }

    public func handleFinalTranscript(_ utterance: TranscriptUtterance) {
        let trimmed = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        continuationFlushTask?.cancel()
        continuationFlushTask = nil
        if timeline.speechEndNS != nil, timeline.finalTranscriptNS == nil { timeline.finalTranscriptNS = LiveClock.monotonicNanoseconds() }
        // A spoken yes or no answers a waiting confirmation without steering the task.
        if pendingVoiceContinuation == nil, handleConfirmVoiceTranscript(trimmed) {
            liveTranscript = ""
            liveSpeechDisplay = ""
            speechCleanTask?.cancel()
            return
        }
        let obs = coordinator.latestObservation ?? publishFreshFixtureObservation(signature: "voice-turn")
        let crop = deicticResolver.resolve(utterance: utterance, cursorLog: cursorLog, observation: obs, frameImage: latestFrameCGImage)
        let combined: String
        let effectiveCrop: DeicticCropAttachment?
        if let pending = pendingVoiceContinuation {
            combined = "\(pending.text) \(trimmed)"
            effectiveCrop = crop ?? pending.crop
        } else {
            combined = trimmed
            effectiveCrop = crop
        }
        liveTranscript = combined
        // Never start labeling or typing while the mic is still hearing speech: hold and merge instead.
        if audioPipeline.meter.isSpeaking || isUserSpeaking {
            pendingVoiceContinuation = (text: combined, crop: effectiveCrop)
            return
        }
        pendingVoiceContinuation = nil
        lastDeicticCrop = effectiveCrop
        lastVoiceSubmit = (text: combined, submittedAtNS: LiveClock.monotonicNanoseconds(), crop: effectiveCrop, hasVisibleAction: false)
        submitOrSteerPrompt(combined, deicticCrop: effectiveCrop, preserveVoiceContinuationState: true)
    }

    // MARK: - Confirmation

    private func resolveActiveConfirm(approved: Bool) {
        guard let active = activeConfirm else { return }
        _ = overlayEngine.resolveConfirm(id: active.id, approved: approved)
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
    }

    /// Clicks that land on our own composer or floating widget panels must never be intercepted
    /// as an accidental confirmation approval (e.g., clicking Stop or a widget button near the well).
    public nonisolated static func shouldInterceptConfirmClick(
        windowNumber: Int?,
        excludedControlWindowNumbers: Set<CGWindowID>
    ) -> Bool {
        guard let num = windowNumber, num > 0 else { return true }
        return !excludedControlWindowNumbers.contains(CGWindowID(num))
    }

    /// Approves a waiting confirmation if `pointCG` is near its target.
    @discardableResult
    public func handleConfirmClick(atCGPoint pointCG: CGPoint) -> Bool {
        guard let active = activeConfirm,
              hypot(pointCG.x - active.anchorCG.x, pointCG.y - active.anchorCG.y) <= confirmClickApproveRadiusPts
        else { return false }
        resolveActiveConfirm(approved: true)
        return true
    }

    /// Approves the waiting confirmation (Tab).
    @discardableResult
    public func handleConfirmTabKey() -> Bool {
        guard activeConfirm != nil else { return false }
        resolveActiveConfirm(approved: true)
        return true
    }

    /// Cancels a waiting confirmation (Stop, Esc, or `cancel_confirm`).
    @discardableResult
    public func cancelConfirm(id: String? = nil) -> Bool {
        let resolved = overlayEngine.resolveConfirm(id: id ?? activeConfirm?.id, approved: false)
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        return resolved != nil
    }

    /// A spoken approval ("yes", "go ahead") or refusal ("no", "cancel") while a confirmation waits.
    @discardableResult
    public func handleConfirmVoiceTranscript(_ text: String) -> Bool {
        guard activeConfirm != nil || pendingReview != nil else { return false }
        let normalized = text.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        let approve: Set<String> = ["yes", "yeah", "yep", "yup", "confirm", "confirmed", "approve", "approved", "do it", "go ahead",
                                    "proceed", "ok", "okay", "sure", "send it", "post it", "delete it"]
        let deny: Set<String> = ["no", "nope", "cancel", "stop", "abort", "dont", "don't", "never mind", "nevermind", "deny"]
        guard approve.contains(normalized) || deny.contains(normalized) else { return false }
        let approved = approve.contains(normalized)
        if activeConfirm != nil {
            resolveActiveConfirm(approved: approved)
        } else if approved {
            approvePendingReview(viaVoice: true)
        } else {
            denyPendingReview()
        }
        return true
    }

    /// Shows a confirmation well/pill and waits for it. Only `.approved` lets the action proceed; timeout cancels.
    internal func awaitOverlayConfirm(
        id: String,
        anchorCG: CGPoint,
        label: String,
        durationMS: Int,
        startEpoch: UInt64,
        targetRectCG: CGRect? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) async -> ConfirmToolOutcome {
        let slotOwner = ownerID ?? "main"
        let connection = coordinator.connectionNamespace
        guard await arbitrator.acquireConfirm(ownerID: slotOwner, isMain: ownerID == nil) else { return .cancelled }
        defer { Task { await self.arbitrator.releaseConfirm(ownerID: slotOwner) } }
        guard !Task.isCancelled, !stoppedByUser, coordinator.stateEpoch == startEpoch,
              coordinator.connectionNamespace == connection else { return .cancelled }

        activeConfirm = (id: id, anchorCG: anchorCG, label: label)
        overlayEngine.presentConfirm(
            id: id,
            anchorCG: anchorCG,
            text: label,
            durationMS: max(200, min(30_000, durationMS)),
            targetRectCG: targetRectCG,
            ownerID: ownerID,
            accentColor: accentColor
        )
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        taskLabel = "Confirm: \(label)"
        refreshUIState()
        defer { if activeConfirm?.id == id { activeConfirm = nil } }

        var outcome = ConfirmToolOutcome.cancelled
        waiting: while !Task.isCancelled && !stoppedByUser && coordinator.stateEpoch == startEpoch && coordinator.connectionNamespace == connection {
            renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
            switch overlayEngine.confirmState(id: id)?.outcome {
            case .waiting?:
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue waiting
            case .approved?: outcome = .approved
            case .cancelled?: outcome = .cancelled
            case .elapsed?, nil: outcome = .timeout
            }
            lastConfirmOutcome = outcome
            return outcome
        }
        _ = overlayEngine.resolveConfirm(id: id, approved: false)
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        lastConfirmOutcome = .cancelled
        return .cancelled
    }

    // MARK: - Practice Observations

    @discardableResult
    public func publishFreshFixtureObservation(signature: String? = nil, jpegData: Data? = nil) -> Observation {
        let sig = signature ?? "practice-\(practiceDocumentText.hashValue)-\(practiceMutationRevision)"
        let frame = capturePipeline.publishFixtureFrame(
            windowID: targetWindowID,
            windowBoundsCG: targetWindowBoundsCG,
            contentSignature: sig,
            regionRevision: practiceMutationRevision,
            jpegData: jpegData
        )
        let obs = Observation(
            frameID: frame.frameID,
            epoch: coordinator.stateEpoch,
            displayGeneration: coordinator.displayGeneration,
            captureMonotonicNS: frame.captureMonotonicNS,
            captureNTPMS: frame.captureNTPMS,
            windowID: frame.windowID,
            windowTitle: targetWindowTitle,
            windowBoundsCG: frame.windowBoundsCG,
            transform: CoordinateTransform(
                displayGeneration: coordinator.displayGeneration, displayID: frame.displayID,
                primaryDisplayHeight: primaryDisplayHeight, targetBoundsCG: frame.windowBoundsCG,
                imagePixelSize: CGSize(width: frame.width, height: frame.height), backingScaleFactor: frame.displayScale
            ),
            leaseID: leaseID,
            leaseGeneration: 1,
            snapshotID: "snap-\(frame.frameID)",
            regionRevision: practiceMutationRevision,
            targetRegionHash: frame.targetCropHash
        )
        coordinator.registerObservation(obs)
        let stats = capturePipeline.mailbox.stats()
        coordinator.recordCaptureStats(captured: stats.captured, dropped: stats.dropped, dispatched: stats.consumed)
        return obs
    }

    public func mutatePracticeContentInPlace(note: String? = nil) {
        practiceMutationRevision += 1
        if let note { practiceDocumentText = note }
        _ = publishFreshFixtureObservation(signature: "mutated-in-place-\(practiceMutationRevision)")
        taskLabel = "Content changed"
        refreshUIState()
    }

    // MARK: - Prompt, Steer, Stop, Voice, Review

    public func warmUpModelConnection() {
        let adapter = modelAdapter
        Task { await adapter.warmUp() }
    }

    private var requestedDelay: Task<Void, Never>?
    var frontAppPID: () -> UInt32? = { NSWorkspace.shared.frontmostApplication.map { UInt32($0.processIdentifier) } }

    /// Match only a complete command. Mixed requests still need the model to interpret the rest.
    private func stopCurrentTaskIfRequested(_ raw: String) -> Bool {
        guard isSessionRunning || penIsBusy || !drawQueue.isEmpty else { return false }
        let words = raw.lowercased().split { !$0.isLetter }.joined(separator: " ")
        switch words {
        case "stop", "please stop", "stop please", "stop now", "stop drawing",
             "please stop drawing", "stop drawing please", "stop drawing now", "cancel drawing":
            break
        default:
            return false
        }
        // Use the same local interruption barrier as Escape without stopping the mic.
        pauseForPhysicalTakeover(reason: .escapeKey)
        activeWidgets.removeAll { $0.phase == .building }
        pillSummaryTask?.cancel()
        lastVoiceSubmit = nil
        pendingVoiceContinuation = nil
        promptText = ""
        liveTranscript = ""
        liveSpeechDisplay = ""
        taskLabel = voiceState == .listening ? "Listening" : "Ready"
        refreshUIState()
        return true
    }

    /// A new task or an additive steer, unless the user explicitly stops work.
    public func submitOrSteerPrompt(
        _ text: String? = nil,
        deicticCrop: DeicticCropAttachment? = nil,
        preserveVoiceContinuationState: Bool = false
    ) {
        let raw = (text ?? promptText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        stopReply()
        if stopCurrentTaskIfRequested(raw) { return }
        if !preserveVoiceContinuationState {
            lastVoiceSubmit = nil
            pendingVoiceContinuation = nil
            continuationFlushTask?.cancel()
            continuationFlushTask = nil
        }
        // Over the spend limit nothing is sent; the text stays for when the limit is raised.
        if budget?.allowsMore == false {
            unsentText = raw
            promptText = ""
            issue = LiveIssue(.limitReached)
            taskLabel = "Spending limit reached"
            return refreshUIState()
        }
        promptText = ""
        speechCleanTask?.cancel()
        speechCleanTask = nil
        // Clear committed speech right away so the pill never reverts to a previous turn's transcription.
        if !isUserSpeaking {
            liveTranscript = ""
            liveSpeechDisplay = ""
        }
        let busy = (modelAdapter as? LiveModelLifecycle)?.isBusy == true
        let canNavigate = isLive && !busy && !isSessionRunning && pendingReview == nil && deicticCrop == nil
            && nativeAdapter == nil && modelAdapter.configuration.provider != .offlineRehearsal
        let instant = canNavigate ? InstantCommand(raw) : nil
        isSessionRunning = true
        if instant == nil { summarizeTaskForPill(raw) }
        else { taskLabel = PillSummarizer.localTaskLabel(for: raw) }

        if busy, let obs = coordinator.latestObservation {
            let adapter = modelAdapter
            let rev = coordinator.steeringRevision, dispGen = coordinator.displayGeneration, ns = coordinator.connectionNamespace
            // Register the correction before releasing the wait's output. Never wake a later delay.
            let delay = Self.replacesPendingAction(raw) ? requestedDelay : nil
            Task {
                await adapter.submitInstruction(raw, observation: obs, frame: nil, deicticCrop: deicticCrop,
                                                steeringRevision: rev, displayGeneration: dispGen, connectionNamespace: ns)
                delay?.cancel()
            }
            return refreshUIState()
        }

        cancelAllInFlightTasks()
        activeWidgets.removeAll { $0.phase == .building && $0.ownerID == nil }
        stoppedByUser = false
        haltState = .active
        shownDisplayID = nil
        lastProblem = nil
        takeoverResumeTask?.cancel()
        taskText = raw
        unsentText = nil
        if timeline.finalTranscriptNS == nil { timeline = TurnTimeline(); timeline.mode = "typed" }
        timeline.submitNS = LiveClock.monotonicNanoseconds()
        let steerRev = coordinator.steer(instruction: raw).steeringRevision
        if !(modelAdapter is LiveModelLifecycle) {
            // The offline rehearsal replays a scripted answer, so a new prompt replaces the old drawing.
            overlayEngine.cancelActiveInProgress(immediateRemove: false)
            drawQueue.removeAll()
        } else {
            // Starting a fresh turn while idle fades out transient past-turn answer labels and frosts
            // (explicitly named `named-…` drawings/panels stay until cleared).
            _ = overlayEngine.fadeTransientPastTurnMarks()
        }
        refreshUIState()

        let live = isLive
        let epoch = coordinator.stateEpoch
        trackTask { [weak self] in
            guard let self else { return }
            let obs: Observation
            let frame: CapturedFrame?
            if live {
                do {
                    if let pre = await self.takePreloadedScreen() {
                        (obs, frame) = pre
                    } else {
                        (obs, frame) = try await self.observeScreen()
                    }
                } catch {
                    guard !self.stoppedByUser else { return }
                    self.handleCaptureFailure()
                    return self.refreshUIState()
                }
            } else {
                obs = self.publishFreshFixtureObservation()
                frame = self.capturePipeline.mailbox.peekLatest()
            }
            guard self.isCurrent(epoch), self.coordinator.steeringRevision == steerRev else { return }
            self.refreshUIState()
            if let instant {
                let update = instant.update(for: obs, revision: steerRev, namespace: self.coordinator.connectionNamespace,
                                            generation: self.coordinator.displayGeneration)
                self.timeline.firstToolCallNS = LiveClock.monotonicNanoseconds()
                self.instantCallID = update.commandID
                self.handleIncomingUpdate(update, origin: .instant)
                return
            }
            await self.modelAdapter.submitInstruction(
                raw, observation: obs, frame: frame, deicticCrop: deicticCrop,
                steeringRevision: steerRev, displayGeneration: self.coordinator.displayGeneration,
                connectionNamespace: self.coordinator.connectionNamespace
            )
        }
    }

    /// Stop button or shortcut: ends the task, stops listening, clears overlays and releases the driver.
    public func stopSession(reason: InterruptionReason = .stopButton) {
        activeWidgets.removeAll { $0.phase == .building }
        halt(.stopped, reason: reason)
        Task { await self.capturePipeline.stopWarmStream() }
        audioPipeline.stopMicrophone(playCue: false)
        let activeTranscriber = transcriber
        Task { await activeTranscriber.stop() }
        voiceState = .off
        voiceLevel = 0
        voiceBands = Array(repeating: 0, count: 8)
        isUserSpeaking = false
        liveTranscript = ""
        liveSpeechDisplay = ""
        speechCleanTask?.cancel()
        speechCleanTask = nil
        pillSummaryTask?.cancel()
        pillSummaryTask = nil
        pendingHelperReports.removeAll()
        lastVoiceSubmit = nil
        pendingVoiceContinuation = nil
        continuationFlushTask?.cancel()
        continuationFlushTask = nil
        isCompactVoiceMode = false
        promptText = ""
        taskLabel = "Ready"
        refreshUIState()
    }

    /// Physical takeover (pointer, click, key, Esc): pauses everything until the next prompt; the mic stays as it was.
    public func pauseForPhysicalTakeover(reason: InterruptionReason) {
        // While a confirmation waits, moving toward it, clicking it, or pressing Tab answers it instead.
        if let active = activeConfirm {
            switch reason {
            case .physicalPointerMoved:
                return
            case .physicalClick:
                let loc = NSEvent.mouseLocation
                let primaryH = NSScreen.screens.first?.frame.height ?? primaryDisplayHeight
                if handleConfirmClick(atCGPoint: CGPoint(x: loc.x, y: primaryH - loc.y)) { return }
                if let recent = cursorLog.latestPointCG(), handleConfirmClick(atCGPoint: recent) { return }
            case .physicalKeystroke:
                if overlayEngine.confirmState(id: active.id)?.outcome == .approved { return }
            case .escapeKey, .stopButton, .stopShortcut:
                _ = overlayEngine.resolveConfirm(id: active.id, approved: false)
            default:
                break
            }
        }
        let wasRunning = isSessionRunning
        halt(.pausedByTakeover, reason: reason)
        overlayEngine.cancelActiveInProgress(immediateRemove: false)
        taskLabel = "Paused · You have control"
        if autoRecover, wasRunning, [.physicalPointerMoved, .physicalClick, .physicalKeystroke].contains(reason) {
            resumeAfterQuiet()
        }
        refreshUIState()
    }

    public func triggerPhysicalTakeover(reason: InterruptionReason = .stopButton) {
        if reason == .stopButton || reason == .stopShortcut {
            stopSession(reason: reason)
        } else {
            pauseForPhysicalTakeover(reason: reason)
        }
    }

    private func halt(_ state: ControllerHaltState, reason: InterruptionReason) {
        stopReply()
        takeoverResumeTask?.cancel()
        takeoverResumeTask = nil
        if [.stopButton, .stopShortcut, .escapeKey].contains(reason) {
            resetRecovery()
            if case .reconnecting? = issue?.kind { issue = nil }
        }
        stoppedByUser = true
        haltState = state
        activeConfirm = nil
        cancelAllInFlightTasks()
        stopAllHelpers(reason: reason.rawValue)
        modelAdapter.silenceImmediately()
        _ = coordinator.physicalTakeover(reason: reason)
        isSessionRunning = false
        pendingReview = nil
        drawQueue.removeAll()
        actionTail = nil

        let adapter = modelAdapter
        let driver = activeDriver
        let rev = coordinator.steeringRevision
        let leaseIDs = isLive ? leases.values.map(\.leaseID) : [leaseID]
        leases.removeAll()
        Task {
            await adapter.cancelInFlight(steeringRevision: rev)
            for id in leaseIDs { await driver.emergencyStop(leaseID: id, reason: reason.rawValue) }
        }
    }

    public func clearOverlay() {
        drawQueue.removeAll()
        overlayEngine.clearAllAnnotations()
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
    }

    public func toggleVoice() {
        stopReply()
        if voiceState == .listening || voiceState == .muted {
            audioPipeline.stopMicrophone(playCue: preferences.voiceCuesEnabled)
            let activeTranscriber = transcriber
            Task { await activeTranscriber.stop() }
            voiceState = .off
            isCompactVoiceMode = false
            return
        }
        refreshPermissions()
        guard permissions.microphoneGranted, (try? audioPipeline.startMicrophone(playCue: preferences.voiceCuesEnabled)) != nil,
              audioPipeline.voiceState == .listening else {
            voiceState = .unavailable
            issue = LiveIssue(permissions.microphoneGranted ? .speechUnavailable : .microphoneOff)
            return
        }
        if issue?.kind == .speechUnavailable || issue?.kind == .microphoneOff { issue = nil }
        voiceState = audioPipeline.voiceState
        isCompactVoiceMode = true
        let activeTranscriber = transcriber
        if nativeAdapter == nil {
            Task { await self.startTranscriber(activeTranscriber) }
        } else {
            warmUpModelConnection()
        }
    }

    public func approvePendingReview(viaVoice: Bool = false) {
        if let id = coordinator.pendingReview?.commandID {
            _ = overlayEngine.resolveConfirm(id: id, approved: true)
            if activeConfirm?.id == id { activeConfirm = nil }
        }
        let result = coordinator.resolvePendingReview(
            decision: viaVoice ? .approvedWithVoice : .approved,
            liveObservation: coordinator.latestObservation ?? publishFreshFixtureObservation()
        )
        pendingReview = nil
        switch result {
        case .success(let proposal):
            taskLabel = "Running approved action"
            execute(proposal)
        case .failure:
            taskLabel = "Cancelled"
        }
        refreshUIState()
    }

    public func denyPendingReview(outcome: ConfirmToolOutcome = .cancelled) {
        let deniedID = coordinator.pendingReview?.commandID
        if let deniedID {
            _ = overlayEngine.resolveConfirm(id: deniedID, approved: false)
            if activeConfirm?.id == deniedID { activeConfirm = nil }
        }
        _ = coordinator.resolvePendingReview(decision: .denied)
        pendingReview = nil
        taskLabel = outcome == .timeout ? "Timed out" : "Review cancelled"
        reply(deniedID, "{\"approved\":false,\"ok\":false,\"outcome\":\"\(outcome.rawValue)\"}")
        refreshUIState()
    }

    // MARK: - Streamed Commands

    public func handleIncomingUpdate(_ update: CommandUpdate) {
        handleIncomingUpdate(update, origin: .provider)
    }

    private func handleIncomingUpdate(_ update: CommandUpdate, origin: LiveSessionCoordinator.Origin) {
        // After Stop or takeover nothing draws, moves, acts, or goes back to Terra.
        if stoppedByUser { return }
        let outcome = coordinator.ingest(update, liveObservation: coordinator.latestObservation, origin: origin)
        let reduceMotion = effectiveReduceMotion
        let callID = update.payload.toolCallID

        switch outcome {
        case .previewUpdated(let preview):
            previewedCommandIDs.insert(preview.commandID)
            renderPreviewOnOverlay(preview, isFinalized: false, reduceMotion: reduceMotion)

        case .annotationCommitted(let cmd):
            switch cmd.kind {
            case .wait:
                inOrder(cmd.commandID) { [weak self] in await self?.waitThenReply(cmd) }
            case .showWidget:
                let widgetID = commitWidget(from: cmd)
                let result = ["ok": true, "id": widgetID, "displayed": true] as [String: Any]
                let data = try? JSONSerialization.data(withJSONObject: result)
                reply(callID, data.map { String(decoding: $0, as: UTF8.self) } ?? Self.json(ok: true))
            case .dismissWidget:
                let wid = cmd.payload.drawingID ?? ""
                let existed = activeWidgets.contains { $0.id == wid }
                dismissWidget(id: wid)
                reply(callID, "{\"ok\":true,\"dismissed\":\(existed)}")
            case .spawnHelper:
                let resultJSON = handleSpawnHelperCommand(cmd)
                reply(callID, resultJSON)
            case .stopHelper:
                let targetID = cmd.payload.helperID ?? ""
                let stopped = stopHelper(idOrName: targetID)
                reply(callID, "{\"ok\":true,\"stopped\":\(stopped)}")
            case .steerHelper:
                let target = cmd.payload.helperName ?? cmd.payload.helperID ?? ""
                let direction = cmd.payload.helperTask ?? cmd.payload.text ?? ""
                let steered = steerHelper(idOrName: target, instruction: direction)
                reply(callID, "{\"ok\":\(steered),\"steered\":\(steered)}")
            default:
                // Drawing is acknowledged as soon as its arguments are in, not when the pen finishes.
                draw(cmd)
                if cmd.kind == .label, let text = cmd.labelText { speakReply(text) }
                reply(callID, Self.json(ok: true))
            }

        case .annotationsCleared(let payload):
            let removed = clearDrawings(payload)
            reply(callID, Self.json(ok: removed >= 0, error: removed < 0 ? "Name ids from the Drawings list, a display, or all=true." : nil))

        case .taskStatusUpdated(let title):
            pillSummaryTask?.cancel()
            pillSummaryTask = nil
            taskLabel = Self.pillTitle(title)
            reply(callID, Self.json(ok: true))

        case .actionReady(let proposal):
            if let stepLabel = PillSummarizer.localStepLabel(kind: proposal.kind, payload: proposal.payload) {
                pillSummaryTask?.cancel()
                pillSummaryTask = nil
                taskLabel = stepLabel
            }
            if let pt = proposal.targetPointCG {
                cursorActionRevision &+= 1
                _ = overlayEngine.cursorEngine.moveTo(pt, preset: preferences.cursorSpeed,
                                                      explicitSpeedPtsPerSec: proposal.payload.explicitSpeedPtsPerSec, reduceMotion: reduceMotion)
                if [.click, .doubleClick, .rightClick].contains(proposal.kind) {
                    overlayEngine.cursorEngine.emitClickRipple(at: pt, isRightClick: proposal.kind == .rightClick)
                }
            }
            showCursorGesture(for: proposal, reduceMotion: reduceMotion)
            switch proposal.kind {
            case .move: reply(proposal.toolCallID, Self.json(ok: true))
            case .confirm: executeConfirmTool(proposal)
            case .look where isLive: inOrder(proposal.toolCallID) { [weak self] in await self?.executeLook(proposal) }
            case .look: reply(proposal.toolCallID, Self.json(ok: false, error: "look needs the live driver"))
            case .openApp where isLive: inOrder(proposal.toolCallID) { [weak self] in await self?.executeOpenApp(proposal) }
            case .openApp: reply(proposal.toolCallID, Self.json(ok: false, error: "open needs the live driver"))
            default: execute(proposal)
            }

        case .reviewRequired(let review):
            pendingReview = review
            taskLabel = "Confirm: \(review.summary)"
            let epoch = coordinator.stateEpoch
            let bounds = review.sourceObservation.windowBoundsCG
            let anchorCG = coordinator.pendingReviewTargetPointCG ?? CGPoint(x: bounds.midX, y: bounds.midY)
            trackTask { [weak self] in
                guard let self, self.isCurrent(epoch), self.coordinator.pendingReview == review else { return }
                let outcome = await self.awaitOverlayConfirm(id: review.commandID, anchorCG: anchorCG, label: review.summary,
                                                             durationMS: self.defaultConfirmDurationMS, startEpoch: epoch)
                // Skip if it was already resolved by hand.
                guard self.coordinator.pendingReview == review else { return }
                outcome == .approved ? self.approvePendingReview() : self.denyPendingReview(outcome: outcome)
            }

        case .reviewCancelled:
            let didCancel = cancelConfirm()
            pendingReview = nil
            taskLabel = "Confirmation cancelled"
            reply(callID, "{\"cancelled\":\(didCancel),\"ok\":true}")

        case .cancelled:
            if update.kind == .showWidget {
                activeWidgets.removeAll { $0.phase == .building && $0.buildingCallID == update.commandID }
            }
            overlayEngine.cancelActiveInProgress(immediateRemove: false)

        case .rejected(_, let reason):
            if origin == .instant {
                instantCallID = nil
                lastProblem = reason == .readOnlyModeActive ? "Guide only is on." : "The screen changed or input is paused."
                finishTask()
                break
            }
            // Calls from a superseded reply or connection get no answer; every other refusal goes back to Terra.
            guard update.op == .ready, let callID,
                  ![.staleSteeringRevision, .staleConnectionNamespace, .duplicateOrOutOfOrderSequence].contains(reason)
            else { break }
            let message = "The screen changed or the user is busy; use the new screenshot."
            if isLive {
                let receipt = ComputahActionReceipt(ok: false, commandID: update.commandID, toolCallID: callID, method: update.kind.rawValue,
                                                    elapsedMS: 0, refusalCode: reason.rawValue, message: message)
                let epoch = coordinator.stateEpoch
                trackTask { [weak self] in await self?.replyWithScreen(receipt, callID: callID, epoch: epoch) }
            } else {
                reply(callID, Self.json(ok: false, error: "\(reason.rawValue): \(message)"))
            }
        }
        refreshUIState()
    }

    private static func replacesPendingAction(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.prefix(3)
        guard let first = words.first else { return false }
        if ["correction", "cancel", "stop"].contains(first) { return true }
        // A negated "do not cancel" or an additive direction must leave the clock alone.
        let clauses = text.lowercased().split(whereSeparator: { ".!?".contains($0) })
        return clauses.dropFirst().contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("cancel ") }
    }

    private func waitThenReply(_ cmd: ActivePreviewCommand) async {
        let epoch = coordinator.stateEpoch
        let callID = cmd.payload.toolCallID ?? cmd.commandID
        let start = LiveClock.monotonicNanoseconds()
        let seconds = Double(max(0, cmd.payload.durationMS ?? 1_000)) / 1_000
        let delay = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
        requestedDelay = delay
        await withTaskCancellationHandler { await delay.value } onCancel: { delay.cancel() }
        if requestedDelay == delay { requestedDelay = nil }
        guard isCurrent(epoch) else { return }
        if delay.isCancelled {
            let receipt = ComputahActionReceipt(ok: false, commandID: cmd.commandID, toolCallID: callID,
                method: "wait", elapsedMS: LiveClock.elapsedMilliseconds(since: start),
                refusalCode: "interrupted", message: "User changed the instruction. Re-evaluate before acting.")
            return await replyWithScreen(receipt, callID: callID, epoch: epoch)
        }
        guard isCurrent(epoch) else { return }
        let elapsed = LiveClock.elapsedMilliseconds(since: start)
        let receipt = ComputahActionReceipt(ok: true, commandID: cmd.commandID, toolCallID: callID, method: "wait", elapsedMS: elapsed)
        await replyWithScreen(receipt, callID: callID, epoch: epoch)
    }

    // MARK: - Ordering: Pen Queue and Action Chain

    /// Strokes already on screen as live previews finish in place; new ones wait for the pen.
    private func draw(_ cmd: ActivePreviewCommand) {
        if previewedCommandIDs.remove(cmd.commandID) != nil {
            renderPreviewOnOverlay(cmd, isFinalized: true, reduceMotion: effectiveReduceMotion)
        } else {
            drawQueue.append(cmd)
            drainDrawQueue()
        }
    }

    private var penIsBusy: Bool {
        renderSnapshot.strokes.contains { !$0.isCancelled && $0.revealedCount < $0.samples.count }
            || renderSnapshot.labels.contains { !$0.isCancelled && $0.revealedCharacters < $0.fullText.count }
    }

    /// Hands the next queued stroke to the pen whenever it is free, so it never idles while more stream in.
    private func drainDrawQueue() {
        while !drawQueue.isEmpty && !penIsBusy {
            renderPreviewOnOverlay(drawQueue.removeFirst(), isFinalized: true, reduceMotion: effectiveReduceMotion)
            renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        }
    }

    /// Runs `body` after every earlier action, confirm, look and wait. If a confirm queued ahead of it
    /// is not approved, `body` is refused instead: Terra issued it before it could see the outcome.
    private func inOrder(_ callID: String, _ body: @escaping @MainActor () async -> Void) {
        let previous = actionTail
        let denialsAtIssue = confirmDenials
        actionTail = trackTask { [weak self] in
            await previous?.value
            guard let self, !self.stoppedByUser, !Task.isCancelled else { return }
            if self.confirmDenials != denialsAtIssue {
                return self.reply(callID, Self.json(ok: false, error: "not_confirmed: the confirm before this action was not approved"))
            }
            if self.skippedCallIDs.remove(callID) != nil {
                return self.reply(callID, Self.json(ok: false, error: "skipped: an earlier action in this reply failed"))
            }
            self.actionsRunning += 1
            self.updatePhase()
            await body()
            self.actionsRunning -= 1
            self.updatePhase()
        }
    }

    /// The overlay id for a drawing: the one already named by the model's id (its alias), or a new one.
    private func engineID(for cmd: ActivePreviewCommand) -> String {
        guard let name = cmd.payload.drawingID else {
            _ = alias(for: cmd.commandID)
            return cmd.commandID
        }
        if let existing = drawingAliases.first(where: { $0.value == name })?.key { return existing }
        let id = "named-\(name)"
        drawingAliases[id] = name
        return id
    }

    private func renderPreviewOnOverlay(_ cmd: ActivePreviewCommand, isFinalized: Bool, reduceMotion: Bool) {
        let id = engineID(for: cmd)
        let transform = cmd.sourceObservation.transform
        let mappedCG = cmd.points.map { cmd.payload.normalizedCoordinates ? transform.normalizedToCGDesktop($0) : $0 }

        switch cmd.kind {
        case .showWidget, .frost, .circle, .polyline, .ink, .label, .platter, .click, .doubleClick, .rightClick, .drag, .scroll, .text, .hotkey, .confirm:
            lastVoiceSubmit?.hasVisibleAction = true
        default:
            break
        }
        switch cmd.kind {
        case .showWidget:
            if !isFinalized {
                previewWidgetBuilding(from: cmd)
            }
        case .frost:
            let rect: CGRect? = {
                if let r = cmd.payload.targetRect {
                    return cmd.payload.normalizedCoordinates ? transform.normalizedRectToCGDesktop(r).standardized : r.standardized
                }
                if mappedCG.count >= 2 {
                    return CGRect(x: mappedCG[0].x, y: mappedCG[0].y,
                                  width: mappedCG[1].x - mappedCG[0].x, height: mappedCG[1].y - mappedCG[0].y).standardized
                }
                if let c = mappedCG.first {
                    return CGRect(x: c.x - 130, y: c.y - 32, width: 260, height: 64)
                }
                return nil
            }()
            if let rect {
                overlayEngine.upsertFrost(id: id, targetRectCG: rect)
            }
        case .eraseInk:
            if !mappedCG.isEmpty {
                overlayEngine.erase(alongCG: mappedCG, radius: cmd.payload.eraserRadius ?? 22.0)
            }
        case .circle, .polyline, .ink:
            let existing = cmd.payload.drawingID == nil ? nil : renderSnapshot.strokes.first { $0.id == id && !$0.isCancelled }
            let points = mappedCG.isEmpty ? existing?.rawControlPoints ?? [] : mappedCG
            if !points.isEmpty {
                var style = cmd.inkStyle
                if let existing, cmd.payload.requestedColorHex?.isEmpty != false {
                    style.colorHex = existing.style.colorHex
                }
                cursorActionRevision &+= 1
                overlayEngine.upsertStroke(
                    id: id,
                    kind: cmd.inkKind ?? existing?.kind ?? (cmd.kind == .circle ? .circle : .polyline),
                    pointsCG: points,
                    style: style,
                    isFinalized: isFinalized,
                    fillHex: cmd.payload.fillHex ?? existing?.fillHex,
                    highlighter: cmd.payload.highlighter,
                    reduceMotion: reduceMotion
                )
            }
        case .label, .platter:
            // A platter is a glass panel spanning an explicit rect or two corner points.
            let platter: CGRect? = {
                if let r = cmd.payload.platterRect {
                    return cmd.payload.normalizedCoordinates ? transform.normalizedRectToCGDesktop(r).standardized : r
                }
                guard cmd.kind == .platter, mappedCG.count >= 2 else { return nil }
                return CGRect(x: mappedCG[0].x, y: mappedCG[0].y, width: mappedCG[1].x - mappedCG[0].x, height: mappedCG[1].y - mappedCG[0].y).standardized
            }()
            // Editing a label by id keeps what the edit leaves out, and moves it only when points are given.
            let existing = cmd.kind == .label && cmd.payload.drawingID != nil ? overlayEngine.label(id: id) : nil
            let text = cmd.labelText ?? existing?.fullText ?? ""
            guard let anchor = platter.map({ CGPoint(x: $0.midX, y: $0.midY) }) ?? existing?.anchorCG ?? mappedCG.first,
                  !text.isEmpty || platter != nil else { break }
            let textStyle = cmd.payload.labelTextStyle.flatMap { raw -> LabelTextStyle? in
                let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if ["large_title", "largetitle"].contains(norm.lowercased()) { return .largeTitle }
                return LabelTextStyle(rawValue: norm) ?? LabelTextStyle(rawValue: norm.lowercased())
            }
            let isPlatterKind = cmd.kind == .platter
            let color = existing.map { cmd.payload.requestedColorHex ?? $0.colorHex }
                ?? (platter != nil && cmd.payload.platterTintHex == nil && isPlatterKind ? "#FFFFFF" : (cmd.payload.inkStyle?.colorHex ?? "#FFFFFF"))
            overlayEngine.upsertLabel(
                id: id,
                anchorCG: anchor,
                text: text,
                colorHex: color,
                fontSize: cmd.payload.labelFontSize ?? textStyle?.fontSize ?? existing?.fontSize ?? (platter != nil ? 15 : 17),
                emphasized: textStyle?.emphasized ?? (platter != nil),
                platterRect: platter,
                platterTintHex: cmd.payload.platterTintHex ?? (isPlatterKind ? cmd.payload.inkStyle?.colorHex : nil),
                fontName: cmd.payload.labelFontName,
                platterCornerRadius: cmd.payload.platterCornerRadius,
                style: cmd.payload.labelStyle,
                moveTo: existing != nil ? mappedCG.first : nil,
                // Only attach a curved pointer tether for short element callouts; longer conversational
                // answers float cleanly as a glass pill without a line pointing at empty space.
                tetherAnchorCG: (platter == nil && cmd.payload.labelStyle != .plain && text.count <= 36) ? mappedCG.first : nil,
                reduceMotion: reduceMotion
            )
        case .move, .click, .doubleClick, .rightClick, .text:
            if let pt = mappedCG.last {
                cursorActionRevision &+= 1
                _ = overlayEngine.cursorEngine.moveTo(pt, preset: preferences.cursorSpeed,
                                                      explicitSpeedPtsPerSec: cmd.payload.explicitSpeedPtsPerSec, reduceMotion: reduceMotion)
            }
        default:
            break
        }
    }

    /// Actions without a click get a calm cue at the cursor, which stays put: scrolling drifts a
    /// chevron in the scroll direction, typing pulses a caret, a key press ticks, and a drag carries
    /// the pointer from its start to its end.
    private func showCursorGesture(for proposal: ValidatedActionProposal, reduceMotion: Bool) {
        let cursor = overlayEngine.cursorEngine
        switch proposal.kind {
        case .scroll:
            let v = Self.scrollVector(proposal.payload.scrollDirection)
            cursor.emitGesture(.scroll(dx: v.dx, dy: v.dy), durationSec: 0.7)
        case .text:
            let n = Double(proposal.payload.text?.count ?? 10)
            cursor.emitGesture(.typing, durationSec: min(3, max(0.6, n / 35)))
        case .hotkey:
            cursor.emitGesture(.key, durationSec: 0.45)
        case .drag:
            let pts = proposal.payload.points
            if let last = pts.last, pts.count > 1 {
                let end = proposal.payload.normalizedCoordinates ? proposal.sourceObservation.transform.normalizedToCGDesktop(last) : last
                cursor.carry(to: end, reduceMotion: reduceMotion)
            }
        default:
            break
        }
    }

    /// "up", "down", "left", "right" as a unit vector on screen (y down).
    nonisolated static func scrollVector(_ direction: String?) -> (dx: CGFloat, dy: CGFloat) {
        switch direction?.lowercased() {
        case "up": (0, -1)
        case "left": (-1, 0)
        case "right": (1, 0)
        default: (0, 1)
        }
    }

    private func execute(_ proposal: ValidatedActionProposal) {
        guard !stoppedByUser else { return }
        lastVoiceSubmit?.hasVisibleAction = true
        inOrder(proposal.toolCallID) { [weak self] in
            guard let self else { return }
            await (self.isLive ? self.executeLiveAction(proposal) : self.executePracticeAction(proposal))
        }
    }

    /// Executes one helper action with proper window-lease acquisition in live mode (avoiding
    /// `missingLease` on display-only observations), or directly through the fixture driver in practice mode.
    internal func executeHelperAction(
        proposal: ValidatedActionProposal,
        pointsCG: [CGPoint]
    ) async -> ComputahActionReceipt {
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        func refused(_ code: String, _ message: String) -> ComputahActionReceipt {
            ComputahActionReceipt(
                ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                method: proposal.kind.rawValue, elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                refusalCode: code, message: message, effectKind: "refused"
            )
        }
        if preferences.guideOnly && (proposal.kind.injectsOSInput || proposal.kind == .openApp) {
            return refused("guide_only", "Guide only is on. Explain or point instead.")
        }
        if coordinator.shouldRequireActionReview(kind: proposal.kind, payload: proposal.payload) {
            return refused("review_required", "Ask the main assistant to request approval for this action.")
        }
        guard isLive, let client = computahClient else {
            let liveObs = coordinator.latestObservation ?? proposal.sourceObservation
            return await activeDriver.execute(proposal: proposal, liveObservation: liveObs, coordinator: coordinator)
        }
        do {
            let windows = try await client.listWindows()
            let usesPointer = proposal.kind != .text && proposal.kind != .hotkey || (proposal.kind == .text && proposal.targetPointCG != nil)
            let anchor = proposal.kind == .drag ? pointsCG.first : proposal.targetPointCG
            let target = usesPointer
                ? anchor.flatMap { topmostWindow(at: $0, in: windows) }
                : focusedWindow(in: windows)
            guard let target else {
                return refused("no_target_window", "No actionable window found at that location.")
            }
            let cached = windowSnapshots[target.windowID].flatMap { $0.epoch == epoch ? $0 : nil }
            var windowObs: Observation
            if let cached { windowObs = cached } else { windowObs = try await observeWindow(target, client: client) }
            windowSnapshots[target.windowID] = windowObs
            guard isCurrent(epoch) else { return refused("stale_epoch", "Session state changed.") }

            var payload = proposal.payload
            payload.points = pointsCG
            payload.normalizedCoordinates = false
            let offSpace = reachableOffSpace(target)
            let finalPayload: CommandPayload
            if offSpace {
                switch offSpacePayload(payload, kind: proposal.kind, point: proposal.targetPointCG, obs: windowObs) {
                case .success(let p): finalPayload = p
                case .failure(let err): return refused(err.code, err.message)
                }
            } else {
                finalPayload = payload
            }
            let windowProposal = ValidatedActionProposal(
                commandID: proposal.commandID,
                toolCallID: proposal.toolCallID,
                kind: proposal.kind,
                sourceObservation: windowObs,
                validatedAtMonotonicNS: proposal.validatedAtMonotonicNS,
                payload: finalPayload,
                targetPointCG: usesPointer ? proposal.targetPointCG : nil,
                approvedByReview: proposal.approvedByReview,
                stayInBackground: offSpace
            )
            var receipt = await client.execute(proposal: windowProposal, liveObservation: windowObs, coordinator: coordinator)
            if !receipt.ok, Self.reobserveRefusals.contains(receipt.refusalCode ?? ""), isCurrent(epoch) {
                windowObs = try await observeWindow(target, client: client)
                windowSnapshots[target.windowID] = windowObs
                let retry = ValidatedActionProposal(
                    commandID: proposal.commandID,
                    toolCallID: proposal.toolCallID,
                    kind: proposal.kind,
                    sourceObservation: windowObs,
                    validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
                    payload: finalPayload,
                    targetPointCG: usesPointer ? proposal.targetPointCG : nil,
                    approvedByReview: proposal.approvedByReview,
                    stayInBackground: offSpace
                )
                receipt = await client.execute(proposal: retry, liveObservation: windowObs, coordinator: coordinator)
            }
            return receipt
        } catch {
            return refused("helper_action_failed", error.localizedDescription)
        }
    }

    /// Practice mode: the in-process fixture driver acts on the practice window.
    private func executePracticeAction(_ proposal: ValidatedActionProposal) async {
        let epoch = coordinator.stateEpoch
        let liveObs = coordinator.latestObservation ?? proposal.sourceObservation
        let receipt = await activeDriver.execute(proposal: proposal, liveObservation: liveObs, coordinator: coordinator)
        guard isCurrent(epoch) else { return }
        let jpeg = latestFrameCGImage.flatMap { FrameChangeDetector.encodeJPEG(cgImage: $0, maxSide: preferences.model.imageMaxSide, quality: 0.78) }
        publishFreshFixtureObservation(signature: "post-action-\(proposal.commandID)-\(receipt.ok)", jpegData: jpeg)
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch)
    }

    private func executeConfirmTool(_ proposal: ValidatedActionProposal) {
        let epoch = coordinator.stateEpoch
        let bounds = proposal.sourceObservation.windowBoundsCG
        let anchorCG = proposal.targetPointCG ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let targetRectCG = proposal.payload.targetRect.map { r in
            proposal.payload.normalizedCoordinates ? proposal.sourceObservation.transform.normalizedRectToCGDesktop(r).standardized : r.standardized
        }
        let label = (proposal.payload.labelText ?? proposal.payload.targetLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        inOrder(proposal.toolCallID) { [weak self] in
            guard let self, self.isCurrent(epoch) else { return }
            let outcome = await self.awaitOverlayConfirm(id: proposal.commandID, anchorCG: anchorCG, label: label.isEmpty ? "Confirm action" : label,
                                                         durationMS: self.defaultConfirmDurationMS, startEpoch: epoch, targetRectCG: targetRectCG)
            if outcome != .approved {
                self.confirmDenials += 1
                self.lastProblem = outcome == .timeout ? "The confirmation timed out, so that step didn't run." : "You declined that step."
            }
            guard self.isCurrent(epoch) else { return }
            self.reply(proposal.toolCallID, "{\"approved\":\(outcome == .approved),\"outcome\":\"\(outcome.rawValue)\"}")
        }
    }

    public func stepRenderClock(nowSec: Double = LiveClock.monotonicSeconds()) {
        let startNS = LiveClock.monotonicNanoseconds()
        renderSnapshot = overlayEngine.tick(nowSec: nowSec, reduceMotion: effectiveReduceMotion)
        drainDrawQueue()
        coordinator.recordRenderFrame(durationMS: LiveClock.elapsedMilliseconds(since: startNS), fps: 60.0)
    }

    private func updatePhase() {
        let next: AgentPhase = !isSessionRunning || stoppedByUser ? .idle : (actionsRunning > 0 ? .acting : .thinking)
        if phase != next { phase = next }
    }

    public func refreshUIState() {
        updatePhase()
        telemetry = coordinator.snapshotTelemetry()
        pendingReview = coordinator.pendingReview
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        drainDrawQueue()
    }

    public var effectiveReduceMotion: Bool {
        preferences.reduceMotionOverride
    }

    // MARK: - Guided Practice Scenarios

    public func runMidStrokeSteeringDemo() {
        clearOverlay()
        submitOrSteerPrompt("Circle the export button")
        Task { [weak self] in
            // Steer while the Export circle is about half drawn.
            try? await Task.sleep(nanoseconds: 110_000_000)
            await MainActor.run { self?.submitOrSteerPrompt("Actually, the other one") }
        }
    }

    public func runActionReviewDemo() {
        clearOverlay()
        submitOrSteerPrompt("Send report externally")
    }

    public func runInterruptibleTypingDemo() {
        clearOverlay()
        submitOrSteerPrompt("Type Q4 launch approved — shipping live overlay tonight.")
    }
}

// MARK: - Voice Latency: Preload, End of Speech, Native Audio

extension LiveCompanionController {
    /// The adapter when it talks to the native-audio realtime model.
    var nativeAdapter: OpenAIResponsesWebSocketAdapter? {
        (modelAdapter as? OpenAIResponsesWebSocketAdapter).flatMap { $0.configuration.isRealtime ? $0 : nil }
    }

    private var adapterIsIdle: Bool {
        (modelAdapter as? OpenAIResponsesWebSocketAdapter).map { !$0.isBusy } ?? false
    }

    /// Speech onset or the first typed character of a new task: start timing and send the screen ahead.
    func beginTurn(mode: String) {
        guard adapterIsIdle else { return }
        timeline = TurnTimeline()
        timeline.mode = mode
        beginPreload()
    }

    /// End of speech: commit the turn first (transcriber or native model), then re-check the preloaded screen.
    func handleSpeechEnd(_ endNS: UInt64) {
        let waitedMS = audioPipeline.meter.lastEndSilenceMS
        if timeline.speechEndNS == nil {
            let waited = UInt64(waitedMS) * 1_000_000
            timeline.speechEndNS = endNS > waited ? endNS - waited : endNS
            timeline.endpointMS = waitedMS
        }
        if nativeAdapter != nil {
            finishNativeSpokenTurn()
        } else {
            let active = transcriber
            Task { await active.commitTurn(endedAtMonotonicNS: endNS) }
            // If speech held a prior partial/continuation and the new tail produced no extra words, flush cleanly.
            if pendingVoiceContinuation != nil {
                continuationFlushTask?.cancel()
                continuationFlushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    guard let self, !Task.isCancelled, !self.isUserSpeaking, !self.audioPipeline.meter.isSpeaking,
                          let pending = self.pendingVoiceContinuation else { return }
                    self.pendingVoiceContinuation = nil
                    self.lastDeicticCrop = pending.crop
                    self.lastVoiceSubmit = (text: pending.text, submittedAtNS: LiveClock.monotonicNanoseconds(), crop: pending.crop, hasVisibleAction: false)
                    self.submitOrSteerPrompt(pending.text, deicticCrop: pending.crop, preserveVoiceContinuationState: true)
                }
            }
        }
        refreshPreload()
    }

    /// Captures the screen and sends it (with the desk map) to the model while the user is still talking or typing.
    func beginPreload() {
        guard isLive, preloadTask == nil, let adapter = modelAdapter as? OpenAIResponsesWebSocketAdapter, !adapter.isBusy else { return }
        shownDisplayID = nil
        preloadedScreen = nil
        preloadChecked = false
        preloadTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, let screen = try? await self.observeScreen(), !Task.isCancelled else { return }
            if await adapter.preload(observation: screen.observation, frame: screen.frame), !Task.isCancelled {
                self.preloadedScreen = screen
            }
        }
    }

    /// Speech end: if the screen changed since the preload, send only a fresh screenshot; otherwise keep the preload.
    func refreshPreload() {
        guard let first = preloadTask, preloadRefreshTask == nil else { return }
        preloadRefreshTask = Task { @MainActor [weak self] in
            await first.value
            guard let self, !Task.isCancelled, let pre = self.preloadedScreen, let adapter = self.modelAdapter as? OpenAIResponsesWebSocketAdapter,
                  let now = try? await self.observeScreen(), !Task.isCancelled else { return }
            if !ScreenChange.differs(pre, now) {
                // Actions stay grounded on the screenshot the model already has.
                self.coordinator.registerObservation(pre.observation)
                self.timeline.preload = "hit"
            } else if await adapter.preload(observation: now.observation, frame: now.frame) {
                guard !Task.isCancelled else { return }
                self.preloadedScreen = now
                self.timeline.preload = "refresh"
            } else {
                guard !Task.isCancelled else { return }
                self.preloadedScreen = nil
            }
            self.preloadChecked = true
        }
    }

    /// The screen a new turn is grounded on, from the preload when it is still current. Typed turns are checked
    /// here; a changed screen comes back fresh (and goes with the words). Nil when nothing was preloaded.
    func takePreloadedScreen() async -> (observation: Observation, frame: CapturedFrame)? {
        let first = preloadTask, refresh = preloadRefreshTask
        preloadTask = nil
        preloadRefreshTask = nil
        await first?.value
        await refresh?.value
        let pre = preloadedScreen, checked = preloadChecked
        preloadedScreen = nil
        preloadChecked = false
        guard let pre, pre.observation.epoch == coordinator.stateEpoch,
              pre.observation.displayGeneration == coordinator.displayGeneration else {
            timeline.preload = "miss"
            return nil
        }
        if checked { return pre }
        guard let now = try? await observeScreen() else { return nil }
        if ScreenChange.differs(pre, now) {
            timeline.preload = "miss"
            return now
        }
        coordinator.registerObservation(pre.observation)
        timeline.preload = "hit"
        return pre
    }

    /// Native audio: speech end starts a task (or, while one runs, adds to it) with the audio the model heard.
    func finishNativeSpokenTurn() {
        guard let adapter = nativeAdapter else { return }
        let busy = adapter.isBusy
        var rev = coordinator.steeringRevision
        if !busy {
            cancelAllInFlightTasks()
            stoppedByUser = false
            haltState = .active
            lastProblem = nil
            isSessionRunning = true
            taskLabel = "Working on it"
            if preloadTask == nil { shownDisplayID = nil }
            refreshUIState()
            rev = coordinator.steer(instruction: "Spoken task").steeringRevision
            timeline.submitNS = timeline.speechEndNS ?? LiveClock.monotonicNanoseconds()
        }
        let live = isLive
        Task { @MainActor [weak self] in
            guard let self else { return }
            var screen: (observation: Observation, frame: CapturedFrame)?
            if !busy {
                screen = live ? await self.takePreloadedScreen() : nil
                if screen == nil, live { screen = try? await self.observeScreen() }
                // No-op when this exact screen already went ahead.
                if let screen { await adapter.preload(observation: screen.observation, frame: screen.frame) }
            }
            let obs = screen?.observation ?? self.coordinator.latestObservation ?? self.publishFreshFixtureObservation(signature: "voice-turn")
            await adapter.submitAudioTurn(observation: obs, steeringRevision: rev, displayGeneration: self.coordinator.displayGeneration,
                                          connectionNamespace: self.coordinator.connectionNamespace)
        }
    }

    /// Logs the pending step once its outputs went out and the model answered.
    func logStep(nextNS: UInt64, next: String) {
        guard let step = pendingStep, step.sentNS != nil else { return }
        pendingStep = nil
        Self.log(step.logLine(nextNS: nextNS, next: next))
    }

    func markFirstActionDone() {
        guard timeline.firstToolCallNS != nil, timeline.firstActionDoneNS == nil else { return }
        timeline.firstActionDoneNS = LiveClock.monotonicNanoseconds()
        if let line = timeline.logLine { Self.log(line) }
    }
}

// MARK: - Recovery: connection, takeover, permissions, limits, driver

extension LiveCompanionController {
    /// Watches the network path (the app turns this on; tests drive `networkPathChanged`).
    public func startNetworkWatch() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in self?.networkPathChanged(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "computah-live.network"))
        pathMonitor = monitor
    }

    public func networkPathChanged(online: Bool) {
        guard online != internetAvailable else { return }
        internetAvailable = online
        guard autoRecover, usesInternet else { return }
        if online {
            if issue?.kind == .offline { scheduleReconnect() }
        } else {
            reconnectTask?.cancel()
            reconnectTask = nil
            pauseForConnection()
            var offline = LiveIssue(.offline)
            if voiceStoppedForConnection {
                offline = LiveIssue(kind: .offline, title: offline.title, detail: "Voice is off until you're back online. The task picks up when you are.")
            }
            issue = offline
        }
    }

    /// The socket dropped while the network looks fine: reconnect after a short countdown.
    func handleSocketDropped(immediate: Bool = false) {
        guard autoRecover, isOnline, reconnectTask == nil else { return }
        pauseForConnection()
        scheduleReconnect(countdown: immediate ? 0 : nil)
    }

    /// Pauses the task for a lost connection: actions stop, held keys and buttons are released, voice stops.
    func pauseForConnection() {
        stopReply()
        if isSessionRunning, let text = taskText { resumeTaskText = text }
        releaseAndQuiet()
        if voiceState == .listening || voiceState == .muted {
            Task { await self.capturePipeline.stopWarmStream() }
            audioPipeline.stopMicrophone(playCue: false)
            let active = transcriber
            Task { await active.stop() }
            voiceState = .off
            voiceStoppedForConnection = true
        }
        let adapter = modelAdapter
        Task { await adapter.disconnect() }
        taskLabel = "Paused · Waiting for the connection"
        refreshUIState()
    }

    /// Stops what's running without ending the session: actions, queued drawing, held input.
    private func releaseAndQuiet() {
        cancelAllInFlightTasks()
        actionTail = nil
        drawQueue.removeAll()
        modelAdapter.silenceImmediately()
        isSessionRunning = false
        let driver = activeDriver
        let ids = leases.values.map(\.leaseID)
        leases.removeAll()
        Task { for id in ids { await driver.emergencyStop(leaseID: id, reason: "paused") } }
    }

    private func scheduleReconnect(countdown: Int? = nil) {
        reconnectTask?.cancel()
        let seconds = countdown ?? min(30, reconnectCountdownSeconds << min(reconnectFailures, 4))
        let tick = countdownTickNS
        reconnectTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            for left in stride(from: seconds, to: 0, by: -1) {
                self?.issue = LiveIssue(.reconnecting(secondsLeft: left))
                try? await Task.sleep(nanoseconds: tick)
                if Task.isCancelled { return }
            }
            await self?.attemptReconnect()
        }
    }

    private func attemptReconnect() async {
        guard !Task.isCancelled, isOnline, let adapter = modelAdapter as? LiveModelLifecycle else { return }
        issue = LiveIssue(.reconnecting(secondsLeft: 0))
        let ok = await adapter.reconnect(timeoutMS: reconnectTimeoutMS)
        guard !Task.isCancelled, isOnline, modelAdapter === adapter else { return }
        reconnectTask = nil
        if ok {
            reconnectFailures = 0
            issue = nil
            resumeAfterConnection()
        } else {
            reconnectFailures += 1
            if reconnectFailures >= maxReconnectAttempts { issue = LiveIssue(.connectionFailed) } else { scheduleReconnect() }
        }
    }

    func retryConnection() {
        reconnectFailures = 0
        if issue?.kind == .captureFailed {
            issue = nil
            submitOrSteerPrompt()
        } else if isOnline {
            scheduleReconnect(countdown: 0)
        }
    }

    private func resetRecovery() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectFailures = 0
        voiceStoppedForConnection = false
        resumeTaskText = nil
    }

    func cancelReconnect() {
        resetRecovery()
        issue = nil
        taskLabel = "Paused"
    }

    private func resumeAfterConnection() {
        if voiceStoppedForConnection {
            voiceStoppedForConnection = false
            toggleVoice()
        }
        guard let text = resumeTaskText else { return }
        resumeTaskText = nil
        resumeTask(text, note: "The connection dropped and came back, so earlier context is gone. "
            + "Actions you took before may already have taken effect: check this screenshot before repeating any.")
    }

    /// Continues a task with a fresh screenshot and a note for the model, keeping the task's text.
    func resumeTask(_ text: String, note: String) {
        stoppedByUser = false
        haltState = .active
        isSessionRunning = true
        taskLabel = text
        let rev = coordinator.steer(instruction: text).steeringRevision
        let live = isLive
        trackTask { [weak self] in
            guard let self else { return }
            let screen: (observation: Observation, frame: CapturedFrame?)
            if live {
                guard let shot = try? await self.observeScreen() else { return self.handleCaptureFailure() }
                screen = (shot.observation, shot.frame)
            } else {
                screen = (self.publishFreshFixtureObservation(), self.capturePipeline.mailbox.peekLatest())
            }
            await self.modelAdapter.submitInstruction(
                "\(note)\nThe task: \(text)", observation: screen.observation, frame: screen.frame, deicticCrop: nil,
                steeringRevision: rev, displayGeneration: self.coordinator.displayGeneration,
                connectionNamespace: self.coordinator.connectionNamespace)
        }
    }

    /// After a takeover, waits until the person has left the mouse and keyboard alone, then continues.
    func resumeAfterQuiet() {
        guard let text = taskText else { return }
        takeoverResumeTask?.cancel()
        let quiet = takeoverQuietSeconds
        takeoverResumeTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                if self.userIdleSeconds() >= quiet { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, !Task.isCancelled, self.haltState == .pausedByTakeover else { return }
            self.takeoverResumeTask = nil
            self.resumeTask(text, note: "You were paused because the person used the mouse or keyboard. "
                + "The rest of your last reply was skipped and held keys were released. Check this screenshot, then continue.")
        }
    }

    func noteReplyLatency(_ ms: Double) {
        guard !modelAdapter.configuration.isLocalEndpoint else { return }
        if ms > slowReplyMS {
            slowStreak += 1
            if slowStreak >= 2, issue == nil { issue = LiveIssue(.slowConnection) }
        } else {
            slowStreak = 0
            if issue?.kind == .slowConnection { issue = nil }
        }
    }

    func handleServerError(code: String, message: String) {
        let lower = (code + " " + message).lowercased()
        if ["context_length_exceeded", "string_above_max_length", "request_too_large"].contains(code)
            || lower.contains("too long") || lower.contains("maximum context") {
            unsentText = taskText
            issue = LiveIssue(.requestTooLong)
        } else if code == "output_truncated" {
            issue = LiveIssue(kind: .modelUnavailable, title: "Reply cut short",
                              detail: "The model hit its output limit. Check the last step before continuing.", dismissible: true)
        } else if code == "insufficient_quota" {
            issue = LiveIssue.quotaExhausted(for: preferences.model.provider)
        } else if ["server_error", "service_unavailable", "overloaded", "rate_limit_exceeded"].contains(code)
                    || lower.contains("overloaded") || lower.contains("try again") {
            issue = LiveIssue(.serviceUnavailable)
        } else if preferences.model.provider != .openAIResponses && preferences.model.provider != .offlineRehearsal {
            unsentText = taskText
            if code == "model_not_found" {
                issue = LiveIssue(kind: .modelUnavailable, title: "Model not found",
                                  detail: "Check the model name and server address.", actions: [.chooseModel], dismissible: true)
            } else {
                issue = LiveIssue(.modelUnavailable)
            }
        } else {
            return
        }
        isSessionRunning = false
        taskLabel = "Stopped"
        refreshUIState()
    }

    func handleCaptureFailure() {
        isSessionRunning = false
        unsentText = taskText
        if !CGPreflightScreenCaptureAccess() {
            pauseForPermission(.screenRecordingOff)
        } else {
            if let app = capturePipeline.sharedApplicationID {
                issue = LiveIssue(kind: .captureFailed, title: "Can’t see the shared app",
                                  detail: "Show a window of \(app) on this display and retry.", actions: [.retry])
            } else {
                issue = LiveIssue(.captureFailed)
            }
            taskLabel = "Couldn't capture the screen"
        }
    }

    func pauseForPermission(_ kind: LiveIssue.Kind) {
        if isSessionRunning, let text = taskText { resumeTaskText = text }
        halt(.pausedByTakeover, reason: .permissionRevoked)
        issue = LiveIssue(kind)
        taskLabel = "Paused · Needs a permission"
        refreshUIState()
    }

    /// At the spend cap the task pauses: what couldn't be sent waits until the cap is raised.
    func checkSpendLimit() {
        guard let budget, !budget.allowsMore, issue?.kind != .limitReached else { return }
        issue = LiveIssue(.limitReached)
        if isSessionRunning { taskLabel = "Paused · Spending limit reached" }
    }

    func spendLimitRaised() {
        guard issue?.kind == .limitReached, budget?.allowsMore != false else { return }
        issue = nil
        guard let adapter = modelAdapter as? LiveModelLifecycle, adapter.hasUnsentTurn else { return }
        isSessionRunning = true
        taskLabel = taskText ?? "Continuing"
        Task { _ = await adapter.resendUnsent() }
    }

    /// The driver process exited: say so, start a new one, and continue the task.
    func handleDriverExit() {
        guard autoRecover else { return }
        if isSessionRunning, let text = taskText { resumeTaskText = text }
        releaseAndQuiet()
        computahClient = nil
        isLiveCapture = false
        issue = LiveIssue(.driverRestarting)
        taskLabel = "Restarting the controls"
        driverRestarts += 1
        let attempt = driverRestarts
        trackTask { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(min(attempt, 5)) * 500_000_000)
            await self.startLiveSession(driver: self.makeDriver?())
            guard self.isLiveCapture else {
                self.issue = LiveIssue(kind: .driverRestarting, title: "The controls stopped",
                                       detail: "Quit and reopen Computah Live.", actions: [])
                return
            }
            self.issue = nil
            if let text = self.resumeTaskText {
                self.resumeTaskText = nil
                self.resumeTask(text, note: "The controls restarted. Check this screenshot before repeating any action.")
            }
        }
    }

    /// Shows a dismissible issue for a few seconds.
    func showBriefly(_ brief: LiveIssue, seconds: Double = 4) {
        guard issue == nil else { return }
        issue = brief
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            if self?.issue == brief { self?.issue = nil }
        }
    }
}
