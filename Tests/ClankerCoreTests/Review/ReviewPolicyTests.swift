import XCTest
@testable import ClankerCore

/// Review policy: coordinator gating, optional wire schema, bound streamed actions, guarded shortcuts, and the 162-case review environment matrix.
final class ActionReviewPolicyTests: XCTestCase {
    private let session = LiveSessionCoordinator()
    private var stream = ToolCallStream()

    private func observe(_ title: String = "Notes", frame: UInt64 = 1) -> Observation {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let transform = CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900,
                                            targetBoundsCG: bounds, imagePixelSize: bounds.size)
        let obs = Observation(frameID: frame, epoch: 0, displayGeneration: 0, windowID: 42,
                              windowTitle: title, windowBoundsCG: bounds, transform: transform,
                              snapshotID: "frame-\(frame)", contentID: frame)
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
        session.steer()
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
        XCTAssertFalse(question.kind.actsInApps)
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

final class OptionalReviewWireTests: XCTestCase {
    func testActionReviewsHaveAnExplicitNoReviewValue() throws {
        for helpers in [false, true] {
            for name in ["click", "drag", "type", "key"] {
                let tool = try XCTUnwrap(TerraToolCatalog.toolSchemas(includeHelpers: helpers).first { $0["name"] as? String == name })
                let params = try XCTUnwrap(tool["parameters"] as? [String: Any])
                let props = try XCTUnwrap(params["properties"] as? [String: Any])
                let review = try XCTUnwrap(props["review"] as? [String: Any])
                XCTAssertEqual(review["type"] as? [String], ["string", "null"], name)
                XCTAssertFalse((params["required"] as? [String])?.contains("review") ?? false, name)
            }
        }
    }

    @MainActor
    func testFinalWireDecisionPreservesMeaningfulAndMalformedReviewsAndLocalGuards() throws {
        let c = LiveCompanionController()
        let obs = c.publishFreshFixtureObservation()
        let inputs: [(TerraToolName, [String: Any])] = [
            (.click, ["x": 0.25, "y": 0.6, "count": 2]), (.type, ["text": "notes"]),
            (.key, ["keys": "cmd+s"]), (.drag, ["x": 0.2, "y": 0.4, "to_x": 0.3, "to_y": 0.5]),
            (.key, ["keys": "cmd+w"]), (.key, ["keys": "cmd+delete"]), (.key, ["keys":"cmd+shift+d"])
        ]
        for (tool, args) in inputs {
            let guarded = ["cmd+w", "cmd+delete", "cmd+shift+d"].contains(args["keys"] as? String ?? "")
            for (value, requested) in [(nil, false), (NSNull(), false), ("", true), ("  ", true), (false, true), ("Share externally", true)] as [(Any?, Bool)] {
                let id = UUID().uuidString
                var stream = ToolCallStream()
                _ = stream.begin(itemID: id, callID: id, tool: tool, responseID: id, context: TurnContext(obs: obs))
                var request = args
                request["review"] = value
                let bytes = try JSONSerialization.data(withJSONObject: request)
                _ = stream.ingest(itemID: id, delta: String(decoding: bytes, as: UTF8.self))
                let final = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String:Any])
                let update = try XCTUnwrap(stream.finish(try XCTUnwrap(stream.take(id)), args: final).last)
                XCTAssertEqual(update.payload.requiresReview, requested, "\(request)")
                XCTAssertEqual(c.coordinator.shouldRequireActionReview(kind: update.kind, payload: update.payload), requested || guarded, "\(request)")
            }
        }
    }
}

@MainActor
final class BoundActionReviewTests: XCTestCase {
    func testOneReviewBindsToTheExactStreamedAction() async throws {
        for (tool, arguments) in [(TerraToolName.click, ["x": 0.41, "y": 0.23] as [String: Any]),
                                  (.type, ["text": "hello", "submit": true]),
                                  (.drag, ["x": 0.4, "y": 0.2, "to_x": 0.5, "to_y": 0.9]),
                                  (.key, ["keys": "cmd+return"])] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            let obs = c.publishFreshFixtureObservation()
            var stream = ToolCallStream()
            let ctx = TurnContext(rev: c.coordinator.steeringRevision, dispGen: c.coordinator.displayGeneration,
                                  ns: c.coordinator.connectionNamespace, obs: obs)
            let id = tool.rawValue
            var updates = stream.begin(itemID: "i", callID: id, tool: tool, responseID: "r", context: ctx)
            let args = arguments.merging(["review": "Send the draft to the team"]) { $1 }
            let wire = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
            updates += stream.ingest(itemID: "i", delta: wire)
            updates += stream.finish(try XCTUnwrap(stream.take("i")), args: args)
            for update in updates { c.handleIncomingUpdate(update) }
            XCTAssertNil(c.actionTail, id)
            guard let review = c.pendingReview else { XCTFail("Dispatched without reviewing \(id)"); continue }
            XCTAssertEqual(review.summary, "Send the draft to the team")
            XCTAssertEqual(review.commandID, id)
            for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(c.activeConfirm?.id, id)
            c.denyPendingReview(expected: review)
            c.approvePendingReview(expected: review)
            XCTAssertNil(c.pendingReview)
            XCTAssertNil(c.actionTail)
        }
    }
}

