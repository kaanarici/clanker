import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class SettingsSharingTests: XCTestCase {
    private let safari = SharedApp(id: "com.apple.Safari", name: "Safari")
    private let notes = SharedApp(id: "com.apple.Notes", name: "Notes")
    private let notesFork = SharedApp(id: "org.example.notes", name: "Notes")

    func testWholeDisplayWithNoPendingChange() {
        let scope = SharingScope(current: nil, next: nil, startedWithFlag: false)
        XCTAssertNil(scope.pending)
        XCTAssertTrue(scope.now.contains("whole display"))
    }

    func testPickingAnAppOnlyChangesTheNextLaunch() {
        let scope = SharingScope(current: nil, next: safari, startedWithFlag: false)
        XCTAssertTrue(scope.now.contains("whole display"))
        XCTAssertEqual(scope.pending, "Next launch: only Safari. Quit and reopen Clanker to switch.")
        // This launch still sends the whole display; nothing may suggest otherwise before relaunch.
        XCTAssertFalse(scope.disclosure.contains("Safari"))
        XCTAssertFalse(scope.disclosure.contains("never clicks"))
    }

    func testFlagScopeStaysLockedAndNamesItsSource() {
        let scope = SharingScope(current: notes, next: nil, startedWithFlag: true)
        XCTAssertTrue(scope.now.contains("only Notes. Locked until you quit."))
        XCTAssertTrue(scope.now.contains("--share-app"))
        XCTAssertEqual(scope.pending, "Next launch: whole display. Quit and reopen Clanker to switch.")
        XCTAssertTrue(scope.disclosure.contains("never clicks or types"))
        XCTAssertTrue(scope.disclosure.contains("covered by other windows"))
    }

    func testSavedScopeMatchingThisLaunchHasNothingPending() {
        let scope = SharingScope(current: notes, next: notes, startedWithFlag: false)
        XCTAssertNil(scope.pending)
        XCTAssertFalse(scope.now.contains("--share-app"))
    }

    func testAppsWithTheSameNameAreComparedByBundleID() {
        let scope = SharingScope(current: notes, next: notesFork, startedWithFlag: false)
        XCTAssertTrue(scope.changesOnRelaunch)
        XCTAssertEqual(scope.pending, "Next launch: only Notes (org.example.notes). Quit and reopen Clanker to switch.")
        XCTAssertTrue(scope.now.contains("Notes (com.apple.Notes)"))
    }

    func testChoicesShowBundleIDsOnlyForDuplicateNames() {
        let names = SharedAppChoices.disambiguated([notesFork, safari, notes]).map(\.name)
        XCTAssertEqual(names, ["Notes (com.apple.Notes)", "Notes (org.example.notes)", "Safari"])
    }

    func testExclusionsOnTheWholeDisplay() {
        let scope = SharingScope(current: nil, next: nil, excludedNow: [safari], excludedNext: [safari, notes],
                                 startedWithFlag: false)
        XCTAssertEqual(scope.now, "Now: whole display except Safari. Guide only until you quit.")
        XCTAssertTrue(scope.disclosure.contains("Excluded apps"))
        XCTAssertEqual(scope.pending, "Next launch: whole display except Safari and Notes, guide only. "
                       + "Quit and reopen Clanker to switch.")
    }

    func testExclusionOrderIsNotAChange() {
        let scope = SharingScope(current: nil, next: nil, excludedNow: [safari, notes], excludedNext: [notes, safari],
                                 startedWithFlag: false)
        XCTAssertNil(scope.pending)
    }

    func testSharingOneAppIgnoresOtherExclusions() {
        let scope = SharingScope(current: notes, next: notes, excludedNow: [], excludedNext: [safari],
                                 startedWithFlag: false)
        XCTAssertNil(scope.conflict)
        XCTAssertNil(scope.pending)
    }

    func testSharedAndExcludedAppMustBeResolved() {
        let scope = SharingScope(current: nil, next: safari, excludedNow: [], excludedNext: [safari],
                                 startedWithFlag: false)
        XCTAssertEqual(scope.conflictNext, safari)
        XCTAssertNotNil(scope.conflict)
        XCTAssertNil(scope.pending, "A conflicting choice must not read as a ready next launch")
        XCTAssertFalse(scope.disclosure.contains("Safari"))
    }

    func testExcludingAnAppAlsoCoversItsHelpers() {
        let helper = SharedApp(id: "com.apple.Safari.WebContent", name: "Safari Web Content")
        let scope = SharingScope(current: nil, next: helper, excludedNow: [], excludedNext: [safari],
                                 startedWithFlag: false)
        XCTAssertEqual(scope.conflictNext, helper)
        XCTAssertEqual(scope.blockingParent, safari)
        XCTAssertTrue(scope.conflict?.contains("helpers") == true)
        let lookalike = SharedApp(id: "com.apple.SafariTechnologyPreview", name: "Safari Technology Preview")
        XCTAssertNil(SharingScope(current: nil, next: lookalike, excludedNext: [safari], startedWithFlag: false).conflictNext)
    }

    func testActiveConflictIsNeverDescribedAsShared() {
        let scope = SharingScope(current: safari, next: safari, excludedNow: [safari], excludedNext: [safari],
                                 startedWithFlag: false)
        XCTAssertEqual(scope.conflictNow, safari)
        XCTAssertFalse(scope.now.contains("only Safari"))
        XCTAssertFalse(scope.disclosure.contains("Only Safari"))
    }

    func testSpeechLanguagesKeepTheSavedIdentifier() {
        let choices = SpeechLanguages.choices(keeping: "xx-ZZ", available: ["en-US", "fr-FR"])
        XCTAssertTrue(choices.contains { $0.id == "xx-ZZ" })
        XCTAssertEqual(Set(choices.map(\.id)).count, choices.count)
    }

    func testSpeechLanguagesListEachLanguageOnce() {
        let choices = SpeechLanguages.choices(keeping: "en_US", available: ["en-US", "en-GB", "fr-FR"])
        XCTAssertEqual(choices.filter { $0.id.lowercased().replacingOccurrences(of: "_", with: "-") == "en-us" }.map(\.id),
                       ["en_US"])
        XCTAssertEqual(choices.count, 3)
    }

    @MainActor
    func testValidatorProbeURLsMaskingBugReportScrubbingAndSideDockDisplayPick() {
        XCTAssertEqual(
            APIKeyValidator.modelsProbeURL(for: .anthropic, endpointURL: "")?.absoluteString,
            "https://api.anthropic.com/v1/models?limit=1000"
        )
        XCTAssertEqual(
            APIKeyValidator.modelsProbeURL(for: .gemini, endpointURL: "")?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000"
        )
        XCTAssertEqual(
            APIKeyValidator.modelsProbeURL(for: .customCompatible, endpointURL: "HTTP://127.0.0.1:11434///")?.absoluteString,
            "HTTP://127.0.0.1:11434/v1/models"
        )
        // Short secrets must never expose nearly the whole secret.
        XCTAssertEqual(APIKeyValidator.masked("sk-1234"), "••••")
        XCTAssertEqual(APIKeyValidator.masked("sk-ant-1234"), "••••")
        XCTAssertEqual(APIKeyValidator.masked("pass1"), "••••")

        // BugReport scrubs secrets out of log excerpts before copying.
        let ctrl = LiveCompanionController()
        let report = BugReport.text(for: ctrl, log: "error: Bearer sk-secretkey9876543210abcdef failed")
        XCTAssertFalse(report.contains("sk-secretkey9876543210abcdef"))

        // Pointer over a side Dock (inside screen.frame, outside screen.visibleFrame) still picks that display.
        let d1 = (frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: CGRect(x: 0, y: 0, width: 1440, height: 875))
        let d2 = (frame: CGRect(x: 1440, y: 0, width: 1440, height: 900), visible: CGRect(x: 1520, y: 0, width: 1360, height: 875))
        let picked = AppDisplay.pick(composerFrame: nil, pointer: CGPoint(x: 1460, y: 400), screens: [d1, d2])
        XCTAssertEqual(picked, d2.visible)
    }
}
