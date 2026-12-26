import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import XCTest
@testable import ClankerCore

final class CaptureAndWindowCacheTests: XCTestCase {
    private func makeWindow(
        id: UInt64,
        pid: UInt32 = 420,
        title: String = "Editor",
        rect: CGRect = CGRect(x: 100, y: 100, width: 640, height: 480),
        focused: Bool = false,
        onScreen: Bool = true,
        layer: Int32 = 0
    ) -> [String: Any] {
        [
            "window_id": id,
            "pid": pid,
            "title": title,
            "bounds": ["x": rect.origin.x, "y": rect.origin.y, "width": rect.size.width, "height": rect.size.height],
            "focused": focused,
            "selectable": true,
            "minimized": false,
            "off_space": !onScreen,
            "on_screen": onScreen,
            "layer": layer
        ]
    }

    private func makeRecord(
        id: UInt64,
        pid: UInt32 = 420,
        title: String = "Editor",
        rect: CGRect = CGRect(x: 100, y: 100, width: 640, height: 480),
        onScreen: Bool = true,
        layer: Int32 = 0,
        alpha: Double = 1.0
    ) -> WindowServerWindowRecord {
        WindowServerWindowRecord(
            windowID: id,
            pid: pid,
            layer: layer,
            onScreen: onScreen,
            alpha: alpha,
            bounds: rect,
            title: title
        )
    }

