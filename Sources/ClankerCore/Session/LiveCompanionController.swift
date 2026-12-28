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

/// The overlay's per-frame picture, published on its own so only the overlays redraw every frame.
@MainActor
public final class OverlayFrame: ObservableObject {
    @Published public var snapshot: OverlayRenderSnapshot
    public init(_ snapshot: OverlayRenderSnapshot) { self.snapshot = snapshot }
}

/// Wires the session coordinator, model adapter, transcriber, overlay and the `computah` driver.
/// Live mode is screen-first: the model sees one display at a time and acts on whatever window is under a point.
/// The class holds state; its behaviour lives in the `LiveCompanionController+*.swift` extensions.
@MainActor
public final class LiveCompanionController: ObservableObject {
    public let coordinator: LiveSessionCoordinator
    public let overlayEngine: OverlayStageEngine
    public let capturePipeline: ScreenCapturePipeline
    public let audioPipeline: AudioVoicePipeline
    public let fixtureDriver: FixtureComputahDriver
    public let cursorLog: CursorTrajectoryLog
    public let deicticResolver: DeicticPointerResolver
    public internal(set) var modelAdapter: LiveModelAdapter
    public internal(set) var transcriber: StreamingTranscriber
    public internal(set) var activeDriver: ComputahDriverBridge

    /// Latest full screenshot, used to crop what the user points at ("this one").
    private var _latestFrameCGImage: CGImage?
    private var _latestFrameCGImageID: UInt64?
    private var _latestFrameCGImageOverride = false
    /// Latest captured screenshot as a `CGImage`, decoded lazily on demand (deictic crops / tests)
    /// rather than synchronously on `@MainActor` for every screenshot.
    public var latestFrameCGImage: CGImage? {
        get {
            if _latestFrameCGImageOverride { return _latestFrameCGImage }
            guard let frame = capturePipeline.latestFrame, let jpeg = frame.jpegData else { return nil }
            if _latestFrameCGImageID == frame.frameID { return _latestFrameCGImage }
            _latestFrameCGImageID = frame.frameID
            let decoded = CGImageSourceCreateWithData(jpeg as CFData, nil)
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            _latestFrameCGImage = decoded
            return decoded
        }
        set {
            _latestFrameCGImage = newValue
            _latestFrameCGImageID = nil
            _latestFrameCGImageOverride = true
        }
    }

    func invalidateLatestFrameCGImage() {
        _latestFrameCGImage = nil
        _latestFrameCGImageID = nil
        _latestFrameCGImageOverride = false
    }

    @Published private var currentPreferences: CompanionPreferences

    public var preferences: CompanionPreferences {
        get { currentPreferences }
        set { applyPreferences(newValue) }
    }

    /// Publishes only when the active model configuration changes (avoids 30 Hz voice-meter churn in setup sheets).
    package var modelPublisher: AnyPublisher<ModelConfiguration, Never> {
        $currentPreferences.map(\.model).removeDuplicates().eraseToAnyPublisher()
    }

    func applyPreferences(_ value: CompanionPreferences, credentialsChanged: Bool = false) {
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
        computahClient?.foregroundPerAction = preferences.preferForegroundControl
        if credentialsChanged || oldValue.model != next.model || oldValue.voiceMode != next.voiceMode
            || oldValue.enableHelpers != next.enableHelpers {
            setModelAdapter(Self.makeAdapter(preferences, key: runtimeAPIKey, budget: budget))
        }
        applySilencesAndCap()
        if oldValue.spendCapUSD != preferences.spendCapUSD {
            spendLimitRaised()
            checkSpendLimit()
        }
        if next.transcriptionBackend != oldValue.transcriptionBackend ||
            (next.transcriptionBackend == .appleOnDevice && next.speechLocaleIdentifier != oldValue.speechLocaleIdentifier) ||
            (credentialsChanged && next.transcriptionBackend == .gptLiveTranscribe) {
            setTranscriber(Self.makeTranscriber(next, key: effectiveOpenAIAPIKey, budget: budget))
        }
        if oldValue.wakeWordEnabled != preferences.wakeWordEnabled || oldValue.wakeWords != preferences.wakeWords
            || oldValue.wakeWordSensitivity != preferences.wakeWordSensitivity {
            syncWakeWord()
        }
    }

    private func applySilencesAndCap() {
        audioPipeline.meter.endSilenceMS = preferences.endOfSpeechSilenceMS
        audioPipeline.meter.holdSilenceMS = preferences.endOfSpeechHoldMS
        budget?.capUSD = preferences.spendCapUSD
    }