@MainActor
final class GuardedShortcutDetailTests: XCTestCase {
    private func present(_ keys: String, detail: String?) async throws -> LiveCompanionController {
        let c = LiveCompanionController()
        let obs = c.publishFreshFixtureObservation()
        let ctx = TurnContext(rev: c.coordinator.steeringRevision, dispGen: c.coordinator.displayGeneration,
                              ns: c.coordinator.connectionNamespace, obs: obs)
        var stream = ToolCallStream()
        var args = ["keys": keys]
        args["review"] = detail
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        let id = "keyboard"
        var updates = stream.begin(itemID: id, callID: id, tool: .key, responseID: "reply", context: ctx)
        updates += stream.ingest(itemID: id, delta: wire)
        updates += stream.finish(try XCTUnwrap(stream.take(id)), args: args)
        for update in updates { c.handleIncomingUpdate(update) }
        let visible = await waitUntil { c.activeConfirm != nil }
        XCTAssertTrue(visible)
        return c
    }

    func testGuardedKeyKeepsItsWarningAndTheActionDetailsOnEverySurface() async throws {
        for (keys, detail) in [
            ("shift+cmd+d", "Send three attachments to all 37 recipients including example@example.com"),
            ("cmd+delete", "Move 14 files from the shared project archive to Trash"),
            ("cmd+q", "Quit the document editor with two open windows")
        ] {
            let c = try await present(keys, detail: detail)
            defer { c.stopSession() }
            let review = try XCTUnwrap(c.pendingReview)
            let warning = try XCTUnwrap(LiveSessionCoordinator.guardedHotkeySummary(for: keys))
            XCTAssertTrue(review.summary.hasPrefix(warning))
            XCTAssertTrue(review.summary.hasSuffix(detail))
            XCTAssertEqual(c.activeConfirm?.label, review.summary)
            XCTAssertEqual(c.overlayEngine.confirmState(id: review.commandID)?.text, review.summary)
            c.denyPendingReview(expected: review)
            XCTAssertNil(c.coordinator.pendingReview)
            XCTAssertNil(c.actionTail)
        }
    }

    func testShortcutWithoutExtraInformationDoesNotRepeatItself() async throws {
        let warning = try XCTUnwrap(LiveSessionCoordinator.guardedHotkeySummary(for: "cmd+w"))
        for detail in [nil, "  ", warning] as [String?] {
            let c = try await present("cmd+w", detail: detail)
            defer { c.stopSession() }
            XCTAssertEqual(c.pendingReview?.summary, warning)
            XCTAssertNil(c.actionTail)
        }
    }
}

private struct ReviewBoard {
    enum Change: String, CaseIterable { case stable, reverse, popup, steer, reconnect, display, takeover, lock, redirect }
    enum Control: String, CaseIterable { case draft, send, discard, dismiss }
    let clock = TestBox<UInt64>(1_000_000_000)
    let session: LiveSessionCoordinator
    init(controls: [Control]) {
        self.controls = controls
        session = LiveSessionCoordinator(preferences: CompanionPreferences(), inputClock: { [clock] in clock.get() })
    }
    var controls: [Control]
    var effects: [Control] = []
    var frame: UInt64 = 0

    mutating func observe() -> Observation {
        frame += 1
        let rect = CGRect(x: -900, y: 60, width: 900, height: 540)
        let transform = CoordinateTransform(displayGeneration: session.displayGeneration, displayID: 2,
            primaryDisplayHeight: 1080, targetBoundsCG: rect, imagePixelSize: CGSize(width: 1800, height: 1080))
        let hash = controls.reduce(UInt64(0)) { $0 * 8 + UInt64(Control.allCases.firstIndex(of: $1)! + 1) }
        let obs = Observation(frameID: frame, epoch: session.stateEpoch, displayGeneration: session.displayGeneration,
            captureNTPMS: 1_000 + Int64(frame), windowID: 12, windowBoundsCG: rect, transform: transform,
            snapshotID: "board-\(frame)", contentID: hash)
        session.registerObservation(obs)
        return obs
    }

