import XCTest
@testable import ClankerCore

@MainActor
private final class RecordedVoice: ReplySpeech {
    var spoken: [String] = []
    var completions: [@MainActor () -> Void] = []
    var stopped = 0
    func speak(_ text: String, language: String, finished: @escaping @MainActor () -> Void) {
        spoken.append("\(language) \(text)")
        completions.append(finished)
    }
    func stop() { stopped += 1 }
}

private final class UnavailableSpeech: StreamingTranscriber {
    let backend: TranscriptionBackendKind = .appleOnDevice
    let reason: AppleOnDeviceTranscriber.StartError
    init(_ reason: AppleOnDeviceTranscriber.StartError) { self.reason = reason }
    func setHandlers(onDelta: (@Sendable (TranscriptUtterance) -> Void)?,
                     onFinal: (@Sendable (TranscriptUtterance) -> Void)?) {}
    func start() async throws { throw reason }
    func stop() async {}
    func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async {}
    func commitTurn(endedAtMonotonicNS: UInt64) async {}
}

final class ReplyAndSharingTests: XCTestCase {
    @MainActor func testFailedVoiceSwitchStopsListeningAndOffersTheRightRecovery() async {
        for failure in [AppleOnDeviceTranscriber.StartError.permission, .language] {
            let c = LiveCompanionController(transcriber: OfflineStubTranscriber())
            c.voiceState = .listening
            c.setTranscriber(UnavailableSpeech(failure))
            let stopped = await waitUntil { c.voiceState == .unavailable }
            XCTAssertTrue(stopped)
            XCTAssertEqual(c.issue?.kind, .speechUnavailable)
            XCTAssertEqual(c.issue?.actions, failure == .permission ? [.openSpeechSettings] : [])
            XCTAssertFalse(c.isCompactVoiceMode)
            c.stopSession()
        }
    }