    private var suppressingPromptBeginTurn = false

    @Published public var promptText: String = "" {
        didSet {
            guard !suppressingPromptBeginTurn else { return }
            if oldValue.isEmpty && !promptText.isEmpty {
                beginTurn(mode: "typed")
            } else if !oldValue.isEmpty && promptText.isEmpty {
                cancelPreload()
            }
        }
    }

    /// Restores draft text without starting a fresh turn or triggering screenshot preloading.
    public func restoreDraft(_ text: String) {
        suppressingPromptBeginTurn = true
        defer { suppressingPromptBeginTurn = false }
        promptText = text
    }

    public func stopWarmCaptureIfIdle() {
        guard !isSessionRunning else { return }
        Task { await self.capturePipeline.stopWarmStream() }
    }

    @Published public var liveTranscript: String = "" {
        didSet {
            guard liveTranscript != oldValue else { return }
            if liveTranscript.isEmpty { speechRewrite = nil; spoken = SpokenDisplay() } else { spoken.hear(liveTranscript) }
        }
    }
    /// The same words as the pill shows them.
    @Published var spoken = SpokenDisplay()
    public var spokenText: String { spoken.text }
    public var spokenRewrites: Int { spoken.rewrites }
    var speechRewrite: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    /// The request whose conversation was already started over for being too long.
    var startedOverFor: String?
    /// Times in a row the model was busy or down.
    var outages = 0
    /// Speech that began before this was taken back, by Esc or by muting in the middle of it.
    var speechWithdrawnNS: UInt64 = 0
    // Recognition can finish out of order. Only actual words supersede older speech.
    var lastSpokenOnsetNS: UInt64 = 0
    func acceptsSpeech(_ utterance: TranscriptUtterance) -> Bool {
        utterance.speechOnsetNS >= max(speechWithdrawnNS, lastSpokenOnsetNS)
    }
    /// Bumped whenever voice listening is cancelled or speech is withdrawn so queued speech-end callbacks cannot fire late.
    var voiceGeneration: UInt64 = 0
    /// A finished sentence whose words haven't come back yet.
    var wordsComing = false
    /// Closes the transcriber once the last sentence is in.
    var closingEar: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var earStopped: Task<Void, Never>?
    /// Words the small model is reading as an answer to a card.
    var wordsForCard: (cardID: String, said: TranscriptUtterance)?
    var cardReading: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var readAnswerOverride: (@Sendable (_ said: String, _ card: String) async -> SpokenAnswer?)?
    var rewriteSpeechOverride: (@Sendable (String) async -> String?)?

    public let pillSummarizer = PillSummarizer()
    /// Replacing or clearing the task cancels the old one.
    var pillSummaryTask: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var pendingHelperReports: [String] = []
    @Published public var isCompactVoiceMode: Bool = false
    @Published public var isSessionRunning: Bool = false {
        didSet {
            if !isSessionRunning { finishVoiceReviewCount() }
            updatePhase()
        }
    }

    // Starts at actual submission, so a spoken yes or a partial transcript never becomes a new task.
    var voiceReviewCount: VoiceReviewCount?

    /// One plain sentence about the last refused, blocked or declined step; cleared by a new task.
    @Published public internal(set) var lastProblem: String?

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

    var dismissedIssueKind: LiveIssue.Kind?
    var briefIssue: (shown: LiveIssue, setup: LiveIssue?, timer: Task<Void, Never>)?

    /// Live model spending so far, mirrored from the budget.
    @Published public private(set) var spentUSD: Double = 0

    var actionsRunning = 0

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
    var taskText: String?
    var priorDialogContext: String?

    /// Text that couldn't be sent (too long, screen couldn't be captured), for the person to edit.
    @Published public internal(set) var unsentText: String?

    var internetAvailable = true

    var usesInternet: Bool {
        let model = modelAdapter.configuration
        return model.provider != .offlineRehearsal && !model.isLocalEndpoint
    }

    var isOnline: Bool { !usesInternet || internetAvailable }

    /// The task to resume once the connection, driver or spend limit allows.
    var resumeTaskText: String?

    var voiceStoppedForConnection = false
    let audioLine = AudioLine()
    var reconnectTask: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var reconnectFailures = 0
    var slowStreak = 0
    /// Running while a reply, or the words just said, are awaited.
    var slowWatch: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var dialogBlock: DialogBlock?
    var dialogTimeout: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var dialogCheck: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var takeoverResumeTask: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var driverRestarts = 0
    var pathMonitor: NWPathMonitor?