    private func makeBGRA(width: Int, height: Int, pixel: (Int, Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pb
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let p = pixel(x, y)
                let off = y * bpr + x * 4
                base[off] = p.b
                base[off + 1] = p.g
                base[off + 2] = p.r
                base[off + 3] = p.a
            }
        }
        return buffer
    }

    // MARK: - Window List Cache Staleness & Invalidation

    func testWindowListCacheHitsWhenStateUnchanged() async throws {
        let windowsRPCs = TestBox(0)
        let transport = MockComputahNDJSONTransport { [self] req in
            let id = req["request_id"] as? String ?? ""
            let method = req["method"] as? String ?? ""
            if method == "windows" {
                windowsRPCs.mutate { $0 += 1 }
                return [["type": "result", "request_id": id, "ok": true, "result": [makeWindow(id: 101, focused: true)]]]
            }
            return [["type": "result", "request_id": id, "ok": true, "result": [:]]]
        }
        let client = ComputahProcessClient(
            transport: transport,
            windowListCacheTTLSeconds: 0.5,
            windowListStateProvider: { 12345 }
        )
        defer { client.terminate() }

        let first = try await client.listWindows()
        let second = try await client.listWindows()
        let third = try await client.listWindows()

        XCTAssertEqual(first.map(\.windowID), [101])
        XCTAssertEqual(second, first)
        XCTAssertEqual(third, first)
        XCTAssertEqual(windowsRPCs.get(), 1)
    }

    func testWindowListCacheNeverServesClosedWindow() async throws {
        let liveRecords = TestBox([
            makeRecord(id: 101, title: "Main"),
            makeRecord(id: 202, title: "Dialog", rect: CGRect(x: 200, y: 200, width: 320, height: 220))
        ])
        let windowsRPCs = TestBox(0)
        let transport = MockComputahNDJSONTransport { [self] req in
            let id = req["request_id"] as? String ?? ""
            if (req["method"] as? String) == "windows" {
                windowsRPCs.mutate { $0 += 1 }
                let list = liveRecords.get().map {
                    makeWindow(id: $0.windowID, pid: $0.pid, title: $0.title, rect: $0.bounds, focused: $0.windowID == 101, onScreen: $0.onScreen, layer: $0.layer)
                }
                return [["type": "result", "request_id": id, "ok": true, "result": list]]
            }
            return [["type": "result", "request_id": id, "ok": true, "result": [:]]]
        }
        let client = ComputahProcessClient(
            transport: transport,
            windowListCacheTTLSeconds: 5.0,
            windowListStateProvider: {
                WindowServerStateFingerprint.compute(records: liveRecords.get(), frontmostPID: 420)
            }
        )
        defer { client.terminate() }

        let before = try await client.listWindows()
        XCTAssertEqual(before.map(\.windowID), [101, 202])

        // Close window 202 with zero delay and zero NSWorkspace notifications.
        liveRecords.mutate { $0.removeAll { $0.windowID == 202 } }

        let after = try await client.listWindows()
        XCTAssertEqual(after.map(\.windowID), [101], "Closed window 202 must never be served from cache")
        XCTAssertEqual(windowsRPCs.get(), 2)
    }

    func testWindowListCacheNeverServesMovedOrResizedWindow() async throws {
        let liveRecords = TestBox([
            makeRecord(id: 101, title: "Canvas", rect: CGRect(x: 100, y: 120, width: 640, height: 480))
        ])
        let windowsRPCs = TestBox(0)
        let transport = MockComputahNDJSONTransport { [self] req in
            let id = req["request_id"] as? String ?? ""
            if (req["method"] as? String) == "windows" {
                windowsRPCs.mutate { $0 += 1 }
                let list = liveRecords.get().map {
                    makeWindow(id: $0.windowID, pid: $0.pid, title: $0.title, rect: $0.bounds, focused: true)
                }
                return [["type": "result", "request_id": id, "ok": true, "result": list]]
            }
            return [["type": "result", "request_id": id, "ok": true, "result": [:]]]
        }
        let client = ComputahProcessClient(
            transport: transport,
            windowListCacheTTLSeconds: 5.0,
            windowListStateProvider: {
                WindowServerStateFingerprint.compute(records: liveRecords.get(), frontmostPID: 420)
            }
        )
        defer { client.terminate() }

        let initial = try await client.listWindows()
        XCTAssertEqual(initial.first?.bounds, ComputahRect(x: 100, y: 120, width: 640, height: 480))

        // Move window immediately (0 ms delay, no workspace event).
        liveRecords.set([makeRecord(id: 101, title: "Canvas", rect: CGRect(x: 260, y: 185, width: 640, height: 480))])
        let moved = try await client.listWindows()
        XCTAssertEqual(moved.first?.bounds, ComputahRect(x: 260, y: 185, width: 640, height: 480), "Moved window must never be served with stale bounds")

        // Resize window immediately (0 ms delay).
        liveRecords.set([makeRecord(id: 101, title: "Canvas", rect: CGRect(x: 260, y: 185, width: 820, height: 540))])
        let resized = try await client.listWindows()
        XCTAssertEqual(resized.first?.bounds, ComputahRect(x: 260, y: 185, width: 820, height: 540), "Resized window must never be served with stale bounds")
        XCTAssertEqual(windowsRPCs.get(), 3)
    }

    func testWindowListCacheInvalidatesOnWorkspaceSignalsAndDriverMutations() async throws {
        let windowsRPCs = TestBox(0)
        let center = NotificationCenter()
        let transport = MockComputahNDJSONTransport { [self] req in
            let id = req["request_id"] as? String ?? ""
            let method = req["method"] as? String ?? ""
            switch method {
            case "windows":
                windowsRPCs.mutate { $0 += 1 }
                return [["type": "result", "request_id": id, "ok": true, "result": [makeWindow(id: 101, focused: true)]]]
            case "foreground":
                return [["type": "result", "request_id": id, "ok": true, "result": ["foreground_id": "fg-1", "lease_id": "lease-1", "active": true]]]
            default:
                return [["type": "result", "request_id": id, "ok": true, "result": [:]]]
            }
        }
        let client = ComputahProcessClient(
            transport: transport,
            windowListCacheTTLSeconds: 5.0,
            windowListStateProvider: { 777 },
            workspaceNotificationCenter: center
        )
        defer { client.terminate() }

        _ = try await client.listWindows()
        XCTAssertEqual(windowsRPCs.get(), 1)
        _ = try await client.listWindows()
        XCTAssertEqual(windowsRPCs.get(), 1)

        // Real workspace notification invalidates cache even when fingerprint provider is static.
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        _ = try await client.listWindows()
        XCTAssertEqual(windowsRPCs.get(), 2)

        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        _ = try await client.listWindows()
        XCTAssertEqual(windowsRPCs.get(), 3)

        // Everything the driver does to a window invalidates it too, whatever the reply looked like.
        let act = LiveSessionCoordinator()
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let obs = Observation(frameID: 1, epoch: 0, displayGeneration: 0, windowID: 101, windowBoundsCG: bounds,
                              transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 600,
                                                             targetBoundsCG: bounds, imagePixelSize: bounds.size),
                              leaseID: "lease-1", leaseGeneration: 1, snapshotID: "s", contentID: 1)
        act.registerObservation(obs)
        guard case .actionReady(let click) = act.ingest(CommandUpdate(sequenceID: 1, commandID: "c", op: .ready, kind: .click, sourceFrameID: 1,
                                                                      payload: CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)])))
        else { return XCTFail("expected a click") }
        let mutations: [(String, () async throws -> Void)] = [
            ("start", { _ = try await client.startLease(ComputahStartRequest(sessionID: "s", pid: 420, windowID: 101, deliveryMode: .background, resetUserStop: true)) }),
            ("foreground", { _ = try await client.foreground(leaseID: "lease-1", windowID: 101, reason: "test") }),
            ("end_foreground", { _ = try await client.endForeground(leaseID: "lease-1") }),
            ("stop", { _ = try await client.stopLease(leaseID: "lease-1") }),
            ("act", { _ = try await client.actRaw(proposal: click) }),
            ("by hand", { client.invalidateWindowListCache() }),
        ]
        for (name, mutate) in mutations {
            let before = windowsRPCs.get()
            try? await mutate()
            _ = try await client.listWindows()
            XCTAssertEqual(windowsRPCs.get(), before + 1, name)
        }
    }

    func testWindowListCacheInvalidatesOnTTLExpiryAndSeparatesFilters() async throws {
        let windowsRPCs = TestBox(0)
        let transport = MockComputahNDJSONTransport { [self] req in
            let id = req["request_id"] as? String ?? ""
            if (req["method"] as? String) == "windows" {
                windowsRPCs.mutate { $0 += 1 }
                let params = req["params"] as? [String: Any]
                let pid = params?["pid"] as? UInt32 ?? 420
                return [["type": "result", "request_id": id, "ok": true, "result": [makeWindow(id: UInt64(pid), pid: pid)]]]
            }
            return [["type": "result", "request_id": id, "ok": true, "result": [:]]]
        }
        let client = ComputahProcessClient(
            transport: transport,
            windowListCacheTTLSeconds: 0.05,
            windowListStateProvider: { 999 }
        )
        defer { client.terminate() }

        let a = try await client.listWindows(pid: 10)
        let b = try await client.listWindows(pid: 20)
        XCTAssertEqual(a.first?.pid, 10)
        XCTAssertEqual(b.first?.pid, 20)
        XCTAssertEqual(windowsRPCs.get(), 2)

        // Same filter hits cache; bypassCache forces RPC.
        _ = try await client.listWindows(pid: 10)
        XCTAssertEqual(windowsRPCs.get(), 2)
        _ = try await client.listWindows(pid: 10, bypassCache: true)
        XCTAssertEqual(windowsRPCs.get(), 3)

        // Wait past 50ms TTL -> cache must expire.
        try await Task.sleep(nanoseconds: 80_000_000)
        _ = try await client.listWindows(pid: 10)
        XCTAssertEqual(windowsRPCs.get(), 4)
    }

    func testWindowListCacheDoesNotStoreTornSnapshotIfWindowClosesMidRPC() async throws {
        let liveRecords = TestBox([
            makeRecord(id: 101),
            makeRecord(id: 202)
        ])
        let callIndex = TestBox(0), closesFirst = TestBox(false)
        let transport = MockComputahNDJSONTransport { [self] req in
            let id = req["request_id"] as? String ?? ""
            if (req["method"] as? String) == "windows" {
                let n = callIndex.mutate { $0 += 1; return $0 }
                if n == 1, closesFirst.get() { liveRecords.mutate { $0.removeAll { $0.windowID == 202 } } }
                let snapshot = liveRecords.get()
                if n == 1 {
                    // Simulate window 202 closing while RPC #1 is still in flight.
                    liveRecords.mutate { $0.removeAll { $0.windowID == 202 } }
                }
                let list = snapshot.map { makeWindow(id: $0.windowID, pid: $0.pid, title: $0.title, rect: $0.bounds) }
                return [["type": "result", "request_id": id, "ok": true, "result": list]]
            }
            return [["type": "result", "request_id": id, "ok": true, "result": [:]]]
        }
        let client = ComputahProcessClient(
            transport: transport,
            windowListCacheTTLSeconds: 5.0,
            windowListStateProvider: {
                WindowServerStateFingerprint.compute(records: liveRecords.get(), frontmostPID: 420)
            }
        )
        defer { client.terminate() }

        let first = try await client.listWindows()
        XCTAssertEqual(first.map(\.windowID), [101, 202])

        // RPC #1 must not have cached the stale pre-close snapshot under the post-close fingerprint.
        let second = try await client.listWindows()
        XCTAssertEqual(second.map(\.windowID), [101])
        XCTAssertEqual(callIndex.get(), 2)

        // The other tear: the list is read after 202 closed, and 202 is back before anyone asks again.
        // The windows look just as they did before the call, but the list from it is missing one.
        liveRecords.set([makeRecord(id: 101), makeRecord(id: 202)])
        client.invalidateWindowListCache()
        callIndex.set(0)
        closesFirst.set(true)
        let torn = try await client.listWindows()
        XCTAssertEqual(torn.map(\.windowID), [101])
        liveRecords.set([makeRecord(id: 101), makeRecord(id: 202)])
        let fresh = try await client.listWindows()
        XCTAssertEqual(fresh.map(\.windowID), [101, 202], "a window that is open must not go missing")
    }

    func testWindowServerFingerprintDetectsEveryMutation() {
        let base = [
            makeRecord(id: 1, pid: 10, title: "A", rect: CGRect(x: 0, y: 0, width: 400, height: 300)),
            makeRecord(id: 2, pid: 20, title: "B", rect: CGRect(x: 50, y: 50, width: 400, height: 300))
        ]
        let baseFP = WindowServerStateFingerprint.compute(records: base, frontmostPID: 10)
        XCTAssertEqual(baseFP, WindowServerStateFingerprint.compute(records: base, frontmostPID: 10))

        // Closed window
        XCTAssertNotEqual(baseFP, WindowServerStateFingerprint.compute(records: [base[0]], frontmostPID: 10))
        // Moved by 1 pt
        let moved = [makeRecord(id: 1, pid: 10, title: "A", rect: CGRect(x: 1, y: 0, width: 400, height: 300)), base[1]]
        XCTAssertNotEqual(baseFP, WindowServerStateFingerprint.compute(records: moved, frontmostPID: 10))
        // Resized by 1 pt
        let resized = [makeRecord(id: 1, pid: 10, title: "A", rect: CGRect(x: 0, y: 0, width: 401, height: 300)), base[1]]
        XCTAssertNotEqual(baseFP, WindowServerStateFingerprint.compute(records: resized, frontmostPID: 10))
        // Z-order swapped
        XCTAssertNotEqual(baseFP, WindowServerStateFingerprint.compute(records: [base[1], base[0]], frontmostPID: 10))
        // Title changed
        let retitled = [makeRecord(id: 1, pid: 10, title: "A*", rect: CGRect(x: 0, y: 0, width: 400, height: 300)), base[1]]
        XCTAssertNotEqual(baseFP, WindowServerStateFingerprint.compute(records: retitled, frontmostPID: 10))
        // onScreen flipped
        let offSpace = [makeRecord(id: 1, pid: 10, title: "A", rect: CGRect(x: 0, y: 0, width: 400, height: 300), onScreen: false), base[1]]
        XCTAssertNotEqual(baseFP, WindowServerStateFingerprint.compute(records: offSpace, frontmostPID: 10))
        // The live list goes through the same hash, once its dictionaries are read.
        func listed(_ layer: Int, x: Int = 5) -> [String: Any] {
            [kCGWindowNumber as String: 7, kCGWindowOwnerPID as String: 70, kCGWindowLayer as String: layer,
             kCGWindowIsOnscreen as String: true, kCGWindowAlpha as String: 0.5, kCGWindowName as String: "Dräfts",
             kCGWindowBounds as String: ["X": x, "Y": 6, "Width": 300, "Height": 200]]
        }
        let read = WindowServerStateFingerprint.records(from: [listed(0), listed(25), listed(-1)] as CFArray)
        XCTAssertEqual(read, [WindowServerWindowRecord(windowID: 7, pid: 70, layer: 0, onScreen: true, alpha: 0.5,
                                                       bounds: CGRect(x: 5, y: 6, width: 300, height: 200), title: "Dräfts")])
        // Frontmost PID changed
        XCTAssertNotEqual(baseFP, WindowServerStateFingerprint.compute(records: base, frontmostPID: 20))
    }

    // MARK: - Warm Stream Freshness, App-Level Exclusion & Accelerate Luma

    func testWarmFrameFreshnessNeverServesStalePreActionFrameAndHonorsIdleConfirmation() {
        var state = WarmFrameFreshnessState()
        // Without a pixel buffer, idle never satisfies a waiter.
        state.recordIdle(ptsNS: 200_000_000)
        XCTAssertFalse(state.isSatisfied(minFrameNS: 0))
        XCTAssertFalse(state.isSatisfied(minFrameNS: 150_000_000))

        // First complete frame at t = 100ms.
        state.recordComplete(ptsNS: 100_000_000)
        XCTAssertEqual(state.frameSequence, 1)
        XCTAssertTrue(state.isSatisfied(minFrameNS: 0))
        XCTAssertTrue(state.isSatisfied(minFrameNS: 100_000_000))
        XCTAssertFalse(state.isSatisfied(minFrameNS: 150_000_000), "Pre-action frame must never satisfy post-action minFrameNS")

        // In-flight pre-action idle or complete frame before minFrameNS must NOT satisfy minFrameNS.
        state.recordIdle(ptsNS: 130_000_000)
        XCTAssertFalse(state.isSatisfied(minFrameNS: 150_000_000))
        state.recordComplete(ptsNS: 145_000_000)
        XCTAssertEqual(state.frameSequence, 2)
        XCTAssertFalse(state.isSatisfied(minFrameNS: 150_000_000))

        // Post-action idle confirmation at t = 160ms proves display pixels unchanged at 160ms -> satisfies immediately.
        state.recordIdle(ptsNS: 160_000_000)
        XCTAssertEqual(state.frameSequence, 2)
        XCTAssertTrue(state.isSatisfied(minFrameNS: 150_000_000))

        // New complete frame at t = 210ms advances frameSequence and satisfies minFrameNS = 200ms.
        state.recordComplete(ptsNS: 210_000_000)
        XCTAssertEqual(state.frameSequence, 3)
        XCTAssertTrue(state.isSatisfied(minFrameNS: 200_000_000))
    }

    func testAppLevelExclusionRetentionPolicy() {
        // Own-window churn never invalidates a warm stream that already uses app-level exclusion.
        XCTAssertFalse(ScreenCapturePipeline.shouldInvalidateWarmStream(
            usesAppLevelExclusion: true,
            keepingOwnWindows: [],
            previousExcluded: [10],
            newExcluded: [10, 11],
            isForeignWindow: { _ in false }
        ))

        // Before app-level exclusion is active (e.g. 0-window start), adding our first overlay invalidates once to upgrade.
        XCTAssertTrue(ScreenCapturePipeline.shouldInvalidateWarmStream(
            usesAppLevelExclusion: false,
            keepingOwnWindows: [],
            previousExcluded: [],
            newExcluded: [10],
            isForeignWindow: { _ in false }
        ))

        // Excluding or restoring a window in keepingOwnWindows (practice surface) must invalidate.
        XCTAssertTrue(ScreenCapturePipeline.shouldInvalidateWarmStream(
            usesAppLevelExclusion: true,
            keepingOwnWindows: [902],
            previousExcluded: [10],
            newExcluded: [10, 902],
            isForeignWindow: { _ in false }
        ))
        XCTAssertTrue(ScreenCapturePipeline.shouldInvalidateWarmStream(
            usesAppLevelExclusion: true,
            keepingOwnWindows: [902],
            previousExcluded: [10, 902],
            newExcluded: [10],
            isForeignWindow: { _ in false }
        ))

        // Excluding a foreign-process window must invalidate.
        XCTAssertTrue(ScreenCapturePipeline.shouldInvalidateWarmStream(
            usesAppLevelExclusion: true,
            keepingOwnWindows: [],
            previousExcluded: [10],
            newExcluded: [10, 555],
            isForeignWindow: { $0 == 555 }
        ))
    }

    func testAccelerateLumaGridFromCVPixelBuffer() throws {
        // Top half white, bottom half black.
        let pb = try makeBGRA(width: 128, height: 72) { _, y in
            y < 36 ? (255, 255, 255, 255) : (0, 0, 0, 255)
        }
        let grid32x18 = try XCTUnwrap(FrameChangeDetector.lumaGrid(from: pb, columns: 32, rows: 18))
        XCTAssertEqual(grid32x18.count, 32 * 18)
        XCTAssertGreaterThan(Int(grid32x18[0]), 245)
        XCTAssertGreaterThan(Int(grid32x18[7 * 32 + 15]), 245)
        XCTAssertGreaterThan(Int(grid32x18[8 * 32 + 15]), 220)
        XCTAssertLessThan(Int(grid32x18[9 * 32 + 15]), 35)
        XCTAssertLessThan(Int(grid32x18[10 * 32 + 15]), 10)
        XCTAssertLessThan(Int(grid32x18[17 * 32 + 31]), 10)

        let grid16x16 = try XCTUnwrap(FrameChangeDetector.lumaGrid(from: pb, columns: 16, rows: 16))
        XCTAssertEqual(grid16x16.count, 256)

        let bottomROI = try XCTUnwrap(FrameChangeDetector.lumaGrid(
            from: pb,
            columns: 8,
            rows: 8,
            normalizedRect: CGRect(x: 0, y: 0.6, width: 1, height: 0.4)
        ))
        XCTAssertEqual(bottomROI.count, 64)
        XCTAssertTrue(bottomROI.allSatisfy { $0 < 10 })

        let solidWhite = try makeBGRA(width: 128, height: 72) { _, _ in (255, 255, 255, 255) }
        let whiteGrid = try XCTUnwrap(FrameChangeDetector.lumaGrid(from: solidWhite, columns: 32, rows: 18))
        XCTAssertTrue(whiteGrid.allSatisfy { $0 > 245 })
    }

    func testCopyOwnedCGImagePreservesBGRAChannelsAndDoesNotPinPixelBuffer() throws {
        // Left third red, middle green, right third blue in BGRA byte order.
        let pb = try makeBGRA(width: 90, height: 30) { x, _ in
            if x < 30 { return (b: 0, g: 0, r: 255, a: 255) }
            if x < 60 { return (b: 0, g: 255, r: 0, a: 255) }
            return (b: 255, g: 0, r: 0, a: 255)
        }
        let retainBefore = CFGetRetainCount(pb)
        let cg = try XCTUnwrap(FrameChangeDetector.copyOwnedCGImage(from: pb))
        let retainAfter = CFGetRetainCount(pb)
        XCTAssertEqual(retainAfter, retainBefore, "Owned CGImage must not retain SCStream's CVPixelBuffer / IOSurface")
        XCTAssertEqual(cg.width, 90)
        XCTAssertEqual(cg.height, 30)

        let rep = NSBitmapImageRep(cgImage: cg)
        let red = try XCTUnwrap(rep.colorAt(x: 15, y: 15)?.usingColorSpace(.sRGB))
        let green = try XCTUnwrap(rep.colorAt(x: 45, y: 15)?.usingColorSpace(.sRGB))
        let blue = try XCTUnwrap(rep.colorAt(x: 75, y: 15)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(red.redComponent, 0.95)
        XCTAssertLessThan(red.blueComponent, 0.05)
        XCTAssertGreaterThan(green.greenComponent, 0.95)
        XCTAssertLessThan(green.redComponent, 0.05)
        XCTAssertGreaterThan(blue.blueComponent, 0.95)
        XCTAssertLessThan(blue.redComponent, 0.05)
    }

    /// macOS can leave a capture unanswered for half a minute and ignores being cancelled. The task must not wait with it.
    func testAStuckCaptureIsLeftBehindAtItsDeadline() async throws {
        let late = expectation(description: "the late answer is handed over, to be put away")
        let started = Date()
        do {
            _ = try await ScreenCapturePipeline.withCaptureTimeout(seconds: 0.05, label: "stuck", late: { (n: Int) in
                XCTAssertEqual(n, 7)
                late.fulfill()
            }, {
                await withCheckedContinuation { c in DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { c.resume(returning: 7) } }
            })
            XCTFail("nothing had answered yet")
        } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.7)
        await fulfillment(of: [late], timeout: 3)
        let quick = try await ScreenCapturePipeline.withCaptureTimeout(seconds: 1, label: "quick") { 3 }
        XCTAssertEqual(quick, 3)
    }

    // MARK: - Capture Scope & Private Launch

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