    func propose(_ control: Control, from obs: Observation) throws -> CommandUpdate {
        let column = try XCTUnwrap(controls.firstIndex(of: control))
        let p = CGPoint(x: (Double(column) + 0.5) / Double(controls.count), y: 0.5)
        return CommandUpdate(connectionNamespace: session.connectionNamespace, sequenceID: frame,
            commandID: "step-\(frame)", op: .ready, kind: .click, sourceFrameID: obs.frameID,
            steeringRevision: session.steeringRevision, displayGeneration: session.displayGeneration,
            payload: CommandPayload(points: [p], requiresReview: control != .draft))
    }

    mutating func change(_ change: Change) {
        switch change {
        case .stable: break
        case .reverse: controls.reverse()
        case .popup: controls = [.dismiss, .discard, .send]
        case .steer: session.steer()
        case .reconnect: session.beginNewConnectionNamespace()
        case .display: session.registerDisplayReconfiguration()
        case .takeover: session.physicalTakeover(reason: .physicalClick)
        case .lock:
            session.setScreenLockOrSecureInput(true)
            session.setScreenLockOrSecureInput(false)
        case .redirect:
            controls.reverse()
            session.steer()
            session.beginNewConnectionNamespace()
        }
    }

    mutating func apply(_ action: ValidatedActionProposal) throws {
        let point = try XCTUnwrap(action.targetPointCG)
        guard (-900..<0).contains(point.x), (60..<600).contains(point.y) else {
            return XCTFail("Input outside the board at \(point)")
        }
        effects.append(controls[Int((point.x + 900) / 900 * Double(controls.count))])
    }
}

final class ReviewEnvironmentTests: XCTestCase {
    func testOnlyCurrentApprovalsActAndTheNextTurnStillWorks() throws {
        var rows = [[String: Any]]()
        for first in [ReviewBoard.Control.send, .discard] {
            for change in ReviewBoard.Change.allCases {
                for decision in [ReviewDecision.approved, .approvedWithVoice, .denied] {
                    var board = ReviewBoard(controls: [first, .draft, first == .send ? .discard : .send])
                    for column in 0..<3 {
                        board.controls = [.draft, first == .send ? .discard : .send]
                        board.controls.insert(first, at: column)
                        board.effects.removeAll()
                        let trace = "\(first)[\(column)] → \(change) → \(decision)"
                        let source = board.observe()
                        let intent = try board.propose(first, from: source)
                        guard case .reviewRequired = board.session.ingest(intent, liveObservation: source) else {
                            return XCTFail("Expected review for \(trace)")
                        }
                        board.change(change)
                        let live = board.observe()
                        let start = DispatchTime.now().uptimeNanoseconds
                        let result = board.session.resolvePendingReview(decision: decision, liveObservation: live)
                        let elapsed = DispatchTime.now().uptimeNanoseconds - start
                        if case .success(let action) = result { try board.apply(action) }
                        let expected = decision != .denied && change == .stable ? [first] : []
                        XCTAssertEqual(board.effects, expected, trace)
                        XCTAssertNil(board.session.pendingReview, trace)
                        if case .success = board.session.resolvePendingReview(decision: .approved, liveObservation: live) {
                            XCTFail("Duplicate approval accepted for \(trace)")
                        }
                        if change == .takeover {
                            let early = board.observe()
                            let command = try board.propose(.draft, from: early)
                            guard case .rejected(_, .quietPeriodActive) = board.session.ingest(command, liveObservation: early) else {
                                return XCTFail("Input allowed immediately after takeover for \(trace)")
                            }
                            board.clock.mutate { $0 += 300_000_000 }
                        }
                        board.controls = [.discard, .send, .draft]
                        let fresh = board.observe()
                        let next = try board.propose(.draft, from: fresh)
                        guard case .actionReady(let action) = board.session.ingest(next, liveObservation: fresh) else {
                            return XCTFail("Recovery blocked for \(trace)")
                        }
                        try board.apply(action)
                        XCTAssertEqual(board.effects, expected + [.draft], trace)
                        rows.append(["action": first.rawValue, "column": column, "change": change.rawValue,
                                     "decision": decision.rawValue, "effects": board.effects.map(\.rawValue),
                                     "resolutionNS": elapsed])
                    }
                }
            }
        }
        XCTAssertEqual(rows.count, 162)
        if let path = ProcessInfo.processInfo.environment["COMPUTAH_REVIEW_TRACE"] {
            let data = try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
