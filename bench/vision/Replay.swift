// Appended to a scratch copy of MediaPipelines.swift for private member access.
private extension WarmDisplayStream {
    func deliver(_ status: SCFrameStatus, _ pixels: CVPixelBuffer?, _ ptsNS: UInt64) {
// DELIVERY
    }

    static func fixture(_ size: CGSize, id: UInt32 = 41, app: Bool = true) -> WarmDisplayStream {
        WarmDisplayStream(displayID: id, boundsCG: CGRect(origin: .zero, size: size),
            width: Int(size.width), height: Int(size.height), maxSide: 1280, excludedIDs: [90],
            keepingOwnWindows: [91], effectiveKeptOwn: [91], usesAppLevelExclusion: app)
    }

    func accepts(_ id: UInt32 = 41, excluded: Set<UInt32> = [90], keep: Set<UInt32> = [91],
                 visible: Bool = false) -> Bool {
        matches(displayID: id, maxSide: 1280, excludedIDs: excluded,
                keepingOwnWindows: keep, hasOwnVisibleWindows: { visible })
    }
}

private struct WarmRoute {
    let warmStream: WarmDisplayStream?
    let stateLock = NSLock()
    let ownPID: pid_t = 0
    static func hasOwnVisibleWindows(ownPID: pid_t) -> Bool { fail("unexpected window query") }
    func scheduleWarmStreamTimers() {} // No compositor, stream timer or device in replay.

    func read(_ minFrameNS: UInt64, displayID: UInt32 = 41, restricted: Bool = false,
              excludedIDs: Set<UInt32> = [90], keepingOwnWindows: Set<UInt32> = [91],
              maxSide: Int = 1280, quality: Double = 0.72) async -> DisplaySnapshot? {
// WARM
        return nil
    }
}

private func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data(("FAIL " + reason + "\n").utf8))
    exit(1)
}

private final class Registration {
    struct Mail { let mailbox = LatestFrameMailbox() }
    let capturePipeline = Mail()
    let coordinator = LiveSessionCoordinator()
    var nextScreenFrameID: UInt64 = 0
    var lastScreenGrid: LumaGrid?
    var latestFrameCGImage: CGImage?
    let primaryDisplayHeight: CGFloat
    init(_ height: CGFloat) { primaryDisplayHeight = height }
    func deskMap(windows: [ComputahWindowInfo], shownDisplayID: UInt32) -> String { "Display 41, Fixture" }
    func register(_ shot: DisplaySnapshot) -> (Observation, CapturedFrame) {
        registerScreenshot(shot.jpegData, size: CGSize(width: shot.width, height: shot.height), windowID: 41,
            title: "Fixture", boundsCG: shot.boundsCG, displayID: 41, scale: 1,
            snapshotPrefix: "screen-41", windows: [], deskMapDisplayID: 41)
    }
// REGISTER
}

// Written once before the response stream yields and read after the ready update.
private final class ReplayTransport: LiveHTTPStreamTransport, @unchecked Sendable {
    var sent: UInt64 = 0
    var body = Data()
    func stream(request: URLRequest) async throws -> HTTPStreamResponse {
        sent = ticks()
        guard body.isEmpty, request.httpMethod == "POST", request.url?.host == "fixture.invalid",
              let data = request.httpBody, !data.isEmpty else { fail("unexpected transport request") }
        body = data
        return HTTPStreamResponse(statusCode: 200, contentType: "text/event-stream", lines: AsyncThrowingStream { stream in
            stream.yield(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"click-1","function":{"name":"click","arguments":"{\"x\":0.5,\"y\":0.5}"}}]}}]}"#)
            stream.yield("data: [DONE]")
            stream.finish()
        })
    }

    func verify(_ jpeg: Data) throws {
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        guard let messages = json?["messages"] as? [[String: Any]], messages.count == 2,
              let parts = messages.last?["content"] as? [[String: Any]], parts.count == 2,
              let url = (parts.last?["image_url"] as? [String: String])?["url"],
              url == "data:image/jpeg;base64," + jpeg.base64EncodedString() else { fail("wrong encoded screenshot") }
    }
}

private final class Click: @unchecked Sendable {
    var end: UInt64 = 0
    func clicked(_ name: String) {
        let now = ticks()
        guard end == 0, name == "point" else { fail("unexpected click") }
        end = now
    }
}

