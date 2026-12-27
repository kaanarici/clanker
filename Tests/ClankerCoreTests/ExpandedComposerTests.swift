import Foundation
import XCTest
@testable import ClankerUI

final class ExpandedComposerTests: XCTestCase {
    func testActiveMentionReadsQueryUpToCaret() {
        XCTAssertEqual(Mentions.active(in: "Open @Key", caret: 9), MentionQuery(range: NSRange(location: 5, length: 4), query: "Key"))
        XCTAssertEqual(Mentions.active(in: "@", caret: 1), MentionQuery(range: NSRange(location: 0, length: 1), query: ""))
        XCTAssertEqual(Mentions.active(in: "@Keynote", caret: 3)?.query, "Ke")
        XCTAssertEqual(Mentions.active(in: "line\n(@sa", caret: 9)?.query, "sa")
    }

    func testNoMentionInEmailsOrAfterASpace() {
        XCTAssertNil(Mentions.active(in: "mail me@home", caret: 12))
        XCTAssertNil(Mentions.active(in: "@Key now", caret: 8))
        XCTAssertNil(Mentions.active(in: "plain text", caret: 10))
    }

    func testInsertingAMentionAddsOneSpace() {
        let atEnd = Mentions.insert("Keynote", into: "Open @Ke", replacing: NSRange(location: 5, length: 3))
        XCTAssertEqual(atEnd.applied(to: "Open @Ke"), "Open @Keynote ")
        XCTAssertEqual(atEnd.selection.location, 14)

        let mid = Mentions.insert("Final Cut Pro", into: "Open @fc and cut", replacing: NSRange(location: 5, length: 3))
        XCTAssertEqual(mid.applied(to: "Open @fc and cut"), "Open @Final Cut Pro and cut")
        XCTAssertEqual(mid.selection.location, 20, "caret steps past the space that was already there")

        let beforeComma = Mentions.insert("Keynote", into: "Check @Ke, please", replacing: NSRange(location: 6, length: 3))
        XCTAssertEqual(beforeComma.applied(to: "Check @Ke, please"), "Check @Keynote , please")
        XCTAssertEqual(beforeComma.selection.location, 15, "punctuation is not a space; caret stays before comma")
    }

    func testFuzzyMatchFindsWordStarts() {
        XCTAssertEqual(FuzzyMatch.match("fcp", in: "Final Cut Pro")?.positions, [0, 6, 10])
        XCTAssertNil(FuzzyMatch.match("xyz", in: "Keynote"))
        XCTAssertNil(FuzzyMatch.match("pk", in: "Keynote"), "letters must come in order")
        XCTAssertNil(FuzzyMatch.match("ke", in: "Stickies"), "scattered letters are not a match")
        XCTAssertEqual(FuzzyMatch.match("note", in: "Keynote")?.positions, [3, 4, 5, 6])
    }

    func testFilterRanksPrefixFirstAndDropsMisses() {
        let apps = ["Keynote", "Numbers", "Notes", "Xcode"].map { MentionApp(name: $0) }
        XCTAssertEqual(MentionCatalog.filter(apps, query: "no").map(\.name), ["Notes", "Keynote"])
        XCTAssertEqual(MentionCatalog.filter(apps, query: "NUM").map(\.name), ["Numbers"])
    }

    func testRunningAppsWinTies() {
        let apps = [MentionApp(name: "Mail"), MentionApp(name: "Maps", isRunning: true)]
        XCTAssertEqual(MentionCatalog.filter(apps, query: "ma").map(\.name), ["Maps", "Mail"])
    }

    func testCatalogListsRunningFirstWithoutDuplicates() {
        let merged = MentionCatalog.merge(
            running: [MentionApp(name: "Xcode", isRunning: true), MentionApp(name: "Safari", isRunning: true)],
            installed: [MentionApp(name: "Notes"), MentionApp(name: "Safari"), MentionApp(name: "Calendar")]
        )
        XCTAssertEqual(merged.map(\.name), ["Safari", "Xcode", "Calendar", "Notes"])
        XCTAssertTrue(merged[0].isRunning)
        XCTAssertEqual(MentionCatalog.filter(merged, query: ""), merged)
    }

    func testMarkdownSpans() {
        let text = "## Plan\n- ship **it** and *soon*\n`**not bold**` see [docs](https://x.y) @Final Cut Pro, me@mail"
        let spans = MarkdownStyler.spans(in: text, mentions: ["Final Cut Pro", "Final"])
        let ns = text as NSString
        func texts(_ kind: MarkdownSpan.Kind) -> [String] { spans.filter { $0.kind == kind }.map { ns.substring(with: $0.range) } }
        XCTAssertEqual(texts(.heading(2)), ["## Plan"])
        XCTAssertEqual(texts(.listMarker), ["-"])
        XCTAssertEqual(texts(.bold), ["**it**"])
        XCTAssertEqual(texts(.italic), ["*soon*"])
        XCTAssertEqual(texts(.code), ["`**not bold**`"])
        XCTAssertEqual(texts(.link), ["docs"])
        XCTAssertEqual(texts(.mention("Final Cut Pro")), ["@Final Cut Pro"], "longest name wins; emails are not mentions")
        XCTAssertTrue(texts(.mention("Final")).isEmpty)
    }

