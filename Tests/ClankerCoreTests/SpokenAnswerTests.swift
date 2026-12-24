import XCTest
@testable import ClankerCore

/// People answer a card in their own words. Clear ones count at once; only the person's voice can approve.
@MainActor
final class SpokenAnswerTests: XCTestCase {
    private func asking(_ body: (LiveCompanionController) async throws -> Void) async throws {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        defer { c.stopSession() }
        c.isSessionRunning = true
        let obs = c.publishFreshFixtureObservation()
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "close", op: .ready, kind: .hotkey,
            sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: "close")))
        let shown = await waitUntil { c.activeConfirm != nil }
        XCTAssertTrue(shown)
        try await body(c)
    }

    private func say(_ text: String, to c: LiveCompanionController, startedSecondsAgo: Double = 0) {
        let now = LiveClock.monotonicNanoseconds() - UInt64(startedSecondsAgo * 1e9)
        c.handleSpeechOnset(atMonotonicNS: now)
        c.handleFinalTranscript(TranscriptUtterance(itemID: UUID().uuidString, text: text, words: [], isFinal: true,
                                                    speechOnsetNS: now, completedNS: now))
    }

    func testEverydayWordsAnswerTheCard() async throws {
        for (words, outcome) in [("Oh yeah, I approve it.", ConfirmPromptState.Outcome.approved), ("Yeah, yeah, go ahead.", .approved),
                                 ("Yes please, do it", .approved), ("Okay, sounds good", .approved), ("No problem, go ahead", .approved),
                                 ("No no, don’t do that", .cancelled), ("Nah, not now", .cancelled)] {
            try await asking { c in
                say(words, to: c)
                XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, outcome, words)
                let settled = await waitUntil { c.pendingReview == nil }
                XCTAssertTrue(settled)
                await c.actionTail?.value
                XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, outcome == .approved ? 1 : 0, words)
            }
        }
    }

    func testWordsThatArentAClearYesNeverApproveOnTheirOwn() {
        for words in ["Yes, but change the title first", "Yeah, no", "Is that okay?", "Okay, delete it", "I approve of the weather", "Sure, if Sam agrees", "um"] {
            XCTAssertEqual(SpokenAnswer.read(words, card: "Send the draft to Sam"), .unclear, words)
        }
        XCTAssertEqual(SpokenAnswer.read("Yeah, send it", card: "Send the draft to Sam"), .yes)
        XCTAssertEqual(SpokenAnswer.read("Okay, don't send it", card: "Send the draft to Sam"), .unclear)
    }

    /// The small model reads the rest. Its yes doesn't count over a condition, and without a clear yes nothing is done.
    func testOtherWordsAreReadByTheSmallModelAndOnlyAClearYesActs() async throws {
        for (words, reading, acts) in [("Yeah that one works for me", SpokenAnswer.yes, true), ("Evet, gönder gitsin", .yes, true),
                                       ("Yes but change the title", .yes, false), ("I'd rather you left it", .no, false),
                                       ("What does it say", .unclear, false), ("Let's roll", nil, false)] as [(String, SpokenAnswer?, Bool)] {
            try await asking { c in
                c.readAnswerOverride = { _, _ in reading }
                say(words, to: c)
                let settled = await waitUntil { c.pendingReview == nil }
                XCTAssertTrue(settled, words)
                await c.actionTail?.value
                XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, acts ? 1 : 0, words)
            }
        }
    }

    func testMoreWordsBeforeTheReadingIsBackAreOneAnswer() async throws {
        try await asking { c in
            let heard = TestBox<[String]>([])
            c.readAnswerOverride = { said, _ in
                heard.mutate { $0.append(said) }
                try? await Task.sleep(for: .milliseconds(60))
                return said.contains("hang on") ? .no : .yes
            }
            say("Yeah that one works", to: c)
            say("hang on", to: c)
            let settled = await waitUntil { c.pendingReview == nil }
            XCTAssertTrue(settled)
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(heard.get().contains("Yeah that one works hang on"))
            XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, 0)
        }
    }

    func testAYesBegunBeforeTheCardWasUpDoesNotApproveIt() async throws {
        try await asking { c in
            say("Yeah, go ahead", to: c, startedSecondsAgo: 5)
            XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, .waiting)
            say("Yeah, go ahead", to: c)
            XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, .approved)
        }
    }
}
