import CoreGraphics
import Foundation
import XCTest
@testable import ComputahLiveCore

/// Label edits in place, styles, fills, key runs and the status title. No network.
final class DemoGapTests: XCTestCase {
    func testEditingALabelInPlaceRecordsWhatChangedForTheAnimation() {
        let engine = OverlayStageEngine()
        engine.upsertLabel(id: "l1", anchorCG: CGPoint(x: 100, y: 100), text: "Hello", nowSec: 1)
        var label = engine.tick(nowSec: 1).labels.first { $0.id == "l1" }
        XCTAssertEqual(label?.style, .light)
        XCTAssertNil(label?.restyledAtSec, "a new label has no previous look")

        engine.upsertLabel(id: "l1", anchorCG: CGPoint(x: 100, y: 100), text: "Hello", colorHex: "#FF3B30", fontSize: 40,
                           style: .dark, moveTo: CGPoint(x: 300, y: 200), nowSec: 2)
        label = engine.tick(nowSec: 2).labels.first { $0.id == "l1" }
        XCTAssertEqual(engine.tick(nowSec: 2).labels.filter { $0.id == "l1" }.count, 1, "the same label, not a second one")
        XCTAssertEqual(label?.colorHex, "#FF3B30")
        XCTAssertEqual(label?.fontSize, 40)
        XCTAssertEqual(label?.style, .dark)
        XCTAssertEqual(label?.anchorCG, CGPoint(x: 300, y: 200))
        XCTAssertEqual(label?.restyledAtSec, 2)
        XCTAssertEqual(label?.previousLook?.fontSize, 15)
        XCTAssertNil(label?.previousLook?.colorHex, "the old text colour was automatic")
        XCTAssertEqual(label?.previousLook?.anchorCG, CGPoint(x: 100, y: 100))

        // New text eases in too, from the look before it; style stays when not given.
        engine.upsertLabel(id: "l1", anchorCG: CGPoint(x: 100, y: 100), text: "Hello 1", colorHex: "#FF3B30", fontSize: 40, nowSec: 3)
        label = engine.tick(nowSec: 3).labels.first { $0.id == "l1" }
        XCTAssertEqual(label?.fullText, "Hello 1")
        XCTAssertEqual(label?.restyledAtSec, 3)
        XCTAssertEqual(label?.previousLook?.text, "Hello")
        XCTAssertEqual(label?.style, .dark, "style stays when not given")
    }

    @MainActor
    func testTheSpendCapSettingDrivesTheBudget() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cap-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(CompanionPreferences().spendCapUSD, 30)
        let budget = LiveBudget(capUSD: 999, fileURL: url)
        var prefs = CompanionPreferences()
        prefs.spendCapUSD = 0.0001
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, transcriber: OfflineStubTranscriber(), budget: budget)
        XCTAssertEqual(budget.capUSD, 0.0001)
        budget.record(usage: ["input_tokens": 1_000, "output_tokens": 0], model: "gpt-6.1-terra", tier: .default)
        XCTAssertFalse(budget.allowsMore)
        ctrl.preferences.spendCapUSD = 50
        XCTAssertEqual(budget.capUSD, 50)
        XCTAssertTrue(budget.allowsMore)
    }
}