    func testAppsNamedWithoutAnAtAreFoundButTheTextIsUntouched() {
        let text = "Notes first. Open Safari, then @Keynote and the Notes app (Google Chrome)."
        let spans = MarkdownStyler.spans(in: text, mentions: ["Keynote"], apps: ["Safari", "Keynote", "Notes", "Google Chrome"])
        let ns = text as NSString
        let apps = spans.compactMap { span -> String? in
            guard case .app(let name) = span.kind else { return nil }
            XCTAssertEqual(ns.substring(with: span.range), name, "the range is just the name, without punctuation")
            return name
        }
        XCTAssertEqual(apps, ["Safari", "Notes", "Google Chrome"], "an everyday word starting a sentence is not an app; a mention is not counted twice")
        XCTAssertTrue(spans.contains { $0.kind == .mention("Keynote") })
    }

    func testCodeHidesAppNames() {
        XCTAssertFalse(MarkdownStyler.spans(in: "`open Safari`", apps: ["Safari"]).contains { if case .app = $0.kind { true } else { false } })
    }

    func testBlankLinesBetweenParagraphsAreMarkedButNotInsideCode() {
        let text = "# Title\n\nBody\n  \n```\n\n```"
        let ns = text as NSString
        let blanks = MarkdownStyler.spans(in: text).filter { $0.kind == .blankLine }.map { ns.substring(with: $0.range) }
        XCTAssertEqual(blanks, ["\n", "  \n"], "each blank line takes its newline with it; the one inside the fence is code")
    }

    func testFencedCodeIsLeftAlone() {
        let text = "```\n**x** @Notes\n```"
        let spans = MarkdownStyler.spans(in: text, mentions: ["Notes"])
        XCTAssertEqual(spans.filter { $0.kind == .codeBlock }.count, 1)
        XCTAssertFalse(spans.contains { $0.kind == .bold || $0.kind == .mention("Notes") })
    }

    func testNewlineContinuesAndEndsLists() {
        func run(_ text: String) -> (String, Int) {
            let edit = MarkdownEdit.newline(in: text, at: (text as NSString).length)
            return (edit.applied(to: text), edit.selection.location)
        }
        XCTAssertEqual(run("- milk").0, "- milk\n- ")
        XCTAssertEqual(run("  3. eggs").0, "  3. eggs\n  4. ")
        XCTAssertEqual(run("plain").0, "plain\n")
        let ended = run("- milk\n- ")
        XCTAssertEqual(ended.0, "- milk\n")
        XCTAssertEqual(ended.1, 7)
    }

    func testWrapTogglesAndPrefixToggles() {
        let bold = MarkdownEdit.wrap("make it", NSRange(location: 5, length: 2), open: "**", close: "**")
        let wrapped = bold.applied(to: "make it")
        XCTAssertEqual(wrapped, "make **it**")
        XCTAssertEqual(MarkdownEdit.wrap(wrapped, bold.selection, open: "**", close: "**").applied(to: wrapped), "make it")

        let listed = MarkdownEdit.toggleLinePrefix("a\nb", NSRange(location: 0, length: 3), "- ")
        let listedText = listed.applied(to: "a\nb")
        XCTAssertEqual(listedText, "- a\n- b")
        XCTAssertLessThanOrEqual(NSMaxRange(listed.selection), (listedText as NSString).length)

        let unlisted = MarkdownEdit.toggleLinePrefix("- a\n- b", NSRange(location: 0, length: 7), "- ")
        let unlistedText = unlisted.applied(to: "- a\n- b")
        XCTAssertEqual(unlistedText, "a\nb")
        XCTAssertLessThanOrEqual(NSMaxRange(unlisted.selection), (unlistedText as NSString).length,
                                 "unprefixing 2+ lines must never leave caret past end of string")
    }

    @MainActor
    func testExpandedComposerHoverZoneCoversCloseButton() {
        let panelFrame = CGRect(x: 100, y: 200, width: ComposerPanelController.panelSize.width, height: ComposerPanelController.panelSize.height)
        let zone = ComposerPanelController.hoverZone(panelFrame: panelFrame, contentWidth: ExpandedComposerView.size.width)
        let closeButtonPoint = CGPoint(x: panelFrame.midX - ExpandedComposerView.size.width / 2 + 4, y: panelFrame.maxY - 24)
        XCTAssertTrue(zone.contains(closeButtonPoint), "expanded composer top-left close button must stay inside hoverZone")
    }

    func testAppNamesRecognitionAndSpokenAliases() {
        let names = ["Safari", "Figma", "Notes", "Google Chrome", "Chrome", "Word", "Microsoft Word", "Screenshot"]
        let words: Set<String> = ["safari", "notes", "word", "chrome", "screenshot"]
        func found(_ s: String) -> [String] {
            AppNames.matches(in: s.split(separator: " ").map(String.init), names: names, isWord: words.contains).map(\.name)
        }
        XCTAssertEqual(found("open the figma file"), ["Figma"])
        XCTAssertEqual(found("open safari and Safari"), ["Safari"])
        XCTAssertEqual(found("take a Screenshot of this"), [])
        XCTAssertEqual(found("take notes in Notes"), ["Notes"])
        XCTAssertEqual(found("Notes are great"), [])
        XCTAssertEqual(found("say a word in Word."), ["Word"])
        XCTAssertEqual(found("switch to Google Chrome, then Chrome"), ["Google Chrome", "Chrome"])
        XCTAssertEqual(AppNames.matches(in: ["in", "Google", "Chrome,"], names: names, isWord: words.contains).first?.words, 1..<3)
        XCTAssertEqual(AppNames.spoken("Microsoft Excel"), ["Microsoft Excel", "Excel"])
        XCTAssertEqual(AppNames.spoken("Safari"), ["Safari"])
    }
}
