import Foundation
import XCTest
@testable import ComputahLiveCore

final class CaptureScopeTests: XCTestCase {
    func testPrivateLaunchRejectsAmbiguousRequestsAndLocksGuideOnly() {
        let args = ["app", "--share-app", "com.apple.Safari"]
        XCTAssertNil(AppLaunch.unknownOption(args))
        for invalid in [Array(args.dropLast()), args + args.dropFirst(), ["app", "--share-app", "--read-only"],
                        ["app", "--share-app", " "], ["app", "--voice", "--share-app", "com.test"]] {
            XCTAssertNotNil(AppLaunch.unknownOption(invalid))
        }
        var prefs = AppLaunch.parsePreferences(args, hasKey: true)
        prefs.guideOnly = false
        XCTAssertTrue(prefs.guideOnly)
    }

    func testOnlySharedWindowsOnTheRequestedDisplayAreEligible() {
        let screen = CGRect(x: -900, y: 0, width: 900, height: 600)
        let shared = "org.example.App"
        for owner in [nil, shared, shared + ".Helper", "org.example.Other"] {
            for excluded in [true, false] {
                for rect in [screen, .zero, screen.offsetBy(dx: 901, dy: 0)] {
                    let allowed = owner == shared && !excluded && rect == screen
                    XCTAssertEqual(ScreenCapturePipeline.includes(owner, in: shared, frame: rect, display: screen, excluded: excluded), allowed)
                }
            }
        }
    }

    func testLaunchScopeNeverChangesTheNextLaunch() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let prefs = AppLaunch.parsePreferences(["app", "--share-app", "org.example.App"], hasKey: true)
        PreferencesStore.save(prefs, to: url)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("org.example.App"))
        let next = try XCTUnwrap(PreferencesStore.load(from: url))
        XCTAssertNil(next.sharedApplicationID)
        XCTAssertFalse(next.guideOnly)
    }
}
