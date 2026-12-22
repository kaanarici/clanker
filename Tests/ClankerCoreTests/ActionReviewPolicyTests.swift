import XCTest
@testable import ClankerCore

/// Stop at the coordinator. A proposal for the confirm tool is a question, never an input receipt.
final class ActionReviewPolicyTests: XCTestCase {
    private let session = LiveSessionCoordinator()
    private var stream = ToolCallStream()

    private func observe(_ title: String = "Notes", frame: UInt64 = 1) -> Observation {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let transform = CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900,
                                            targetBoundsCG: bounds, imagePixelSize: bounds.size)
        let obs = Observation(frameID: frame, epoch: 0, displayGeneration: 0, windowID: 42,
                              windowTitle: title, windowBoundsCG: bounds, transform: transform,
                              snapshotID: "frame-\(frame)", regionRevision: 1, targetRegionHash: frame)
        session.registerObservation(obs)
        return obs
    }

    private func ingest(_ tool: TerraToolName, _ args: [String: Any], on obs: Observation) throws -> CommandIngestionOutcome {
        let id = UUID().uuidString
        let context = TurnContext(rev: session.steeringRevision, obs: obs)
        for update in stream.begin(itemID: id, callID: id, tool: tool, responseID: id, context: context) {
            guard case .previewUpdated = session.ingest(update) else { XCTFail("Unexpected preview outcome"); break }
        }
        let call = try XCTUnwrap(stream.take(id))
        let ready = try XCTUnwrap(stream.finish(call, args: args).last)
        return session.ingest(ready)
    }

    @MainActor
    func testDirectNamedQuitAndProviderShortcutAreDifferentDecisions() async throws {
        let app = NamedAppQuit(name: "Spotify", pid: 42, request: { XCTFail("No desktop input"); return false }, exited: { false })
        let instruction = "close Spotify"
        XCTAssertEqual(NamedAppQuit.match(instruction, running: { [app] })?.pid, app.pid)
        XCTAssertNil(NamedAppQuit.match(instruction, running: { [app, app] }))
        _ = session.steer(instruction: instruction)
        XCTAssertTrue(session.allowsNamedAppQuit)
        XCTAssertNil(session.pendingReview)
        guard case .reviewRequired = try ingest(.key, ["keys": "cmd+q"], on: observe("Spotify")) else {
            return XCTFail("The instruction cannot authorize a provider shortcut")
        }
        XCTAssertFalse(session.allowsNamedAppQuit)
    }

    func testOpenAndPlainTypingNeedNoReview() throws {
        guard case .actionReady(let open) = try ingest(.open, ["app": "Safari"], on: observe()) else {
            return XCTFail("Expected an open proposal")
        }
        XCTAssertEqual(open.kind, .openApp)
        XCTAssertEqual(open.payload.text, "Safari")
        XCTAssertNil(open.approvedByReview)
        let notes = observe("Notes", frame: 2)
        for text in ["hello", "delete, send and publish"] {
            guard case .actionReady(let type) = try ingest(.type, ["text": text, "x": 0.5, "y": 0.5], on: notes) else {
                return XCTFail("Expected a typing proposal")
            }
            XCTAssertEqual(type.kind, .text)
            XCTAssertEqual(type.payload.text, text)
            XCTAssertFalse(type.payload.submitAfterTyping)
            XCTAssertEqual(type.sourceObservation, notes)
            XCTAssertNil(type.approvedByReview)
        }
        XCTAssertNil(session.pendingReview)
    }

    func testOrdinaryActionsStillCheckTheTargetAndGuideOnly() throws {
        let old = observe()
        let current = observe(frame: 2)
        guard case .rejected(_, .targetMovedOrContentChanged) = try ingest(.type, ["text": "hello"], on: old) else {
            return XCTFail("Typing followed a changed target")
        }
        var prefs = session.preferences
        prefs.guideOnly = true
        session.updatePreferences(prefs)
        XCTAssertFalse(session.allowsNamedAppQuit)
        guard case .rejected(_, .readOnlyModeActive) = try ingest(.open, ["app": "Safari"], on: current) else {
            return XCTFail("Open ignored guide-only mode")
        }
    }

    func testConfirmationQuestionCannotAuthorizeFollowingAction() throws {
        let obs = observe()
        guard case .actionReady(let question) = try ingest(.confirm, ["label": "Send?"], on: obs) else {
            return XCTFail("Expected the separate confirmation tool")
        }
        XCTAssertEqual(question.kind, .confirm)
        XCTAssertFalse(question.kind.injectsOSInput)
        XCTAssertNil(question.approvedByReview)
        guard case .reviewRequired = try ingest(.key, ["keys": "cmd+shift+d"], on: obs) else {
            return XCTFail("The send shortcut needs its own decision")
        }
        let changed = observe(frame: 2)
        XCTAssertEqual(session.resolvePendingReview(decision: .approved, liveObservation: changed), .failure(.targetMovedOrContentChanged))
        XCTAssertEqual(session.resolvePendingReview(decision: .approved, liveObservation: obs), .failure(.cancelled))
    }

    func testGuardedDriverSpellingsRequireOneReviewPerCall() throws {
        let obs = observe()
        for chord in ["cmd+q", "left,super_l+q", "win+w", "command\t+q", "down,cmd+\tw", "shift_r+super_r+d", "alt_l+cmd+esc", "cmd+delete"] {
            guard case .reviewRequired(let review) = try ingest(.key, ["keys": chord], on: obs) else {
                XCTFail("Expected a review for \(chord)")
                continue
            }
            let proposal = try session.resolvePendingReview(decision: .approved).get()
            XCTAssertEqual(proposal.commandID, review.commandID)
            XCTAssertEqual(proposal.payload.hotkeyChord, chord)
            XCTAssertEqual(proposal.approvedByReview, .approved)
            XCTAssertEqual(session.resolvePendingReview(decision: .approved), .failure(.cancelled))
        }
    }

    func testRiskyControlLabelsAndExplicitReviewRemainGuarded() throws {
        let obs = observe()
        for (i, payload) in [CommandPayload(targetLabel: "Delete draft"), CommandPayload(targetLabel: "Send"),
                             CommandPayload(targetLabel: "Buy now"), CommandPayload(requiresReview: true)].enumerated() {
            let update = CommandUpdate(sequenceID: UInt64(i + 1), commandID: "click-\(i)", op: .ready, kind: .click,
                                       sourceFrameID: obs.frameID, payload: payload)
            guard case .reviewRequired = session.ingest(update) else { return XCTFail("Missing review \(i)") }
            XCTAssertEqual(session.resolvePendingReview(decision: .denied), .failure(.cancelled))
        }
    }
}
