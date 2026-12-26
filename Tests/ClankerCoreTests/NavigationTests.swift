import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import ClankerCore

@MainActor
final class NavigationTests: XCTestCase {
    /// What the system does while `open` polls is scheduled on this, so nothing waits for real.
    private let time = SteppedClock()
    private static let mainBounds = CGRect(x: 0, y: 0, width: 1800, height: 1169)
    private static let secondBounds = CGRect(x: -1440, y: 0, width: 1440, height: 900)

    private struct FakeWin: Sendable {
        let id: Int
        let pid: Int
        let title: String
        let rect: CGRect
        var onScreen: Bool = true
        var offSpace: Bool = false
        var minimized: Bool = false
        var focused: Bool = false
        var layer: Int = 0
        var selectable: Bool = true

        var dict: [String: Any] {
            [
                "window_id": id,
                "pid": pid,
                "title": title,
                "bounds": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height],
                "focused": focused,
                "selectable": selectable,
                "minimized": minimized,
                "on_screen": onScreen,
                "off_space": offSpace,
                "layer": layer
            ]
        }

        var info: ComputahWindowInfo {
            ComputahWindowInfo(
                windowID: UInt64(id),
                pid: UInt32(pid),
                title: title,
                bounds: ComputahRect(cgRect: rect),
                focused: focused,
                selectable: selectable,
                minimized: minimized,
                offSpace: offSpace,
                onScreen: onScreen,
                layer: Int32(layer)
            )
        }
    }

    private func displayDict(_ id: Int, _ r: CGRect, main: Bool = false) -> [String: Any] {
        FakeComputahRPC.display(id, r, main: main)
    }

    private func makeDriver(
        displays: [[String: Any]],
        windowsProvider: @escaping @Sendable () -> [FakeWin],
        foregroundError: (@Sendable (UInt64) -> (code: String, refusal: String, message: String)?)? = nil
    ) -> MockComputahNDJSONTransport {
        let observeCount = TestBox(0)
        return MockComputahNDJSONTransport { req in
            let params = (req["params"] as? [String: Any]) ?? [:]
            let wins = windowsProvider()
            let wid = (params["window_id"] as? NSNumber)?.uint64Value ?? 0
            let window = wins.first { UInt64($0.id) == wid }
            let leaseID = (params["lease_id"] as? String) ?? "lease-\(wid)"
            switch (req["method"] as? String) ?? "" {
            case "health":
                return FakeComputahRPC.ok(req, FakeComputahRPC.health())
            case "displays":
                return FakeComputahRPC.ok(req, displays)
            case "apps":
                return FakeComputahRPC.ok(req, Set(wins.map(\.pid)).map { FakeComputahRPC.app($0) })
            case "windows":
                return FakeComputahRPC.ok(req, wins.map(\.dict))
            case "start":
                let pid = (params["pid"] as? NSNumber)?.intValue ?? 0
                return FakeComputahRPC.ok(req, [
                    "lease_id": "lease-\(wid)", "generation": 1, "window_id": wid, "delivery_mode": "background",
                    "app": FakeComputahRPC.app(pid)
                ])
            case "observe":
                let n = observeCount.mutate { v -> Int in v += 1; return v }
                let r = window?.rect ?? CGRect(x: 0, y: 0, width: 100, height: 100)
                return FakeComputahRPC.ok(req, [
                    "snapshot_id": "snap-\(wid)-\(n)", "lease_id": leaseID, "generation": 1, "window_id": wid,
                    "title": window?.title ?? "", "bounds": FakeComputahRPC.rect(r),
                    "scale_x": 1.0, "scale_y": 1.0, "root_kind": "window",
                    "elements": [], "elapsed_ms": 1
                ])
            case "foreground":
                if let failure = foregroundError?(wid) {
                    return FakeComputahRPC.err(req, code: failure.code, refusal: failure.refusal, message: failure.message)
                }
                return FakeComputahRPC.ok(req, ["foreground_id": "fg-\(leaseID)", "lease_id": leaseID, "active": true])
            case "end_foreground":
                return FakeComputahRPC.ok(req, ["ended": true, "lease_id": leaseID])
            case "stop":
                return FakeComputahRPC.ok(req, ["stopped": true, "lease_id": leaseID, "stop_generation": 2])
            default:
                return FakeComputahRPC.ok(req, ["ok": true, "shutdown": true])
            }
        }
    }

    @MainActor
    private func makeLiveController(
        driver: MockComputahNDJSONTransport
    ) async throws -> (LiveCompanionController, OpenAIResponsesWebSocketAdapter, MockLiveWebSocketTransport) {
        let jpeg = try XCTUnwrap(FrameChangeDetector.encodeJPEG(
            cgImage: try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40))))
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        ctrl.surfaceOffSpaceWindow = { _, _ in false }
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1800, 1169, Self.mainBounds) }
        let time = time
        ctrl.pollPause = { gap in
            time.advance(gap / .seconds(1))
            await Task.yield()
        }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: driver))
        try await adapter.ensureConnected()
        return (ctrl, adapter, ws)
    }

    @MainActor
    private func runOpen(
        _ ctrl: LiveCompanionController,
        _ adapter: OpenAIResponsesWebSocketAdapter,
        _ ws: MockLiveWebSocketTransport,
        app: String,
        callID: String = "open_1"
    ) async throws -> ComputahActionReceipt {
        let box = TestBox<ComputahActionReceipt?>(nil)
        let done = expectation(description: callID)
        ctrl.onActionReceipt = { r in
            if r.toolCallID == callID {
                box.set(r)
                done.fulfill()
            }
        }
        adapter.playReply("resp_\(callID)", [(callID, "open", ["app": app])])
        await fulfillment(of: [done], timeout: 15.0) // a hang guard, not a speed check
        _ = await waitUntil(3) { answered(ws, callID) }
        return try XCTUnwrap(box.get())
    }

    /// Reproduces live.log L2963/L3172/L3183: window is on another Space, driver `foreground` refuses
    /// (user_active / 200ms Space race), and macOS completes the Space switch ~680ms after activation.
    @MainActor
    func testOffSpaceWindowSucceedsWhenForegroundFailsAndSpaceSwitchCompletesAfter680ms() async throws {
        let winState = TestBox<[FakeWin]>([
            FakeWin(id: 20, pid: 202, title: "Browser", rect: CGRect(x: -1200, y: 100, width: 1000, height: 700),
                    onScreen: false, offSpace: true)
        ])
        let frontPID = TestBox<UInt32?>(101)
        let d = makeDriver(
            displays: [displayDict(1, Self.mainBounds, main: true), displayDict(2, Self.secondBounds)],
            windowsProvider: { winState.get() },
            foregroundError: { _ in ("refused", "user_active", "wait for typing to stop") }
        )
        let (ctrl, adapter, ws) = try await makeLiveController(driver: d)
        ctrl.frontAppPID = { frontPID.get() }
        ctrl.systemFocusedPID = { frontPID.get() }
        ctrl.systemFrontWindow = { pid in
            winState.get().first { UInt32($0.pid) == pid && $0.onScreen && !$0.offSpace }?.info
        }
        ctrl.launchApp = { [time] _ in
            time.after(0.680) {
                frontPID.set(202)
                winState.set([
                    FakeWin(id: 20, pid: 202, title: "Browser", rect: CGRect(x: -1200, y: 100, width: 1000, height: 700),
                            onScreen: true, offSpace: false, focused: true)
                ])
            }
            return 202
        }
        await startTask(ctrl, "Open my browser", on: ws)

        let rec = try await runOpen(ctrl, adapter, ws, app: "Browser")
        XCTAssertTrue(rec.ok, "Space switch that lands at 680ms must succeed; got \(rec.refusalCode ?? "nil"): \(rec.message ?? "")")
        XCTAssertEqual(ctrl.keyboardTarget?.windowID, 20)
        XCTAssertEqual(ctrl.shownDisplayID, 2)
        await ctrl.stopLiveSession()
    }

    /// When a running app's window stays on another Space and macOS never switches to it,
    /// open must fail cleanly with `off_space` and a plain explanation instead of generic `no_window`.
    @MainActor
    func testOffSpaceWindowThatNeverSwitchesReportsOffSpacePlainly() async throws {
        let offWin = FakeWin(id: 21, pid: 202, title: "Browser", rect: CGRect(x: 100, y: 100, width: 1000, height: 700),
                             onScreen: false, offSpace: true)
        let d = makeDriver(
            displays: [displayDict(1, Self.mainBounds, main: true)],
            windowsProvider: { [offWin] },
            foregroundError: { _ in ("refused", "covered_target", "not frontmost") }
        )
        let (ctrl, adapter, ws) = try await makeLiveController(driver: d)
        ctrl.frontAppPID = { 101 }
        ctrl.systemFocusedPID = { 101 }
        ctrl.systemFrontWindow = { _ in nil }
        ctrl.launchApp = { _ in 202 }
        await startTask(ctrl, "Open Browser", on: ws)

        let rec = try await runOpen(ctrl, adapter, ws, app: "Browser")
        XCTAssertFalse(rec.ok)
        XCTAssertEqual(rec.refusalCode, "off_space")
        XCTAssertTrue((rec.message ?? "").lowercased().contains("space"), "Expected plain Space explanation, got: \(rec.message ?? "nil")")
        await ctrl.stopLiveSession()
    }

    /// Full-screen app: a 68 pt auto-hiding browser toolbar sits above the full-screen window in z-order,
    /// and the full-screen Space slide takes ~700ms while frontAppPID switches immediately.
    @MainActor
    func testFullScreenBrowserSkips68ptToolbarAndWaitsForFullScreenSlide() async throws {
        let toolbar = FakeWin(id: 301, pid: 203, title: "", rect: CGRect(x: 0, y: 0, width: 1800, height: 68),
                              onScreen: true, offSpace: false)
        let contentOff = FakeWin(id: 302, pid: 203, title: "Full Screen Page", rect: Self.mainBounds,
                                 onScreen: false, offSpace: true)
        let contentOn = FakeWin(id: 302, pid: 203, title: "Full Screen Page", rect: Self.mainBounds,
                                onScreen: true, offSpace: false, focused: true)
        let winState = TestBox<[FakeWin]>([toolbar, contentOff])
        let frontPID = TestBox<UInt32?>(101)
        let d = makeDriver(
            displays: [displayDict(1, Self.mainBounds, main: true)],
            windowsProvider: { winState.get() },
            foregroundError: { _ in ("refused", "covered_target", "Space transition in flight") }
        )
        let (ctrl, adapter, ws) = try await makeLiveController(driver: d)
        ctrl.frontAppPID = { frontPID.get() }
        ctrl.systemFocusedPID = { frontPID.get() }
        ctrl.systemFrontWindow = { pid in
            winState.get().first {
                UInt32($0.pid) == pid && $0.onScreen && !$0.offSpace && $0.rect.width > 90 && $0.rect.height > 90
            }?.info
        }
        ctrl.launchApp = { [time] _ in
            // macOS marks the full-screen app frontmost immediately, then finishes the Space slide ~700ms later.
            frontPID.set(203)
            time.after(0.700) {
                winState.set([toolbar, contentOn])
            }
            return 203
        }
        await startTask(ctrl, "Open Safari", on: ws)

        let rec = try await runOpen(ctrl, adapter, ws, app: "Safari")
        XCTAssertTrue(rec.ok, "Full-screen slide should succeed; got \(rec.refusalCode ?? "nil"): \(rec.message ?? "")")
        XCTAssertEqual(ctrl.keyboardTarget?.windowID, 302, "Must pick full-screen content window, never the 68 pt toolbar")
        XCTAssertEqual(ctrl.shownDisplayID, 1)
        await ctrl.stopLiveSession()
    }

    /// Browser with many windows (toolbar, minimized, off-Space, unfocused, focused): when activation
    /// already made the browser frontmost, open must pick the focused standard window without crawling AX
    /// (`observe`) or taking a `foreground` HID lock.
    @MainActor
    func testBrowserWithManyWindowsAlreadyFrontmostPicksFocusedWindowWithoutObserveOrForeground() async throws {
        let windows = [
            FakeWin(id: 401, pid: 204, title: "", rect: CGRect(x: 0, y: 0, width: 1800, height: 68), onScreen: true),
            FakeWin(id: 402, pid: 204, title: "Minimized", rect: CGRect(x: 50, y: 50, width: 900, height: 600),
                    onScreen: false, minimized: true),
            FakeWin(id: 403, pid: 204, title: "Other Space", rect: CGRect(x: 50, y: 50, width: 900, height: 600),
                    onScreen: false, offSpace: true),
            FakeWin(id: 404, pid: 204, title: "Background Tab", rect: CGRect(x: 100, y: 100, width: 900, height: 600),
                    onScreen: true, focused: false),
            FakeWin(id: 405, pid: 204, title: "Active Browser Window", rect: CGRect(x: -1300, y: 80, width: 1100, height: 750),
                    onScreen: true, focused: true)
        ]
        let d = makeDriver(
            displays: [displayDict(1, Self.mainBounds, main: true), displayDict(2, Self.secondBounds)],
            windowsProvider: { windows }
        )
        let (ctrl, adapter, ws) = try await makeLiveController(driver: d)
        // Simulate frontAppPID == 204 while AX focused element briefly lags (nil), and systemFrontWindow nil.
        ctrl.frontAppPID = { 204 }
        ctrl.systemFocusedPID = { nil }
        ctrl.systemFrontWindow = { _ in nil }
        ctrl.launchApp = { _ in 204 }
        await startTask(ctrl, "Open Safari", on: ws)

        let beforeObserve = d.sentRequests.filter { ($0["method"] as? String) == "observe" }.count
        let beforeFG = d.sentRequests.filter { ($0["method"] as? String) == "foreground" }.count

        let rec = try await runOpen(ctrl, adapter, ws, app: "Safari")
        XCTAssertTrue(rec.ok)
        XCTAssertEqual(ctrl.keyboardTarget?.windowID, 405, "Must choose focused standard browser window")
        XCTAssertEqual(ctrl.shownDisplayID, 2)
        let afterObserve = d.sentRequests.filter { ($0["method"] as? String) == "observe" }.count
        let afterFG = d.sentRequests.filter { ($0["method"] as? String) == "foreground" }.count
        XCTAssertEqual(afterObserve, beforeObserve, "Already-frontmost browser should not crawl AX via observe")
        XCTAssertEqual(afterFG, beforeFG, "Already-frontmost browser should not take a foreground HID lock")
        await ctrl.stopLiveSession()
    }

    /// Running app with zero standard windows (only hidden/tiny windows): must not spin 24× calling
    /// `listWindows`, and must report plainly that the app has no open window.
    @MainActor
    func testAppWithNoWindowsFailsPlainlyWithoutExcessiveListWindowsSpins() async throws {
        let tiny = FakeWin(id: 501, pid: 205, title: "", rect: CGRect(x: 0, y: 0, width: 1800, height: 39), onScreen: false)
        let d = makeDriver(
            displays: [displayDict(1, Self.mainBounds, main: true)],
            windowsProvider: { [tiny] }
        )
        let (ctrl, adapter, ws) = try await makeLiveController(driver: d)
        ctrl.frontAppPID = { 205 }
        ctrl.systemFocusedPID = { 205 }
        ctrl.systemFrontWindow = { _ in nil }
        ctrl.launchApp = { _ in 205 }
        await startTask(ctrl, "Open TextEdit", on: ws)

        let beforeList = d.sentRequests.filter { ($0["method"] as? String) == "windows" }.count
        let rec = try await runOpen(ctrl, adapter, ws, app: "TextEdit")
        let listCalls = d.sentRequests.filter { ($0["method"] as? String) == "windows" }.count - beforeList

        XCTAssertFalse(rec.ok)
        XCTAssertEqual(rec.refusalCode, "no_window")
        XCTAssertTrue((rec.message ?? "").lowercased().contains("no open window"),
                      "Expected plain no-open-window explanation, got: \(rec.message ?? "nil")")
        XCTAssertLessThanOrEqual(listCalls, 10, "Should not burn 24 serial listWindows IPC calls (saw \(listCalls))")
        await ctrl.stopLiveSession()
    }

    /// Running app whose only window is minimized: if it stays minimized, report `window_minimized` plainly
    /// instead of spinning 24× and reporting generic `no_window`.
    @MainActor
    func testMinimizedOnlyWindowReportsWindowMinimizedPlainly() async throws {
        let minWin = FakeWin(id: 601, pid: 206, title: "Draft.rtf", rect: CGRect(x: 100, y: 100, width: 800, height: 600),
                             onScreen: false, offSpace: false, minimized: true)
        let d = makeDriver(
            displays: [displayDict(1, Self.mainBounds, main: true)],
            windowsProvider: { [minWin] }
        )
        let (ctrl, adapter, ws) = try await makeLiveController(driver: d)
        ctrl.frontAppPID = { 206 }
        ctrl.systemFocusedPID = { 206 }
        ctrl.systemFrontWindow = { _ in nil }
        ctrl.launchApp = { _ in 206 }
        await startTask(ctrl, "Open TextEdit", on: ws)

        let rec = try await runOpen(ctrl, adapter, ws, app: "TextEdit")
        XCTAssertFalse(rec.ok)
        XCTAssertEqual(rec.refusalCode, "window_minimized")
        XCTAssertTrue((rec.message ?? "").lowercased().contains("minimized"),
                      "Expected plain minimized explanation, got: \(rec.message ?? "nil")")
        await ctrl.stopLiveSession()
    }

    /// Minimized window that restores during the unminimize animation succeeds and binds keyboardTarget.
    @MainActor
    func testMinimizedWindowSucceedsWhenUnminimizeLands() async throws {
        let winState = TestBox<[FakeWin]>([
            FakeWin(id: 602, pid: 206, title: "Draft.rtf", rect: CGRect(x: 100, y: 100, width: 800, height: 600),
                    onScreen: false, offSpace: false, minimized: true)
        ])
        let d = makeDriver(
            displays: [displayDict(1, Self.mainBounds, main: true)],
            windowsProvider: { winState.get() }
        )
        let (ctrl, adapter, ws) = try await makeLiveController(driver: d)
        ctrl.frontAppPID = { 206 }
        ctrl.systemFocusedPID = { 206 }
        ctrl.systemFrontWindow = { pid in
            winState.get().first { UInt32($0.pid) == pid && $0.onScreen && !$0.minimized }?.info
        }
        ctrl.launchApp = { [time] _ in
            time.after(0.160) {
                winState.set([
                    FakeWin(id: 602, pid: 206, title: "Draft.rtf", rect: CGRect(x: 100, y: 100, width: 800, height: 600),
                            onScreen: true, offSpace: false, minimized: false, focused: true)
                ])
            }
            return 206
        }
        await startTask(ctrl, "Open TextEdit", on: ws)

        let rec = try await runOpen(ctrl, adapter, ws, app: "TextEdit")
        XCTAssertTrue(rec.ok)
        XCTAssertEqual(ctrl.keyboardTarget?.windowID, 602)
        await ctrl.stopLiveSession()
    }

    /// A window that stays in the Dock is asked for by name, and an app that starts slowly gets a second to show one.
    func testAWindowThatStaysMinimizedIsBroughtBackAndASlowStartIsWaitedFor() async throws {
        let rect = CGRect(x: 100, y: 100, width: 800, height: 600), up = FakeWin(id: 603, pid: 208, title: "Draft.rtf", rect: rect, focused: true)
        for minimized in [true, false] {
            let wins = TestBox<[FakeWin]>(minimized ? [FakeWin(id: 603, pid: 208, title: "Draft.rtf", rect: rect, onScreen: false, minimized: true)] : [])
            let asked = TestBox<[String]>([]), time = time
            let (ctrl, adapter, ws) = try await makeLiveController(
                driver: makeDriver(displays: [displayDict(1, Self.mainBounds, main: true)], windowsProvider: { wins.get() }))
            ctrl.surfaceOffSpaceWindow = { _, title in
                asked.mutate { $0.append(title) }
                time.after(0.3) { wins.set([up]) }
                return true
            }
            ctrl.frontAppPID = { 208 }
            ctrl.systemFrontWindow = { _ in wins.get().first { $0.onScreen }?.info }
            ctrl.launchApp = { _ in
                if !minimized { time.after(1) { wins.set([up]) } }
                return 208
            }
            await startTask(ctrl, "Open TextEdit", on: ws)
            let opened = try await runOpen(ctrl, adapter, ws, app: "TextEdit")
            XCTAssertTrue(opened.ok, opened.refusalCode ?? "")
            XCTAssertEqual(asked.get(), minimized ? ["Draft.rtf"] : [])
            await ctrl.stopLiveSession()
        }
    }

    /// Standard on-screen window filter excludes phantom 500x500 off-screen backing windows,
    /// 68pt full-screen browser toolbars, transparent strips, and non-layer-0 chrome.
    func testStandardOnScreenWindowFiltersBackingWindowsAndFullScreenToolbars() {
        XCTAssertFalse(AppLaunch.isStandardOnScreenWindow(layer: 0, onScreen: false, alpha: 1.0, width: 500, height: 500))
        XCTAssertFalse(AppLaunch.isStandardOnScreenWindow(layer: 0, onScreen: true, alpha: 1.0, width: 1800, height: 68))
        XCTAssertFalse(AppLaunch.isStandardOnScreenWindow(layer: 0, onScreen: true, alpha: 0.0, width: 1200, height: 800))
        XCTAssertFalse(AppLaunch.isStandardOnScreenWindow(layer: 25, onScreen: true, alpha: 1.0, width: 1200, height: 800))
        XCTAssertTrue(AppLaunch.isStandardOnScreenWindow(layer: 0, onScreen: true, alpha: 1.0, width: 1000, height: 700))
    }

    func testResolveAppHandlesLocalizedDisplayNamesAliasesRolesAndAmbiguity() {
        let aside = AppLaunch.AppCandidate(
            pid: 10, localizedName: "Aside", bundleDisplayName: "Aside Browser", bundleName: "Aside",
            bundleFilename: "Aside", bundleIdentifier: "ai.aside.browser", bundleURL: nil,
            role: .browser, isDefaultBrowser: true
        )
        let safari = AppLaunch.AppCandidate(
            pid: 11, localizedName: "Safari", bundleDisplayName: nil, bundleName: "Safari",
            bundleFilename: "Safari", bundleIdentifier: "com.apple.Safari", bundleURL: nil,
            role: .browser, isDefaultBrowser: false
        )
        let chrome = AppLaunch.AppCandidate(
            pid: 12, localizedName: "Google Chrome", bundleDisplayName: nil, bundleName: "Chrome",
            bundleFilename: "Google Chrome", bundleIdentifier: "com.google.Chrome", bundleURL: nil,
            role: .browser, isDefaultBrowser: false
        )
        let drive = AppLaunch.AppCandidate(
            pid: 13, localizedName: "Google Drive", bundleDisplayName: nil, bundleName: "Google Drive",
            bundleFilename: "Google Drive", bundleIdentifier: "com.google.drivefs", bundleURL: nil,
            role: nil, isDefaultBrowser: false
        )
        let mailbox = AppLaunch.AppCandidate(
            pid: 14, localizedName: "Mailbox", bundleDisplayName: nil, bundleName: nil,
            bundleFilename: "Mailbox", bundleIdentifier: "com.example.mailbox", bundleURL: nil,
            role: .mail, isDefaultBrowser: false
        )
        let installedMail = AppLaunch.AppCandidate(
            pid: nil, localizedName: "Mail", bundleDisplayName: nil, bundleName: "Mail",
            bundleFilename: "Mail", bundleIdentifier: "com.apple.mail",
            bundleURL: URL(fileURLWithPath: "/System/Applications/Mail.app"),
            role: .mail, isDefaultBrowser: false
        )
        let installedBrowser = AppLaunch.AppCandidate(
            pid: nil, localizedName: "Aside", bundleDisplayName: "Aside Browser", bundleName: "Aside",
            bundleFilename: "Aside", bundleIdentifier: "ai.aside.browser",
            bundleURL: URL(fileURLWithPath: "/Applications/Aside.app"),
            role: .browser, isDefaultBrowser: true
        )

        // Localized / bundle display name match.
        XCTAssertEqual(
            AppLaunch.resolveApp(query: "Aside Browser", running: [aside, safari], installed: []),
            .running(aside)
        )
        // Word / bundleName alias match.
        XCTAssertEqual(
            AppLaunch.resolveApp(query: "Chrome", running: [chrome, safari], installed: []),
            .running(chrome)
        )
        // Installed exact match beats running prefix match ("Mail" vs running "Mailbox").
        XCTAssertEqual(
            AppLaunch.resolveApp(query: "Mail", running: [mailbox], installed: [installedMail]),
            .installed(installedMail)
        )
        // Generic role query prefers running default browser, and falls back to installed default when none runs.
        XCTAssertEqual(
            AppLaunch.resolveApp(query: "my browser", running: [safari, aside], installed: []),
            .running(aside)
        )
        XCTAssertEqual(
            AppLaunch.resolveApp(query: "my browser", running: [mailbox], installed: [installedBrowser]),
            .installed(installedBrowser)
        )
        // Ambiguous prefix returns explicit candidate list rather than guessing.
        XCTAssertEqual(
            AppLaunch.resolveApp(query: "Google", running: [chrome, drive], installed: []),
            .ambiguous(["Google Chrome", "Google Drive"])
        )
    }

    /// Reproduces the "app in front, window not on screen" failure (e.g. AppleSpacesSwitchOnActivate=0
    /// or a dropped Space swoosh): activation makes the app frontmost while its window stays off-Space,
    /// and open must actively surface the off-Space window instead of passively timing out.
    @MainActor
    func testAppInFrontWithOffSpaceWindowActivelySurfacesAndSucceeds() async throws {
        let winState = TestBox<[FakeWin]>([
            FakeWin(id: 701, pid: 207, title: "Aside — Research", rect: Self.mainBounds,
                    onScreen: false, offSpace: true)
        ])
        let frontPID = TestBox<UInt32?>(207)
        let surfaceCalls = TestBox<[(UInt32, String)]>([])

        let d = makeDriver(
            displays: [displayDict(1, Self.mainBounds, main: true)],
            windowsProvider: { winState.get() },
            foregroundError: { _ in ("refused", "covered_target", "already frontmost without on-screen window") }
        )
        let (ctrl, adapter, ws) = try await makeLiveController(driver: d)
        ctrl.surfaceOffSpaceWindow = { pid, title in
            surfaceCalls.mutate { $0.append((pid, title)) }
            self.time.after(0.120) {
                winState.set([
                    FakeWin(id: 701, pid: 207, title: "Aside — Research", rect: Self.mainBounds,
                            onScreen: true, offSpace: false, focused: true)
                ])
            }
            return true
        }
        ctrl.frontAppPID = { frontPID.get() }
        ctrl.systemFocusedPID = { frontPID.get() }
        ctrl.systemFrontWindow = { pid in
            winState.get().first { UInt32($0.pid) == pid && $0.onScreen && !$0.offSpace }?.info
        }
        // launchApp leaves app frontmost with its window still off-Space (no automatic Space switch).
        ctrl.launchApp = { _ in 207 }
        await startTask(ctrl, "Open Aside", on: ws)

        let rec = try await runOpen(ctrl, adapter, ws, app: "Aside")
        XCTAssertTrue(rec.ok, "front-but-offscreen window must be surfaced; got \(rec.refusalCode ?? "nil"): \(rec.message ?? "")")
        XCTAssertEqual(ctrl.keyboardTarget?.windowID, 701)
        let calls = surfaceCalls.get()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0, 207)
        XCTAssertEqual(calls.first?.1, "Aside — Research")
        await ctrl.stopLiveSession()
    }

    func testPickWindowMenuItemMatchesExactTruncatedAndFallbackAfterSeparator() {
        let items = [
            "Minimize", "Zoom", "", "Bring All to Front", "",
            "Inbox — Mail", "Project Roadmap: Quarterly… — Docs", "Drafts — Mail"
        ]
        let enabled = [true, true, false, true, false, true, true, true]

        // Exact title match
        XCTAssertEqual(
            AppLaunch.pickWindowMenuItemIndex(titles: items, preferredTitles: ["Drafts — Mail"], enabledFlags: enabled),
            7
        )
        // Truncated ellipsis match
        XCTAssertEqual(
            AppLaunch.pickWindowMenuItemIndex(
                titles: items,
                preferredTitles: ["Project Roadmap: Quarterly Release Notes — Docs"],
                enabledFlags: enabled
            ),
            6
        )
        // A menu may say more than the window's own title does
        XCTAssertEqual(AppLaunch.pickWindowMenuItemIndex(titles: items, preferredTitles: ["Drafts"], enabledFlags: enabled), 7)
        // Fallback when off-Space window title is unknown: first enabled item after last separator
        XCTAssertEqual(
            AppLaunch.pickWindowMenuItemIndex(titles: items, preferredTitles: [], enabledFlags: enabled),
            5
        )
    }

    func testAnAppWithoutAProcessNumberIsFoundByItsFile() throws {
        // The suites run side by side, so there may be several of these, all as good.
        let file = try XCTUnwrap(NSRunningApplication.current.executableURL ?? Bundle.main.executableURL).path
        let found = try XCTUnwrap(NSRunningApplication.process(running: file))
        var name = [CChar](repeating: 0, count: 4096)
        XCTAssertGreaterThan(proc_pidpath(pid_t(found), &name, 4096), 0)
        XCTAssertEqual(URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath(), URL(fileURLWithPath: file).resolvingSymlinksInPath())
        XCTAssertNil(NSRunningApplication.process(running: "/Applications/Not There.app/Contents/MacOS/Not There"))
        XCTAssertEqual(NSRunningApplication.process(numbered: 42) { 7 }, 42)
        XCTAssertEqual(NSRunningApplication.process(numbered: -1) { 7 }, 7)
        XCTAssertNil(NSRunningApplication.process(numbered: -1) { nil }, "listed, but nothing runs")
        XCTAssertNil(NSRunningApplication.process(numbered: 0) { nil })
    }

    func testShortcutsThatBringUpAPanelInAnySpelling() {
        for keys in ["cmd+s", "shift+cmd+g", "⌘+⇧+G", "cmd+s,cmd+shift+g", "command+o"] { XCTAssertTrue(LiveSessionCoordinator.opensPanel(keys), keys) }
        for keys in ["s", "cmd+shift+o", "cmd+s,escape", "cmd+a", ""] { XCTAssertFalse(LiveSessionCoordinator.opensPanel(keys), keys) }
    }

    /// Whatever state this Mac is in, asking about every app it lists must not end in a crash.
    @MainActor
    func testEveryAppThisMacListsCanBeAskedAbout() {
        for app in NSWorkspace.shared.runningApplications { XCTAssertNotEqual(app.pid, 0, app.localizedName ?? "") }
        let front = LiveCompanionController().frontAppPID()
        XCTAssertNotEqual(front, 0)
    }
}