    /// Seconds in a reconnect countdown, its tick length, and the attempts before giving up.
    public var reconnectCountdownSeconds = 3
    public var countdownTickNS: UInt64 = 1_000_000_000
    public var maxReconnectAttempts = 4
    public var reconnectTimeoutMS = 5_000
    public var driverRestartDelayMS = 500
    public var laterActionsTimeoutMS = 30_000
    /// Quiet-window backoff cap after a driver `user_active` refusal.
    public var userActiveMaxWaitSeconds: Double = 3.0
    /// How long an action gets to show its effect before the next one in the same reply aims.
    public var settleBeforeAimNS: UInt64 = 100_000_000
    /// After the last live word, how long held work waits for the finished sentence before carrying on.
    public var speechHoldGraceNS: UInt64 = 3_000_000_000
    /// Brings back a window that stays minimized or on another desktop although its app is in front (tests inject it).
    var surfaceOffSpaceWindow: @MainActor (_ pid: UInt32, _ title: String) async -> Bool = { pid, title in
        await Task.detached(priority: .userInitiated) { AppLaunch.surfaceOffSpaceWindow(pid: pid, title: title) }.value
    }
    /// Optional test override for foreground system-overlay keyboard delivery.
    var deliverOverlayKey: ((_ proposal: ValidatedActionProposal, _ pid: UInt32) -> ComputahActionReceipt)?
    /// Checks whether `pid` owns a visible overlay window above layer 0 (tests override as needed).
    var hasOverlayWindowForPID: (UInt32) -> Bool = { pid in
        WindowServer.windows().contains { $0.pid == pid && $0.layer > 0 && $0.onScreen && $0.alpha > 0.01 && !$0.bounds.isEmpty }
    }

    /// Replies slower than this, twice in a row, mean a slow connection.
    public var slowReplyMS: Double = 4_000
    /// No word at all from the model for this long: the request is lost, so it goes out again on a new connection.
    public var lostReplyMS: Double = 12_000
    var lostReplies = 0
    var lostReplyWatch: Task<Void, Never>? { didSet { oldValue?.cancel() } }

    /// Quiet time after the person's last input before a paused task resumes.
    public var takeoverQuietSeconds: Double = 1.0

    /// Waits between polls while an app opens or quits (tests step a fake clock).
    var pollPause: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// Seconds since the person's last mouse or key input (tests inject it).
    public var userIdleSeconds: () -> Double = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    @Published public var taskLabel: String = "Ready"
    var meterShownAt = -Double.infinity
    @Published public var voiceState: VoiceState = .off { didSet { voiceSessionChanged() } }

    /// Listens for "computer" while no voice session is running.
    public let wakeWordEngine = WakeWordEngine()

    @Published public private(set) var wakeWordState: WakeWordState = .off

    /// Pause after a voice session ends before the wake word listens again (tests use 0).
    public var wakeRearmDelay: TimeInterval = 0.6

    private var wakeRearmTask: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    private var wakeStateSink: AnyCancellable?
    @Published public var voiceLevel: Float = 0
    @Published public var voiceBands: [Float] = Array(repeating: 0, count: 8)
    @Published public var isUserSpeaking: Bool = false
    @Published public var pendingReview: ActionReviewRequest?
    /// Review command ID waiting behind `actionTail` or speech hold; hidden from `refreshUIState()` until ready.
    var deferredReviewID: String?
    /// True exactly while the composer draws a policy review as its own card (overlay hides its strip).
    @Published public var composerShowsReviewCard = false
    @Published public var permissions: PermissionSnapshot = PermissionSnapshot.currentReadOnly()
    @Published public var driverHealth = ComputahHealthSummary(ok: true, protocolVersion: 1, backend: "fixture-computah-driver", detail: "Ready")
    var practiceDocumentText: String = "Quarterly review notes:\n- Export final deck\n- Confirm Q4 milestones"
    var practiceMutationRevision: UInt64 = 1

    /// The overlay's picture for this frame. Not @Published: it changes every frame, and publishing it
    /// here made every view watching the controller (the whole composer) redraw at the frame rate.
    /// Overlays watch `frame` instead.
    public var renderSnapshot: OverlayRenderSnapshot { didSet { frame.snapshot = renderSnapshot } }

    public let frame: OverlayFrame

    /// True once the `computah` driver is connected and healthy.
    @Published public internal(set) var isLiveCapture = false

    /// Active task, physical takeover pause (mic unchanged), or full Stop (mic off, idle).
    @Published public internal(set) var haltState: ControllerHaltState = .active

    /// Active concurrent helper shards (published for the composer orb dots and per-helper × stop).
    @Published public internal(set) var activeHelpers: [HelperSummary] = []

