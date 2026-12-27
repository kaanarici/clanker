import AppKit
import AVFoundation
import Foundation
import Speech

/// Hears its name on this Mac; nothing leaves it. A cheap sound gate keeps the recognizer asleep in silence and
/// replays the start of the word once sound arrives.
///
/// Listens for the wake word only while enabled, permitted, unlocked, awake and not already in a voice
/// session. On a match it closes its microphone tap and wipes its audio before telling anyone, so the
/// voice pipeline never shares the microphone with it.
@MainActor
public final class WakeWordEngine: ObservableObject {
    @Published public private(set) var state: WakeWordState = .off

    public var onWakeTriggered: ((String) -> Void)?
    /// A reason the engine can't listen (permissions, no on-device speech), or nil.
    public var permissionProblem: () -> String? = WakeWordEngine.systemPermissionProblem
    public var now: () -> Date = Date.init

    public var backend: WakeWordSpeechBackend {
        get { path.backend }
        set { path.backend = newValue; wireBackend() }
    }
    public var source: AudioSource {
        didSet { oldValue.stop(); wireSource(); reconcile() }
    }

    private let path: WakeWordListenPath
    private var matcher = WakeWordMatcher()
    private var enabled = false
    private var sensitivity: WakeWordSensitivity = .balanced
    private var voiceActive = false
    private var screenLocked = false
    private var sleeping = false
    private var observing = false
    private var distributedObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    /// A device that just changed, or a Mac that just woke, may refuse the microphone at first.
    static let defaultRetryDelays: [Duration] = [.milliseconds(100), .milliseconds(400), .seconds(1), .seconds(2), .seconds(5)]
    var retryDelays: [Duration] = WakeWordEngine.defaultRetryDelays
    private var retry: Task<Void, Never>?

    public init(backend: WakeWordSpeechBackend = AppleOnDeviceWakeRecognizer(),
                source: AudioSource = Microphone()) {
        self.path = WakeWordListenPath(backend: backend)
        self.source = source
        wireBackend()
        wireSource()
    }

    isolated deinit {
        retry?.cancel()
        stopListening()
        let distributed = DistributedNotificationCenter.default()
        for token in distributedObservers { distributed.removeObserver(token) }
        let workspace = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers { workspace.removeObserver(token) }
    }

    public var wakeWords: [String] { matcher.phrases }
    /// Audio the gate holds right now; zero whenever the engine isn't armed.
    public var bufferedSampleCount: Int { path.bufferedSampleCount }

    public func configure(enabled: Bool, wakeWords: [String], sensitivity: WakeWordSensitivity) {
        self.enabled = enabled
        self.sensitivity = sensitivity
        matcher.setPhrases(wakeWords)
        if enabled { observeSystem() }
        reconcile()
    }

    public func setVoiceSessionActive(_ active: Bool) { voiceActive = active; reconcile() }
    public func setScreenLocked(_ locked: Bool) { screenLocked = locked; reconcile() }
    public func setSleeping(_ asleep: Bool) { sleeping = asleep; reconcile() }
    /// Re-checks permissions, e.g. after the person grants them.
    public func refresh() { reconcile() }

    /// The input device changed: drop what was buffered and reopen the tap on the new device.
    public func audioConfigurationChanged() {
        guard source.isRunning || enabled else { return }
        if source.isRunning { stopListening() }
        reconcile()
    }

    /// Feeds microphone audio; safe from any thread.
    public nonisolated func ingest(_ samples: [Float]) { path.ingest(samples) }

