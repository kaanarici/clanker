import Speech
import XCTest
@testable import ClankerCore

final class FastSpeechTests: XCTestCase {
    func testLocalCommandRecognition() {
        let english = AppleOnDeviceTranscriber.recognitionRequest(for: Locale(identifier: "en-US"))
        XCTAssertTrue(english.requiresOnDeviceRecognition)
        XCTAssertTrue(english.shouldReportPartialResults)
        XCTAssertTrue(english.contextualStrings.contains { $0.contains("window") && $0.hasSuffix("and then") })
        XCTAssertTrue(english.contextualStrings.contains("no wait"))

        let turkish = AppleOnDeviceTranscriber.recognitionRequest(for: Locale(identifier: "tr-TR"))
        XCTAssertTrue(turkish.requiresOnDeviceRecognition)
        XCTAssertTrue(turkish.contextualStrings.isEmpty)
    }
}