    /// Interactive on-screen glass widgets (`show_widget`), observed by the floating widget panel manager.
    @Published public internal(set) var activeWidgets: [OverlayWidgetState] = []

    /// Serializes scarce physical resources (foreground focus, Tab confirms, same-window actions) across agents.
    public let confirmTurn = ConfirmTurn()

    /// Only a real pointing target or pen path should lift the cursor from the orb.
    @Published public internal(set) var cursorActionRevision: UInt64 = 0 {
        didSet { onOverlayActivity?() }
    }

    /// Wakes the overlay's display link whenever new ink, labels, cursor moves, or fades start.
    public var onOverlayActivity: (() -> Void)?

    /// True when the overlay stage has active motion/fades/queued strokes that need per-frame ticks.
    public func needsOverlayAnimation(at nowSec: Double = LiveClock.monotonicSeconds()) -> Bool {
        !drawQueue.isEmpty || overlayEngine.hasActiveAnimation(at: nowSec)
    }

    /// Returns the orb's current desktop CG center so helper shards flick off the orb.
    public var orbHomeCG: (() -> CGPoint?)?

    /// Where helper `index` of `count` rests from the orb's centre (points, y down), as the composer draws it.
    /// Unset, the marbles sit on the orb's shoulders.
    public var helperSlotOffset: ((_ index: Int, _ count: Int) -> CGVector)?

    /// Fired when the user chooses a native widget action.
    public var onWidgetInteraction: ((_ widgetID: String, _ payload: String) -> Void)?

    /// Injectable WebSocket transport factory for helper agents (used by tests).
    public var helperTransportFactory: (() -> LiveWebSocketTransport)?

    var helperRunners: [String: HelperSessionRunner] = [:]
    var helperRetireTasks: [String: Task<Void, Never>] = [:]
    var pageWatchers: [UInt32: PageWatcher] = [:]
    var nextHelperSeq = 1

    /// Window after a voice submission during which resumed speech (before any visible action)
    /// cancels the early turn and merges the continued words into one request.
    public static let voiceContinuationWindowNS: UInt64 = 1_500_000_000

    /// How long the pointer must stay on a different display before fading stale marks on the old display.
    public static let displaySwitchDwellNS: UInt64 = 500_000_000

    var lastVoiceSubmit: (text: String, submittedAtNS: UInt64, crop: DeicticCropAttachment?, hasVisibleAction: Bool)?
    var pendingVoiceContinuation: (text: String, crop: DeicticCropAttachment?)?
    var continuationFlushTask: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var activePointerDisplayRect: CGRect?
    var pendingDisplaySwitch: (rect: CGRect, enteredAtNS: UInt64)?

    // Practice window (offline rehearsal)
    public var targetWindowTitle: String = "Practice Studio"
    public var targetWindowBoundsCG: CGRect = CGRect(x: 160, y: 120, width: 960, height: 600)
    public var primaryDisplayHeight: CGFloat = 1080
    let practiceLeaseID = "lease-practice-1"
    var runtimeAPIKey: String?

    /// Optional OpenAI key kept separately so OpenAI voice transcription & pill polish stay available
    /// (and never receive another provider's API key) when Anthropic, Gemini, OpenRouter, or a local model is active.
    var openAIAPIKey: String?

    public var effectiveOpenAIAPIKey: String? { Self.openAIKey(for: preferences.model, runtime: runtimeAPIKey, openAI: openAIAPIKey) }

    /// Redacts known session credentials and standard API key patterns before copying diagnostics out of the app.
    public func scrubSecrets(_ text: String) -> String {
        SecretScrubber.scrub(text, knownSecrets: [runtimeAPIKey, openAIAPIKey].compactMap { $0 })
    }

    private static func openAIKey(for model: ModelConfiguration, runtime: String?, openAI: String?) -> String? {
        model.isLocalEndpoint ? nil : model.provider == .openAIResponses ? runtime : openAI
    }

    /// Injectable HTTP stream transport factory for helper agents on HTTP providers (used by tests).
    public var helperHTTPTransportFactory: (() -> LiveHTTPStreamTransport)?

    public let budget: LiveBudget?
    public internal(set) var computahClient: ComputahProcessClient?

    /// Fired whenever an action receipt is recorded (probes and tests).
    public var onActionReceipt: ((ComputahActionReceipt) -> Void)?

    /// The page an app's focused window shows, for tests; nil reads it through accessibility.
    public var pageState: (@Sendable (UInt32) -> PageState?)?
    /// A display region's luma grid, for tests; nil reads the warm capture stream.
    public var regionLuma: ((UInt32, CGRect) async -> [UInt8]?)?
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
    public internal(set) var shownDisplayID: UInt32?