    @MainActor func testLaunchOverridesCannotRelaxOrOverwriteSavedScope() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{}".utf8).write(to: url)
        var old = try XCTUnwrap(PreferencesStore.load(from: url))
        XCTAssertFalse(old.speakReplies)
        XCTAssertNil(old.preferredSharedApplicationID)
        XCTAssertEqual(old.speechLocaleIdentifier, "en-US")
        old.model = .preferredTerraFast
        old.speakReplies = true
        old.speechLocaleIdentifier = "tr-TR"
        old.preferredSharedApplicationID = "org.example.Shared"
        old.preferredExcludedApplicationIDs = ["org.example.Private"]
        PreferencesStore.save(old, to: url)
        let args = ["app", "--exclude-app", "org.example.Else", "--share-app", "org.example.Private"]
        XCTAssertNil(AppLaunch.unknownOption(args))
        for invalid in [
            ["app", "--exclude-app", "--voice"], ["app", "--share-app"], ["app", "--share-app", "a.b", "--share-app", "c.d"],
            ["app", "--share-app", "--read-only"], ["app", "--share-app", " "], ["app", "--voice", "--share-app", "com.test"],
            ["app", "--voice", "--read-only"], ["app", "--api-key-file", "--practice"], ["app", "-NSFoo", "--voice"]
        ] {
            XCTAssertNotNil(AppLaunch.unknownOption(invalid), "\(invalid)")
        }
        XCTAssertTrue(AppLaunch.parsePreferences(["app", "--voice", "--read-only"], hasKey: true).readOnlyGuidanceOnly)
        XCTAssertTrue(AppLaunch.parsePreferences(["app", "--preset", "--read-only"], hasKey: true, devFlags: true).readOnlyGuidanceOnly)
        XCTAssertNil(AppLaunch.parsePreferences(["app", "--share-app", "--read-only"], hasKey: true).sharedApplicationID)
        let launch = AppLaunch.parsePreferences(args, hasKey: true, saved: PreferencesStore.load(from: url))
        let c = LiveCompanionController(preferences: launch)
        XCTAssertEqual(c.capturePipeline.sharedApplicationID, "org.example.Private")
        XCTAssertTrue(c.capturePipeline.excludes("org.example.Private"))
        XCTAssertTrue(c.capturePipeline.excludes("org.example.Private.Helper"))
        XCTAssertFalse(c.capturePipeline.excludes("org.example.Private2"))
        XCTAssertTrue(c.capturePipeline.excludes("org.example.Else"))
        XCTAssertEqual((c.transcriber as? AppleOnDeviceTranscriber)?.localeIdentifier, "tr-TR")
        c.preferencesFile = url
        c.preferences.guideOnly = false
        c.preferences.speechLocaleIdentifier = "es-ES"
        XCTAssertEqual((c.transcriber as? AppleOnDeviceTranscriber)?.localeIdentifier, "es-ES")
        XCTAssertTrue(c.preferences.guideOnly)
        let relaunched = AppLaunch.parsePreferences(["app"], hasKey: true, saved: PreferencesStore.load(from: url))
        XCTAssertEqual(relaunched.sharedApplicationID, "org.example.Shared")
        XCTAssertEqual(relaunched.excludedApplicationIDs, ["org.example.Private"])
        XCTAssertTrue(relaunched.speakReplies)
        XCTAssertEqual(relaunched.speechLocaleIdentifier, "es-ES")
        XCTAssertEqual(relaunched.transcriptionBackend, .appleOnDevice)
        c.preferences = CompanionPreferences()
        XCTAssertTrue(c.preferences.guideOnly)
        XCTAssertEqual(c.preferences.sharedApplicationID, launch.sharedApplicationID)
        XCTAssertEqual(c.preferences.excludedApplicationIDs, launch.excludedApplicationIDs)
    }

    @MainActor func testSpokenRepliesSuppressEchoAndStopEvenWithLateCompletion() {
        let c = LiveCompanionController(transcriber: OfflineStubTranscriber())
        let voice = RecordedVoice()
        c.replySpeech = voice
        c.speakReply("silent")
        XCTAssertTrue(voice.spoken.isEmpty)
        c.preferences.speakReplies = true
        let samples = [Float](repeating: 0.4, count: 480)
        func silent() -> Bool { c.audioPipeline.ingestFloatSamples(samples).pcm16Data.allSatisfy { $0 == 0 } }
        XCTAssertFalse(silent())
        c.speakReply("first")
        c.speakReply("second")
        XCTAssertEqual(voice.spoken, ["en-US first", "en-US second"])
        guard voice.completions.count == 2 else { return XCTFail("Missing speech completion") }
        voice.completions[0]()
        XCTAssertTrue(silent())
        voice.completions[1]()
        XCTAssertFalse(silent())
        c.speakReply("third")
        c.preferences.speakReplies = false
        XCTAssertFalse(silent())
        c.preferences.speakReplies = true
        c.speakReply("fourth")
        c.stopSession()
        XCTAssertFalse(silent())
        XCTAssertEqual(voice.stopped, 3)
    }

    @MainActor func testTextOnlyHTTPAnswerIsSeenAndReadExactlyOnce() async throws {
        let http = MockLiveHTTPStreamTransport()
        http.enqueueJSON(["choices": [["message": ["role":"assistant", "content":"The blue row costs $42."]]]])
        var model = ModelConfiguration.defaultLocalCompatible
        model.modelID = "fixture"
        model.allowNetworkTransmission = true
        let adapter = HTTPStreamingModelAdapter(configuration: model, transport: http)
        let c = LiveCompanionController(modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        let voice = RecordedVoice()
        c.replySpeech = voice
        c.preferences.speakReplies = true
        let receipts = c.receipts()
        c.submitOrSteerPrompt("Which price?")
        let done = await waitUntil { !c.isSessionRunning && http.recordedRequests.count == 1 }
        XCTAssertTrue(done)
        XCTAssertEqual(c.overlayEngine.label(id: "assistant-reply")?.fullText, "The blue row costs $42.")
        XCTAssertEqual(voice.spoken, ["en-US The blue row costs $42."])
        XCTAssertTrue(receipts.get().isEmpty)
        c.stopSession()
    }
}
