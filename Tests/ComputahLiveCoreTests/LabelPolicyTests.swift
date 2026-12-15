import Foundation
import XCTest
@testable import ComputahLiveCore

/// Labels answer and ask; they never narrate. Style belongs to labels and fill to shapes.
final class LabelPolicyTests: XCTestCase {
    func testLabelsAreForAnswersAndAsksNotNarration() {
        let text = OpenAIResponsesWebSocketAdapter.instructions
        XCTAssertTrue(text.contains("Never narrate progress"))
        XCTAssertTrue(text.contains("never put one behind a label"))
        XCTAssertFalse(text.contains("Labels are how you talk"))
        XCTAssertFalse(text.contains("for panels and dots"))
    }

    func testStyleIsForLabelsAndFillForShapes() {
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: MockLiveWebSocketTransport())
        let updates = TestBox<[CommandUpdate]>([])
        adapter.setUpdateHandler { u in updates.mutate { $0.append(u) } }
        adapter.playReply("r", [("i1", "ink", ["strokes": [
            ["shape": "rect", "points": [[0.1, 0.1], [0.2, 0.2]], "style": "dark", "fill": "#000000"],
            ["shape": "label", "points": [[0.3, 0.3]], "text": "Hi", "style": "dark", "fill": "#000000"],
        ]])])
        let strokes = updates.get().filter { $0.commandID.hasPrefix("i1/") }
        XCTAssertEqual(strokes.count, 2)
        XCTAssertNil(strokes[0].payload.labelStyle, "style is ignored on shapes")
        XCTAssertEqual(strokes[0].payload.fillHex, "#000000")
        XCTAssertEqual(strokes[1].payload.labelStyle, .dark)
        XCTAssertNil(strokes[1].payload.fillHex, "fill is ignored on labels")
        let schema = OpenAIResponsesWebSocketAdapter.toolSchemas.first { ($0["name"] as? String) == "ink" }
        XCTAssertTrue("\(schema ?? [:])".contains("white pill"))
    }
}