    /// Confirmation prompt waiting for the user (nil when none waits).
    public internal(set) var activeConfirm: (id: String, anchorCG: CGPoint, label: String)?

    /// Radius in points around a confirm target where a physical click approves it.
    public var confirmClickApproveRadiusPts: CGFloat = 84.0

    /// Confirm countdown in milliseconds; timing out cancels. Long enough to notice the card and read it.
    public var defaultConfirmDurationMS: Int = 30_000
    var blinkWindowMS: Int = 1_200
    var blinkPollMS: Int = 80
    var panelWaitMS: Int = 900
    var panelPollMS: Int = 50
    var dialogDismissDelayMS: Int = 150
    var dialogRetryDelaysMS: [Int] = [0, 250, 600]
    var outcomeMotionCapMS: Double = 1_500.0
    var outcomeTimeScale: Double = 1.0
    var loadedStillSec: Double = LiveCompanionController.loadedStillSec
    var steerNoteDuration: Duration = .seconds(1.4)
    var continuationFlushDelay: Duration = .seconds(3)

    public var hasWaitingConfirm: Bool { activeConfirm != nil }

    /// The last task ended with Stop, Esc or the user taking over (not by finishing): nothing executes or goes to Terra
    /// until the next prompt.
    public var stoppedByUser: Bool { haltState != .active }

    var nextScreenFrameID: UInt64 = 10_000
    var cachedDisplays: [ComputahDisplayInfo] = []
    var cachedApps: [ComputahAppInfo] = []

    /// Leases by window id, reused across actions and dropped when an action on that window fails.
    var leases: [UInt64: ComputahStartResponse] = [:]

    private var inFlightTasks: [UUID: Task<Void, Never>] = [:]

    /// Strokes and labels waiting for the pen, played back to back.
    var drawQueue: [ActivePreviewCommand] = []

    /// Commands already drawn live while streaming; their final form replaces the preview in place.
    var previewedCommandIDs: Set<String> = []

    /// App actions, confirms, looks and waits run one at a time, in the order Terra issued them.
    var actionTail: Task<Void, Never>?
    /// Set while spoken words hold the work: until when, or `.max` after a bare "wait".
    var speechHoldUntilNS: UInt64?
    /// Counts spoken corrections; an action queued before the latest one is out of date.
    var speechCorrections = 0
    /// Actions waiting for a correction to be finished.
    var actionsHeldForSpeech = 0
    var labelBeforeHold: String?
    var labelBeforeNote: String?
    var steerNoteTask: Task<Void, Never>? { didSet { oldValue?.cancel() } }

    /// Bumped when a confirm is not approved, so actions queued behind it are refused.
    var confirmDenials = 0

    var screenReconfigObserver: NSObjectProtocol?

    var preload = Preload()

    /// Timing of the current turn, logged once its first action is done.
    public internal(set) var timeline = TurnTimeline()

    /// The last step whose result went back to the model, logged when its next tool call is complete.
    public internal(set) var pendingStep: StepTiming?

    /// When a reply holds several actions, only the last one's result carries a screenshot.
    public var screenshotLastActionOnly = true

