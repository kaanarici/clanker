import AppKit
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
        XCTAssertEqual(APIKeyValidator.masked("sk-12345678"), "••••")
        XCTAssertEqual(APIKeyValidator.masked("sk-123456789012"), "sk-…9012")
        XCTAssertEqual(APIKeyValidator.masked("sk-ant-12345678"), "••••")
        XCTAssertEqual(APIKeyValidator.masked("pass1"), "••••")

        // BugReport scrubs both known custom runtime secrets and pattern keys, plus modelID.
        var prefs = CompanionPreferences()
        prefs.model.modelID = "custom-opaque-key-99999"
        let ctrl = LiveCompanionController(preferences: prefs, runtimeAPIKey: "custom-opaque-key-99999")
        let report = BugReport.text(for: ctrl, log: "error: Bearer sk-secretkey9876543210abcdef custom-opaque-key-99999 failed")
        XCTAssertFalse(report.contains("sk-secretkey9876543210abcdef"))
        XCTAssertFalse(report.contains("custom-opaque-key-99999"))

        // BugReport.readLogTail drops any chopped partial first line after a >64 KB mid-file seek
        // so a split secret prefix at the seek boundary can never bypass SecretScrubber.
        let bigLog = FileManager.default.temporaryDirectory.appendingPathComponent("clanker-biglog-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: bigLog) }
        let prefix = String(repeating: "pad\n", count: 256) + "sk-choppedsecret1234567890abcdef\n"
        // 13,100 * 5 + 18 = 65,518 bytes after the secret line -> 65,536-byte seek lands mid-secret.
        let tailBody = String(repeating: "line\n", count: 13_100) + "final intact line\n"
        try? (prefix + tailBody).write(to: bigLog, atomically: true, encoding: .utf8)
        let tail = BugReport.readLogTail(from: bigLog)
        XCTAssertTrue(tail.hasPrefix("line\n"))
        XCTAssertTrue(tail.contains("final intact line"))
        XCTAssertFalse(tail.contains("1234567890abcdef"))

        // MaskedFrostEffectView builds a 1x bitmap mask with the cutout in top-left coordinates and clamps negative cornerRadius.
        let frostView = MaskedFrostEffectView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        frostView.update(holes: [(rect: CGRect(x: 20, y: 10, width: 60, height: 20), radius: -5)], opacity: 1.0)
        if let rep = frostView.maskImage?.representations.first as? NSBitmapImageRep {
            XCTAssertEqual(rep.pixelsWide, 200)
            XCTAssertEqual(rep.pixelsHigh, 100)
            // Inside hole (x=50, y=20 from top) must be transparent; below hole (x=50, y=80 from top) must be opaque.
            XCTAssertEqual(rep.colorAt(x: 50, y: 20)?.alphaComponent ?? 1, 0, accuracy: 0.05)
            XCTAssertEqual(rep.colorAt(x: 50, y: 80)?.alphaComponent ?? 0, 1, accuracy: 0.05)
        } else {
            XCTFail("expected 1x NSBitmapImageRep mask")
        }

        // Pointer over a side Dock (inside screen.frame, outside screen.visibleFrame) still picks that display.
        let d1 = (frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: CGRect(x: 0, y: 0, width: 1440, height: 875))
        let d2 = (frame: CGRect(x: 1440, y: 0, width: 1440, height: 900), visible: CGRect(x: 1520, y: 0, width: 1360, height: 875))
        let picked = AppDisplay.pick(composerFrame: nil, pointer: CGPoint(x: 1460, y: 400), screens: [d1, d2])
        XCTAssertEqual(picked, d2.visible)
    }
}