    /// Asks for microphone and speech access the first time the person turns the wake word on.
    public func requestPermissionsIfNeeded() {
        let done: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                done()
                if SFSpeechRecognizer.authorizationStatus() == .notDetermined { SFSpeechRecognizer.requestAuthorization { _ in done() } }
            }
        } else if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { _ in done() }
        }
    }

    public nonisolated static func systemPermissionProblem() -> String? {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              SFSpeechRecognizer.authorizationStatus() == .authorized
        else { return "Needs Mic & Speech permission" }
        guard SFSpeechRecognizer(locale: Locale(identifier: "en-US"))?.supportsOnDeviceRecognition == true
        else { return "On-device speech isn't available on this Mac" }
        return nil
    }

    func heard(_ transcript: String) {
        guard state == .armed, let found = matcher.consider(transcript, at: now()) else { return }
        voiceActive = true
        reconcile()
        onWakeTriggered?(found)
    }

    private func reconcile(attempt: Int = 0) {
        retry?.cancel()
        retry = nil
        let next: WakeWordState
        if !enabled { next = .off }
        else if screenLocked || sleeping { next = .suspendedLocked }
        else if voiceActive { next = .suspendedForSession }
        else if let problem = permissionProblem() { next = .unavailable(problem) }
        else { next = .armed }

        guard next == .armed else { stopListening(); setState(next); return }
        path.configure(sampleRate: source.sampleRate, sensitivity: sensitivity, contextual: matcher.phrases)
        if !source.isRunning {
            path.reset(live: true)
            do {
                try source.start()
            } catch {
                stopListening()
                setState(.unavailable("Microphone isn't available"))
                guard attempt < retryDelays.count else { return }
                let delay = retryDelays[attempt]
                retry = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    self?.reconcile(attempt: attempt + 1)
                }
                return
            }
        }
        setState(next)
    }

    private func setState(_ next: WakeWordState) {
        if next != state { state = next }
    }

    private func stopListening() {
        if source.isRunning { source.stop() }
        path.reset(live: false)
    }

    private func wireBackend() {
        path.backend.onTranscript = { [weak self] text in
            Self.onMain { self?.heard(text) }
        }
    }

    private func wireSource() {
        source.onSamples = { [path] samples in path.ingest(samples) }
        source.onConfigurationChange = { [weak self] in
            Self.onMain { self?.audioConfigurationChanged() }
        }
    }

    private nonisolated static func onMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }

    private func observeSystem() {
        guard !observing else { return }
        observing = true
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(
            distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setScreenLocked(true) }
            }
        )
        distributedObservers.append(
            distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setScreenLocked(false) }
            }
        )
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSleeping(true) }
            }
        )
        workspaceObservers.append(
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSleeping(false) }
            }
        )
    }
}

public enum WakeWordState: Equatable, Sendable {
    case off
    case armed
    case suspendedForSession
    case suspendedLocked
    case unavailable(String)

    /// A short status line for Settings.
    public var caption: String {
        switch self {
        case .off: return "Off"
        case .armed: return "Armed"
        case .suspendedForSession: return "Paused while talking"
        case .suspendedLocked: return "Paused while the screen is locked"
        case .unavailable(let reason): return reason
        }
    }
}

public extension Notification.Name {
    /// Posted on the main thread when the wake word is heard; `userInfo["phrase"]` holds what matched.
    static let wakeWordSummonVoice = Notification.Name("ComputahLive.wakeWordSummonVoice")
}

/// Audio-thread half of the engine: gate then recognizer, under one lock.
final class WakeWordListenPath: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var gate = WakeWordGate()
    private var live = false
    private var contextual: [String] = []
    private var speech: WakeWordSpeechBackend

    init(backend: WakeWordSpeechBackend) { speech = backend }

    var backend: WakeWordSpeechBackend {
        get { lock.withLock { speech } }
        set { lock.withLock { speech.cancel(); speech = newValue } }
    }

    var bufferedSampleCount: Int { lock.withLock { gate.bufferedSampleCount } }

    func configure(sampleRate: Double, sensitivity: WakeWordSensitivity, contextual: [String]) {
        lock.withLock {
            let normalized = WakeWordGate.normalizedSampleRate(sampleRate)
            if gate.sampleRate != normalized { gate = WakeWordGate(sampleRate: normalized, sensitivity: sensitivity) }
            gate.sensitivity = sensitivity
            self.contextual = contextual
        }
    }

    /// Wipes buffered audio and drops any recognition in flight.
    func reset(live: Bool) {
        lock.withLock {
            self.live = live
            gate.reset()
            speech.cancel()
        }
    }

    func ingest(_ samples: [Float]) {
        lock.withLock {
            guard live else { return }
            for out in gate.processSegments(samples) {
                guard live else { break }
                if out.onset { speech.begin(contextualStrings: contextual) }
                if live, !out.samples.isEmpty { speech.append(out.samples, sampleRate: gate.sampleRate) }
                if live, out.ended { speech.end() }
            }
        }
    }
}