    /// Actions refused because an earlier action in the same reply failed.
    var skippedCallIDs: Set<String> = []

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
        pillSummarizer.budget = budget
        self.currentPreferences = preferences
        self.coordinator = LiveSessionCoordinator(preferences: preferences)
        self.overlayEngine = OverlayStageEngine()
        self.capturePipeline = ScreenCapturePipeline(sharedApplicationID: preferences.sharedApplicationID, excludedApplicationIDs: preferences.excludedApplicationIDs)
        self.audioPipeline = AudioVoicePipeline()
        self.fixtureDriver = FixtureComputahDriver()
        self.cursorLog = CursorTrajectoryLog()
        self.deicticResolver = DeicticPointerResolver()
        self.activeDriver = fixtureDriver
        self.modelAdapter = modelAdapter ?? Self.makeAdapter(preferences, key: runtimeAPIKey, budget: budget, deltaIntervalMS: deltaIntervalMS)
        self.transcriber = transcriber ?? Self.makeTranscriber(
            preferences, key: Self.openAIKey(for: preferences.model, runtime: runtimeAPIKey, openAI: self.openAIAPIKey), budget: budget)
        self.renderSnapshot = overlayEngine.tick()
        self.frame = OverlayFrame(renderSnapshot)
        spentUSD = budget?.spentUSD ?? 0
        budget?.onChange = { [weak self] total in
            Task { @MainActor [weak self] in
                self?.spentUSD = total
                self?.checkSpendLimit()
            }
        }
        applySilencesAndCap()
        wireCallbacks()
        publishFreshFixtureObservation(signature: "practice-initial")
        wakeStateSink = wakeWordEngine.$state.sink { [weak self] in self?.wakeWordState = $0 }
        wakeWordEngine.onWakeTriggered = { [weak self] phrase in self?.wakeWordHeard(phrase) }
        syncWakeWord()
    }

    isolated deinit {
        if let obs = screenReconfigObserver {
            NotificationCenter.default.removeObserver(obs)
            screenReconfigObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
        preload.cancel()
        cancelAllInFlightTasks()
        actionTail?.cancel()
        actionTail = nil
        requestedDelay?.cancel()
        requestedDelay = nil
        briefIssue?.timer.cancel()
        briefIssue = nil
        aims.values.forEach { $0.cancel() }
        aims.removeAll()
        helperRetireTasks.values.forEach { $0.cancel() }
        helperRetireTasks.removeAll()
        helperRunners.values.forEach { $0.cancel() }
        helperRunners.removeAll()
        closingEar?.cancel()
        closingEar = nil
        earStopped?.cancel()
        earStopped = nil
        slowWatch = nil
        steerNoteTask = nil
        dialogTimeout = nil
        wakeRearmTask = nil
        lostReplyWatch = nil
        reconnectTask = nil
        takeoverResumeTask = nil
        cardReading = nil
        speechRewrite = nil
        pillSummaryTask = nil
        continuationFlushTask = nil
        dialogCheck = nil
        localQuitTask = nil
        driverRestartTask = nil
    }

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

    func voiceSessionChanged() {
        wakeRearmTask = nil
        if isVoiceSessionActive || replyID != nil { wakeWordEngine.setVoiceSessionActive(true); return }
        guard wakeRearmDelay > 0 else { wakeWordEngine.setVoiceSessionActive(false); return }
        let delay = wakeRearmDelay
        wakeRearmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.isVoiceSessionActive, self.replyID == nil else { return }
            self.wakeWordEngine.setVoiceSessionActive(false)
        }
    }

    /// The display under the user's pointer, so the UI can summon the composer there.
    public func preferredDisplayForComposerSummon() -> CGDirectDisplayID {
        let loc = NSEvent.mouseLocation
        if let id = ComputahDesktopContext.displayID(
            containingCGPoint: CoordinateTransform.currentMouseCG(fallbackPrimaryHeight: primaryDisplayHeight),
            displays: cachedDisplays
        ) {
            return id
        }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(loc) }) ?? NSScreen.main,
           let id = screen.displayID {
            return id
        }
        return CGMainDisplayID()
    }

    /// Work that Stop, a new task or a lost connection ends.
    @discardableResult
    func trackTask(_ body: @escaping @MainActor (LiveCompanionController) async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.inFlightTasks.removeValue(forKey: id) }
            if let self { await body(self) }
        }
        inFlightTasks[id] = task
        return task
    }

    var instantCallID: String?
    var localQuitTask: Task<Void, Never>?
    var observingQuit = false
    /// Driver exit recovery runs outside `inFlightTasks` so takeover, display changes, or new prompts
    /// cannot silently cancel recovery and leave the app permanently on `fixtureDriver`.
    var driverRestartTask: Task<Void, Never>? { didSet { oldValue?.cancel() } }

    func cancelAllInFlightTasks(displayChanged: Bool = false) {
        if displayChanged && waitingForDialog {
            refreshDialogWaitAfterDisplayChange()
        } else {
            clearDialogWait()
        }
        instantCallID = nil
        // After dispatch the only remaining work is checking the bound process for exit.
        if !displayChanged || !observingQuit {
            localQuitTask?.cancel()
            localQuitTask = nil
            observingQuit = false
        }
        pendingStep = nil
        aims.values.forEach { $0.cancel() }
        aims.removeAll()
        inFlightTasks.values.forEach { $0.cancel() }
        inFlightTasks.removeAll()
    }

    var isLive: Bool { isLiveCapture && computahClient != nil }

    /// The agent's work window while it sits on another Space. Terra then sees that window's own
    /// screenshot instead of the display, and its clicks become element actions in it.
    public internal(set) var offSpaceWorkWindow: ComputahWindowInfo?

    /// Cleared by `look(display)` so Terra sees the display it asked for; the next click sets it again.
    var followWorkWindow = true

    /// Optional process boundary for a live probe. Check the recipient even if focus or a lease was cached.
    public var allowsInputToPID: (UInt32) -> Bool = { _ in true }

    /// macOS's own answer for which window is on top at a global point (panels like the system search
    /// field included), and which app has keyboard focus. Set by the app; tests leave them nil.
    public var systemWindowAt: ((CGPoint) -> ComputahWindowInfo?)?
    var screenLayout = ScreenLayout.now
    /// The dropdown the model was last told to pick from by name; a second click on it opens it.
    var dropdownHint: String?
    var runMenu: @Sendable ([String], UInt32, _ reviewed: Bool, _ mayPress: @Sendable () -> Bool) -> MenuCommand.Outcome = {
        MenuCommand.run($0, pid: $1, reviewed: $2, mayPress: $3)
    }
    var bringForward: (UInt32) -> Void = { NSRunningApplication(processIdentifier: pid_t($0))?.activate() }
    var placeWindow: @MainActor (ComputahWindowInfo, WindowPlacement) async -> Bool = { await $1.apply(to: $0, area: WindowPlacement.area(around: $0.bounds.cgRect)) }
    /// Where macOS is asking the person for a permission or a password right now.
    public var systemPrompts: (() -> [CGRect])?

    /// The control an app has at a point, asked of the app itself.
    public var controlAt: (@Sendable (UInt32, CGPoint) -> ControlUnderPoint?)?
    /// The text field an app's keys go to.
    public var focusedField: (@Sendable (UInt32) -> ControlUnderPoint?)?
    /// The item of an open menu at a point.
    public var openMenuItem: (@Sendable (CGPoint) -> OpenMenuItem?)?
    /// Whether an app's keys go to an Open or Save panel.
    public var inFilePanel: (@Sendable (UInt32) -> Bool)?
    /// What Return, Space and Delete act on in an app.
    public var underKeys: (@Sendable (UInt32) -> ControlUnderPoint.UnderKeys)?
    public var systemFocusedPID: (() -> UInt32?)?
    public var systemFrontWindow: ((UInt32) -> ComputahWindowInfo?)?

    /// The last screenshot sent to the model, to tell whether the next one shows any change.
    var lastScreenGrid: LumaGrid?
    /// The latest input sent, and the screenshot it was aimed from.
    var lastInput: (frameID: UInt64, doneNS: UInt64)?
    /// When the first input planned on a screenshot went out, and what each later line of the same script aims at,
    /// read before then: the control as it was in the picture.
    var firstInput: (frameID: UInt64, startNS: UInt64)?
    /// The screenshot an app has been opened over since: what it shows can't be clicked any more.
    var coveredFrameID: UInt64?
    var aims: [String: Task<(control: ControlUnderPoint, readNS: UInt64)?, Never>] = [:]
    // Speech preloading can reuse the preceding frame after comparing the latest one.
    var reviewScenes: [ReviewScene] = []
    var reviewedControl: ReviewedControl?
    /// Where the menu command a card asks about would go.
    var reviewedMenu: (commandID: String, window: ComputahWindowInfo?, pid: UInt32)?
    /// Actions asked for and not done yet.
    var actionsAhead = 0
    /// The item of an open menu a card asks about.
    var reviewedItem: (frameID: UInt64, name: String)?
    var loopGuard = ActionLoopGuard()

    /// Reads and moves the real pointer (set by the app; tests inject fakes so nothing moves).
    public var currentPointer: (() -> CGPoint)?

    public var movePointer: ((CGPoint) -> Void)?

    /// Where typing goes in this task: the window last clicked or typed into.
    var keyboardTarget: ComputahWindowInfo? {
        didSet {
            guard keyboardTarget?.windowID != oldValue?.windowID else { return }
            windowBefore = keyboardTarget?.pid == oldValue?.pid ? oldValue : nil
            openedApp = nil
        }
    }
    /// An app `open` started that shows no window to work in. Its menus can still be used; keys have nowhere to go.
    var openedApp: UInt32?
    /// The app in front when the last task ended.
    var frontAtRest: UInt32?
    /// The window of the same app the agent worked in before this one, for when this one was a question it just answered.
    var windowBefore: ComputahWindowInfo?

    var keysFollowFocus = false
    var focusBeforeChord: UInt32?

    /// Nothing the last task worked in counts any more.
    func forgetWork() {
        keyboardTarget = nil
        openedApp = nil
        offSpaceWorkWindow = nil
        keysFollowFocus = false
        focusBeforeChord = nil
    }

    /// Short stable ids ("d1", "d2", ...) for drawings, so the agent can name exactly what to remove.
    var drawingAliases: [String: String] = [:]

    var nextDrawingAlias = 0

    /// Last observed snapshot per window. The driver keeps a ring of recent snapshots, so actions reuse
    /// this one and only re-observe when the driver calls it stale or the window moved.
    var windowSnapshots: [UInt64: Observation] = [:]
    /// Helper windows found in front of the real one, for actions aimed from this screenshot.
    var passedOver: (frameID: UInt64, windows: Set<UInt64>) = (0, [])

    /// Launches an app by name if needed (set by the app; tests inject a fake). Returns its pid.
    public var launchApp: ((String) async -> UInt32?)? {
        didSet { launchAppResult = nil }
    }
    /// Live host launcher returning typed failure reasons without global mutable state.
    var launchAppResult: ((String) async -> Result<UInt32, AppLaunch.LaunchFailure>)?

    /// Populated by the live Mac host only. Practice and tests cannot quit real apps.
    var quitTargets: () -> [NamedAppQuit] = { [] }

    func isCurrent(_ epoch: UInt64) -> Bool {
        !stoppedByUser && !Task.isCancelled && coordinator.stateEpoch == epoch
    }

    var replySpeech: ReplySpeech?
    var replyID: UUID?

    public func refreshPermissions() {
        permissions = PermissionSnapshot.currentReadOnly()
        wakeWordEngine.refresh()
    }

    public func checkComputahHealth(repoRoot: URL? = nil) async {
        if computahClient == nil, let binary = ComputahProcessClient.locateBinary(repoRoot: repoRoot) {
            let client = ComputahProcessClient(binaryURL: binary)
            let health = await client.health()
            client.terminate()
            if health.ok { return driverHealth = health }
        }
        driverHealth = await (computahClient ?? activeDriver).health()
    }

    /// The last screen seen, or the practice window when there is none yet.
    var anyObservation: Observation { coordinator.latestObservation ?? publishFreshFixtureObservation() }

    @discardableResult
    public func publishFreshFixtureObservation(signature: String? = nil, jpegData: Data? = nil) -> Observation {
        let sig = signature ?? "practice-\(practiceDocumentText.hashValue)-\(practiceMutationRevision)"
        let scale: CGFloat = 2
        let frame = capturePipeline.publishFixtureFrame(
            width: Int(targetWindowBoundsCG.width * scale), height: Int(targetWindowBoundsCG.height * scale), jpegData: jpegData)
        if jpegData != nil { invalidateLatestFrameCGImage() }
        let obs = Observation(
            frameID: frame.frameID,
            epoch: coordinator.stateEpoch,
            displayGeneration: coordinator.displayGeneration,
            windowID: 9001,
            windowTitle: targetWindowTitle,
            windowBoundsCG: targetWindowBoundsCG,
            transform: transform(of: targetWindowBoundsCG, imageSize: CGSize(width: frame.width, height: frame.height), on: CGMainDisplayID(), scale: scale),
            leaseID: practiceLeaseID,
            leaseGeneration: 1,
            snapshotID: "snap-\(frame.frameID)",
            contentID: UInt64(bitPattern: Int64("\(sig)#\(practiceMutationRevision)".hashValue))
        )
        coordinator.registerObservation(obs)
        return obs
    }

    public func mutatePracticeContentInPlace(note: String? = nil) {
        practiceMutationRevision += 1
        if let note { practiceDocumentText = note }
        _ = publishFreshFixtureObservation(signature: "mutated-in-place-\(practiceMutationRevision)")
        taskLabel = "Content changed"
        refreshUIState()
    }

    var requestedDelay: Task<Void, Never>?
    public var frontAppPID: () -> UInt32? = { NSWorkspace.shared.frontmostApplication?.pid }

    public func stepRenderClock(nowSec: Double = LiveClock.monotonicSeconds()) {
        renderSnapshot = overlayEngine.tick(nowSec: nowSec, reduceMotion: effectiveReduceMotion)
        drainDrawQueue()
    }

    func updatePhase() {
        let next: AgentPhase = !isSessionRunning || stoppedByUser ? .idle : (actionsRunning > 0 ? .acting : .thinking)
        if phase != next { phase = next }
    }

    public func refreshUIState() {
        updatePhase()
        pendingReview = coordinator.pendingReview.flatMap { $0.commandID == deferredReviewID ? nil : $0 }
        redrawOverlay()
        drainDrawQueue()
    }

    /// Draws the overlay's next frame now, between render-clock ticks.
    public func redrawOverlay() {
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        onOverlayActivity?()
    }

    public var effectiveReduceMotion: Bool {
        preferences.reduceMotionOverride
    }
}
