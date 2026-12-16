import XCTest
@testable import ComputahLiveUI

final class AppRecognitionTests: XCTestCase {
    private let names = ["Safari", "Figma", "Notes", "Google Chrome", "Chrome", "Word", "Microsoft Word", "Screenshot"]
    private let words: Set<String> = ["safari", "notes", "word", "chrome", "screenshot"]

    private func found(_ s: String) -> [String] {
        AppNames.matches(in: s.split(separator: " ").map(String.init), names: names, isWord: words.contains).map(\.name)
    }

    func testMadeUpNamesMatchInAnyCaseAndWordsNeedACapital() {
        XCTAssertEqual(found("open the figma file"), ["Figma"])
        XCTAssertEqual(found("open safari and Safari"), ["Safari"])
    }

    func testGenericUtilitiesNeverCount() {
        XCTAssertEqual(found("take a Screenshot of this"), [])
    }

    func testEverydayWordsNeedACapitalAwayFromTheSentenceStart() {
        XCTAssertEqual(found("take notes in Notes"), ["Notes"])
        XCTAssertEqual(found("Notes are great"), [])
        XCTAssertEqual(found("say a word in Word."), ["Word"])
    }

    func testLongestNameWinsAndPunctuationIsIgnored() {
        XCTAssertEqual(found("switch to Google Chrome, then Chrome"), ["Google Chrome", "Chrome"])
        let m = AppNames.matches(in: ["in", "Google", "Chrome,"], names: names, isWord: words.contains)
        XCTAssertEqual(m.first?.words, 1..<3)
    }

    func testSpokenAliasesDropTheVendor() {
        XCTAssertEqual(AppNames.spoken("Microsoft Excel"), ["Microsoft Excel", "Excel"])
        XCTAssertEqual(AppNames.spoken("Safari"), ["Safari"])
    }
}
