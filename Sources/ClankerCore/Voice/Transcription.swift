import AppKit
import Foundation

public protocol StreamingTranscriber: AnyObject, Sendable {
    var backend: TranscriptionBackendKind { get }
    func setHandlers(
        onDelta: (@Sendable (TranscriptUtterance) -> Void)?,
        onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    )
    func start() async throws
    func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async
    func commitTurn(endedAtMonotonicNS: UInt64) async
    func stop() async
}

public struct TranscriptUtterance: Equatable, Codable, Sendable {
    public let itemID: String
    public let text: String
    public let words: [TimedWord]
    public let isFinal: Bool
    public let speechOnsetNS: UInt64
    public let completedNS: UInt64
    /// Recognition failed or returned only a preview. An empty successful final means silence.
    public var recognitionIncomplete: Bool = false
}

public struct TimedWord: Equatable, Codable, Sendable {
    public let word: String
    public let startMonotonicNS: UInt64
    public let endMonotonicNS: UInt64

    public init(word: String, startMonotonicNS: UInt64, endMonotonicNS: UInt64) {
        self.word = word
        self.startMonotonicNS = startMonotonicNS
        self.endMonotonicNS = max(startMonotonicNS, endMonotonicNS)
    }
}

/// What helps a transcriber hear right: the languages someone speaks, and names that sound like other words.
public struct SpeechContext: Sendable {
    public var languages: [String]
    public var keywords: [String]
    public var prompt = "Short spoken requests to a Mac assistant called Clanker about apps, files, windows and web pages."

    /// The chosen voice language, then the Mac's other languages; and the names of permitted open apps.
    public static func current(
        locale: String,
        sharedApplicationID: String? = nil,
        excludedApplicationIDs: [String] = []
    ) -> SpeechContext {
        let languages = ([locale] + Locale.preferredLanguages).compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map { (bundleID: $0.bundleIdentifier, name: $0.localizedName, path: $0.executableURL?.path) }
        return build(languages: languages, apps: apps, sharedApplicationID: sharedApplicationID, excludedApplicationIDs: excludedApplicationIDs)
    }

    static func build(
        languages: [String],
        apps: [(bundleID: String?, name: String?, path: String?)],
        sharedApplicationID: String? = nil,
        excludedApplicationIDs: [String] = []
    ) -> SpeechContext {
        let shared = sharedApplicationID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let excluded = Set(excludedApplicationIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let allowedNames: [String] = apps.compactMap { app in
            guard !SystemOverlayKeyboard.isBlockedIdentity(bundleID: app.bundleID, processName: app.name, executablePath: app.path) else {
                return nil
            }
            let bid = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let shared, !shared.isEmpty {
                guard bid == shared else { return nil }
            }
            if let bid, excluded.contains(bid) { return nil }
            return app.name
        }
        var seenLang = Set<String>()
        var seenKw = Set<String>(["Clanker"])
        let dedupedApps = allowedNames.filter { !$0.isEmpty && seenKw.insert($0).inserted }
        return SpeechContext(
            languages: Array(languages.filter { seenLang.insert($0).inserted }.prefix(3)),
            keywords: Array((["Clanker"] + dedupedApps).prefix(30))
        )
    }
}

public final class OfflineStubTranscriber: StreamingTranscriber, @unchecked Sendable {
    public let backend: TranscriptionBackendKind = .offlineStub

    public init() {}

    public func setHandlers(
        onDelta: (@Sendable (TranscriptUtterance) -> Void)?,
        onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    ) {}

    public func start() async throws {}
    public func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async {}
    public func commitTurn(endedAtMonotonicNS: UInt64) async {}
    public func stop() async {}
}
