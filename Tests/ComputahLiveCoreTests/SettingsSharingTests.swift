import XCTest
@testable import ComputahLiveUI

final class SettingsSharingTests: XCTestCase {
    func testWholeDisplayWithNoPendingChange() {
        let scope = SharingScope(current: nil, next: nil, startedWithFlag: false)
        XCTAssertFalse(scope.isLocked)
        XCTAssertNil(scope.pending)
        XCTAssertTrue(scope.now.contains("whole display"))
    }

    func testPickingAnAppOnlyChangesTheNextLaunch() {
        let scope = SharingScope(current: nil, next: "Safari", startedWithFlag: false)
        XCTAssertFalse(scope.isLocked)
        XCTAssertTrue(scope.now.contains("whole display"))
        XCTAssertEqual(scope.pending, "Next launch: only Safari. Quit and reopen Computah Live to switch.")
        XCTAssertTrue(scope.disclosure.contains("Only Safari's windows"))
    }

    func testFlagScopeStaysLockedAndNamesItsSource() {
        let scope = SharingScope(current: "Notes", next: nil, startedWithFlag: true)
        XCTAssertTrue(scope.isLocked)
        XCTAssertTrue(scope.now.contains("only Notes. Locked until you quit."))
        XCTAssertTrue(scope.now.contains("--share-app"))
        XCTAssertEqual(scope.pending, "Next launch: whole display. Quit and reopen Computah Live to switch.")
        XCTAssertTrue(scope.disclosure.contains("never clicks or types"))
    }

    func testSavedScopeMatchingThisLaunchHasNothingPending() {
        let scope = SharingScope(current: "Notes", next: "Notes", startedWithFlag: false)
        XCTAssertNil(scope.pending)
        XCTAssertFalse(scope.now.contains("--share-app"))
    }

    func testSpeechLanguagesKeepTheSavedIdentifier() {
        let choices = SpeechLanguages.choices(keeping: "xx-ZZ")
        XCTAssertTrue(choices.contains { $0.id == "xx-ZZ" })
        XCTAssertEqual(Set(choices.map(\.id)).count, choices.count)
    }
}
