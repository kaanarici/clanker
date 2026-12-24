import CoreGraphics
import Foundation

public struct CompanionPreferences: Equatable, Codable, Sendable {
    private static let currentVoiceBackendMigrationVersion = 1

    public var model: ModelConfiguration = .defaultOfflineRehearsal
    public var transcriptionBackend: TranscriptionBackendKind = .appleOnDevice {
        didSet { voiceBackendMigrationVersion = Self.currentVoiceBackendMigrationVersion }
    }
    /// Persisted one-time migration marker: pre-migration files omit this key (`0` via defaults),
    /// upgrading legacy OpenAI `appleOnDevice` setups once to `gptLiveTranscribe` without overriding
    /// an explicit later choice to use on-device transcription.
    public var voiceBackendMigrationVersion: Int = 0
    public var cursorSpeed: CursorSpeedPreset = .balanced
    public var cursorTreatment: CursorTreatment = .live
    public var showLatencyHUD: Bool = false
    public var reduceMotionOverride: Bool = false
    public var pointerQuietPeriodMS: Int = 250
    public var keyboardQuietPeriodMS: Int = 350
    public var clickQuietPeriodMS: Int = 200
    public var rasterSmoothing: CGFloat = 0.42
    public var rasterSpeedMultiplier: CGFloat = 1.0
    public var voiceCuesEnabled: Bool = true
    /// The command-line override lasts one launch. Only the user's setting persists.
    public var readOnlyGuidanceOnly: Bool = false
    public internal(set) var sharedApplicationID: String?
    /// The preference store merges only keys present in encoded defaults.
    private var sharingBundleID = ""
    public var preferredSharedApplicationID: String? {
        get { sharingBundleID.isEmpty ? nil : sharingBundleID }
        set { sharingBundleID = newValue ?? "" }
    }
    public var preferredExcludedApplicationIDs: [String] = []
    public internal(set) var excludedApplicationIDs: [String] = []
    public var speakReplies = false
    public var speechLocaleIdentifier = "en-US"
    public var guideOnlyEnabled = false
    public var useOfflinePractice = false
    public var compatibleServerIsKeyless = false
    public var guideOnly: Bool {
        get { sharedApplicationID != nil || !excludedApplicationIDs.isEmpty || readOnlyGuidanceOnly || guideOnlyEnabled }
        set { guideOnlyEnabled = newValue }
    }
    /// When enabled, the main task can request foreground control for actions.
    public var preferForegroundControl: Bool = true
    /// `.transcribe`: GPT-Live-Transcribe turns speech into words for Terra. `.native`: the realtime
    /// model hears the mic itself and acts with the same tools.
    public var voiceMode: VoiceMode = .transcribe
    /// Live model spending stops at this total, in US dollars.
    public var spendCapUSD: Double = 30
    /// Silence that ends a spoken turn.
    public var endOfSpeechSilenceMS: Int = VoiceActivityMeter.defaultEndSilenceMS
    /// Longer silence used while the live transcript ends mid-phrase ("open the", "and").
    public var endOfSpeechHoldMS: Int = VoiceActivityMeter.defaultHoldSilenceMS
    /// Optional parallel helper agents (off by default; enable in Settings).
    public var enableHelpers: Bool = false
    /// Listen for a spoken wake word on this Mac (off until the person turns it on).
    public var wakeWordEnabled: Bool = false
    public var wakeWords: [String] = ["computer"]
    public var wakeWordSensitivity: WakeWordSensitivity = .balanced
    /// Include user-authored per-app instructions when that app is active or visible on screen.
    public var appNotesEnabled: Bool = true

    public init() {}

    /// Once, for files saved before live transcription was the default.
    mutating func migrateVoiceBackend() {
        guard voiceBackendMigrationVersion < Self.currentVoiceBackendMigrationVersion else { return }
        if model.provider == .openAIResponses, !useOfflinePractice, transcriptionBackend == .appleOnDevice {
            transcriptionBackend = .gptLiveTranscribe
        }
        voiceBackendMigrationVersion = Self.currentVoiceBackendMigrationVersion
    }
}

public enum CursorSpeedPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case deliberate
    case balanced
    case fast

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deliberate: return "Deliberate"
        case .balanced: return "Balanced"
        case .fast: return "Fast"
        }
    }

    /// Reference speed in desktop points/sec calibrated at 600 desktop points (logarithmic curve).
    public var calibratedPointsPerSecond: Double {
        switch self {
        case .deliberate: return 650.0
        case .balanced: return 1350.0
        case .fast: return 10_000.0
        }
    }
}

public enum CursorTreatment: String, Codable, Sendable, CaseIterable, Identifiable {
    case live
    case cua
    case black
    case clickEffects
    case system

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .live: return "Live Pointer"
        case .cua: return "Minimal Triangle"
        case .black: return "Classic Dark"
        case .clickEffects: return "Click Rings Only"
        case .system: return "System Cursor (Takeover)"
        }
    }

    public var description: String {
        switch self {
        case .system:
            return "Takes over the macOS pointer while acting. Move your mouse anytime to reclaim it."
        default:
            return "Keeps your physical pointer parked while the companion cursor points and draws."
        }
    }
}

public enum TranscriptionBackendKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case appleOnDevice
    case gptLiveTranscribe
    case offlineStub

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleOnDevice: return "Apple On-Device"
        case .gptLiveTranscribe: return "gpt-live-transcribe (WebSocket)"
        case .offlineStub: return "Offline Test Stub"
        }
    }
}

public enum VoiceMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case transcribe
    case native

    public var id: String { rawValue }
}

/// `.room` filters low rumble and needs a louder voice, for desks with fans or AC.
public enum WakeWordSensitivity: String, Codable, Sendable, CaseIterable, Identifiable {
    case balanced
    case room

    public var id: String { rawValue }
    public var displayName: String { self == .room ? "Room" : "Balanced" }
}
