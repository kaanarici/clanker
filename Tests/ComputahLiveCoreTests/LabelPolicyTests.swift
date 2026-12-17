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

    /// Fill and style mean something on every shape: a pill colour or a dash on a line.
    func testFillAndStyleReachEveryShape() {
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: MockLiveWebSocketTransport())
        let updates = TestBox<[CommandUpdate]>([])
        adapter.setUpdateHandler { u in updates.mutate { $0.append(u) } }
        adapter.playReply("r", [("i1", "ink", ["strokes": [
            ["shape": "rect", "points": [[0.1, 0.1], [0.2, 0.2]], "style": "dashed", "fill": "#000000"],
            ["shape": "label", "points": [[0.3, 0.3]], "text": "Hi", "style": "dark", "fill": "#000000"],
        ]])])
        let strokes = updates.get().filter { $0.commandID.hasPrefix("i1/") }
        XCTAssertEqual(strokes.count, 2)
        XCTAssertEqual(strokes[0].payload.inkStyle?.dash, .dashed)
        XCTAssertEqual(strokes[0].payload.fillHex, "#000000")
        XCTAssertEqual(strokes[1].payload.labelStyle, .dark)
        XCTAssertEqual(strokes[1].payload.fillHex, "#000000", "a label's fill is its pill colour")
        let schema = "\(OpenAIResponsesWebSocketAdapter.toolSchemas.first { ($0["name"] as? String) == "ink" } ?? [:])"
        for property in ["color", "fill", "opacity", "width", "style", "size", "font", "weight", "radius"] {
            XCTAssertTrue(schema.contains("\"\(property)\""), property)
        }
    }
}