@main private enum Replay {
    static func main() async throws {
        let mode = CommandLine.arguments[1]
        let held = mode == "held"
        let w = held ? 1178 : 1280, h = held ? 736 : 800
        let size = CGSize(width: w, height: h)
        let frames = (0...6).map { frame(w, h, $0, held ? 716 : 91) }
        let roi = held ? CGRect(x: 0.24, y: 0.19, width: 0.71, height: 0.68) : region
        if mode == "edges" { await edges(size, frames); return }
        if mode == "profile" { profile(frames); return }
        guard ["fresh","idle","held"].contains(mode) else { fail("unknown mode") }
        let env = ProcessInfo.processInfo.environment
        let output = URL(fileURLWithPath: env["BENCH_OUT_FILE"]!)
        let stream = WarmDisplayStream.fixture(size)
        let route = WarmRoute(warmStream: stream)
        var bytes = Data()
        var records = [[String: UInt64]]()
        // Prime the production caches with an unmeasured first click, even in fresh mode.
        for (i, change) in [0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0].enumerated() {
            let pts = UInt64(1000 + i * 8)
            let idle = mode == "idle" && i > 0
            let fixture = Registration(size.height)
            let coordinator = fixture.coordinator
            let transport = ReplayTransport()
            let adapter = HTTPStreamingModelAdapter(configuration: ModelConfiguration(provider: .customCompatible,
                modelID: "replay", endpointURL: "https://fixture.invalid/v1"), transport: transport)
            let driver = FixtureComputahDriver(), click = Click()
            driver.onButtonClicked = { click.clicked($0) }
            let (actions, sink) = AsyncStream<ValidatedActionProposal>.makeStream()
            adapter.onServerError = { code, _ in fail(code) }
            adapter.setUpdateHandler { update in
                switch coordinator.ingest(update) {
                case .previewUpdated: break
                case .actionReady(let proposal): sink.yield(proposal); sink.finish()
                default: fail("unexpected coordinator result")
                }
            }
            guard let delay = Double(env["VISION_DELAY_MS"] ?? "0"), (0...5000).contains(delay)
            else { fail("invalid calibration delay") }
            let start = ticks()
            stream.deliver(idle ? .idle : .complete, idle ? nil : frames[change], pts)
            guard let shot = await route.read(pts) else { fail("warm miss") }
            let captured = ticks()
            let (obs, frame) = fixture.register(shot)
            let registered = ticks()
            if i == 1 && delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e6)) }
            await adapter.submitInstruction("Click the center", observation: obs, frame: frame, deicticCrop: nil,
                steeringRevision: coordinator.steeringRevision, displayGeneration: coordinator.displayGeneration,
                connectionNamespace: coordinator.connectionNamespace)
            var it = actions.makeAsyncIterator()
            guard let action = await it.next() else { fail("no proposal") }
            let ready = ticks()
            guard stream.matchesDisplay(41),
                  let grid = stream.latestROILumaGrid(normalizedRect: roi, columns: 64, rows: 48) else { fail("no region") }
            let baseline = ticks()
            let receipt = await driver.execute(proposal: action, liveObservation: obs, coordinator: coordinator)
            guard receipt.ok, receipt.toolCallID == "click-1", click.end >= baseline, driver.totalActionsDispatched == 1,
                  action.kind == .click, action.targetPointCG == CGPoint(x: w/2, y: h/2),
                  action.sourceObservation == obs, shot.captureMonotonicNS == pts, grid.monotonicNS == pts,
                  grid.grid.count == 3072, let cells = fixture.lastScreenGrid?.cells, cells.count == 10240,
                  fixture.latestFrameCGImage?.width == w, fixture.latestFrameCGImage?.height == h,
                  fixture.capturePipeline.mailbox.peekLatest()?.jpegData == shot.jpegData else { fail("invalid turn \(i)") }
            try transport.verify(shot.jpegData)
            await adapter.disconnect()
            if i == 0 { continue }
            bytes.append(transport.body)
            bytes.append(contentsOf: grid.grid)
            bytes.append(contentsOf: cells)
            withUnsafeBytes(of: pts.littleEndian) { bytes.append(contentsOf: $0) }
            records.append(["turn": UInt64(i), "frame": UInt64(idle ? 0 : change), "pts": pts,
                "jpeg": UInt64(shot.jpegData.count), "body": UInt64(transport.body.count),
                "snapshot": captured-start, "register": registered-captured, "request": transport.sent-registered,
                "response": ready-transport.sent, "roi": baseline-ready, "dispatch": click.end-baseline,
                "total": click.end-start])
        }
        await stream.stop()
        if env["VISION_CORRUPT"] != nil { bytes[0] ^= 1 }
        let log = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            .appendingPathComponent(output.lastPathComponent + ".json")
        try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys]).write(to: log)
        if output.lastPathComponent.hasPrefix("warm_") {
            try bytes.write(to: log.deletingPathExtension())
        }
        try bytes.write(to: output)
    }

    static func profile(_ frames: [CVPixelBuffer]) {
        for i in 0..<36 {
            let pb = frames[i % frames.count]
            let a = ticks()
            let cg = FrameChangeDetector.copyOwnedCGImage(from: pb)!
            let b = ticks()
            let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cg, maxSide: 1280, quality: 0.72)!
            let c = ticks()
            let grid1 = FrameChangeDetector.lumaGrid(from: pb, columns: 32, rows: 18)!
            let grid2 = FrameChangeDetector.lumaGrid(from: pb, columns: 16, rows: 16)!
            let d = ticks()
            print(i,b-a,c-b,d-c,jpeg.count,grid1[0],grid2[0])
        }
    }

    static func edges(_ size: CGSize, _ frames: [CVPixelBuffer]) async {
        let s = WarmDisplayStream.fixture(size)
        let route = WarmRoute(warmStream: s)
        let other = WarmDisplayStream.fixture(size, id: 42, app: false)
        guard s.accepts(), !s.accepts(42), !s.accepts(keep: []), !s.accepts(excluded: [90,91]),
              other.accepts(42), !other.accepts(42, excluded: []), !other.accepts(42, visible: true)
        else { fail("display or privacy policy") }
        s.deliver(.idle, nil, 99)
        guard s.latestROILumaGrid(normalizedRect: region, columns: 64, rows: 48) == nil else { fail("phantom pixels") }
        var oldJPEG: Data?
        for (index, pts, confirmed) in [(0,100,100),(1,100,100),(4,80,100),(2,140,140)] {
            let pb = frames[index]
            s.deliver(.complete, pb, UInt64(pts))
            guard let shot = await route.read(UInt64(confirmed)) else { fail("warm miss") }
            let expected = FrameChangeDetector.encodeJPEG(cgImage: FrameChangeDetector.copyOwnedCGImage(from: pb)!,
                                                           maxSide: 1280, quality: 0.72)!
            guard shot.jpegData == expected, shot.captureMonotonicNS == UInt64(confirmed), oldJPEG != expected
            else { fail("replacement JPEG or time at \(index)") }
            oldJPEG = expected
            for rect in [region, CGRect(x: 0.45, y: 0.4, width: 0.3, height: 0.5)] {
                guard let grid = s.latestROILumaGrid(normalizedRect: rect, columns: 64, rows: 48),
                      grid.monotonicNS == UInt64(confirmed),
                      grid.grid == FrameChangeDetector.lumaGrid(from: pb, columns: 64, rows: 48, normalizedRect: rect)
                else { fail("wrong region at \(index)") }
            }
            guard let full = await s.latestSnapshot(minFrameNS: 0, waitMS: 0, maxSide: 1280, quality: 0.72),
                  full.jpegData == expected,
                  full.lumaGrid32x18 == FrameChangeDetector.lumaGrid(from: pb, columns: 32, rows: 18),
                  full.lumaGrid16x16 == FrameChangeDetector.lumaGrid(from: pb, columns: 16, rows: 16)
            else { fail("full snapshot lost grids") }
        }
        s.deliver(.idle, nil, 160)
        guard await route.read(160, displayID: 42) == nil,
              await route.read(160, restricted: true) == nil,
              await route.read(160, excludedIDs: [90,91]) == nil,
              await route.read(160, keepingOwnWindows: []) == nil,
              await route.read(160, maxSide: 960) == nil,
              let again = await route.read(160), again.captureMonotonicNS == 160, again.jpegData == oldJPEG,
              s.latestROILumaGrid(normalizedRect: region, columns: 64, rows: 48)?.monotonicNS == 160
        else { fail("idle confirmation") }
        guard let alternate = await route.read(160, quality: 0.4), alternate.jpegData != oldJPEG,
              let restored = await route.read(160), restored.jpegData == oldJPEG else { fail("wrong quality cache hit") }
        print("JPEG request grid counts", restored.lumaGrid32x18.count, restored.lumaGrid16x16.count)
        await s.stop()
        await other.stop()
        guard await route.read(160) == nil, !s.accepts(), !s.matchesDisplay(41),
              s.latestROILumaGrid(normalizedRect: region, columns: 64, rows: 48) == nil,
              await s.latestSnapshot(minFrameNS: 0, waitMS: 0, maxSide: 1280, quality: 0.72) == nil
        else { fail("stale after stop") }
        print("PASS display, exclusions, visible own window, idle, replacement, ROI, full grids, stop")
    }
}
