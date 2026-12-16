import XCTest
@testable import ComputahLiveCore

/// The board knows what an input would do. The coordinator receives only observations.
/// No real mouse, windows, model, timers or wall-clock sleeps.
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
            snapshotID: "board-\(frame)", regionRevision: 1, targetRegionHash: hash)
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
        case .steer: _ = session.steer(instruction: "Keep it as a draft")
        case .reconnect: session.beginNewConnectionNamespace()
        case .display: session.registerDisplayReconfiguration()
        case .takeover: _ = session.physicalTakeover(reason: .physicalClick)
        case .lock:
            session.setScreenLockOrSecureInput(true, reason: .screenLocked)
            session.setScreenLockOrSecureInput(false, reason: .screenLocked)
        case .redirect:
            controls.reverse()
            _ = session.steer(instruction: "Cancel and start over")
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
                    // Keep the coordinator alive across successive reviews and fresh drafts.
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
