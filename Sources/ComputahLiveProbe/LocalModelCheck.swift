import AppKit
import ComputahLiveCore

/// Real loopback requests, synthetic pixels, and no driver. A text assertion cannot pass.
@MainActor
enum LocalModelCheck {
    static func run(_ args: [String]) async -> Int32 {
        guard let i = args.firstIndex(of: "--check-local"), i + 2 < args.count,
              ModelProviderKind.isLocalEndpoint(args[i+1]), !args[i+2].isEmpty else {
            print("Usage: --check-local <loopback API base URL> <model ID>")
            return 1
        }
        var model = ModelConfiguration.defaultLocalCompatible
        model.endpointURL = args[i+1]
        model.modelID = args[i+2]
        model.allowNetworkTransmission = true
        if args.contains("--workflow") { return await workflow(model) }
        var passed = 0
        for slot in [0, 3, 1, 2].shuffled() {
            let result = await check(slot, model)
            print("target=\(slot) \(result)")
            if result == "hit" { passed += 1 }
        }
        print("Grounded tool calls: \(passed)/4")
        return passed == 4 ? 0 : 2
    }

    /// Keep the same browser, model history and controller across instructions.
    private static func workflow(_ model: ModelConfiguration) async -> Int32 {
        let browser = MockBrowser()
        var prefs = CompanionPreferences()
        prefs.model = model
        let ctrl = LiveCompanionController(preferences: prefs, transcriber: OfflineStubTranscriber())
        browser.attach(to: ctrl, side: 1024)
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: browser.driver()))
        guard ctrl.isLiveCapture else { return 1 }
        let tasks = [
            ("Click the search field once and type only Paris. Do not submit.", "typed(Paris)", ["click", "type_text"]),
            ("Submit that search by pressing Return once.", "results(Paris)", ["press_key"]),
            ("Now click the Settings link.", "settings", ["click"])
        ]
        var passed = 0
        for (task, expected, methods) in tasks {
            let before = browser.actions
            let start = ContinuousClock.now
            var first: Duration?
            var refused = false
            ctrl.onActionReceipt = { receipt in
                if first == nil { first = start.duration(to: .now) }
                if !receipt.ok { refused = true }
            }
            ctrl.submitOrSteerPrompt(task)
            while ctrl.isSessionRunning, ctrl.issue == nil, ctrl.pendingReview == nil,
                  start.duration(to: .now) < .seconds(40) {
                try? await Task.sleep(for: .milliseconds(20))
            }
            let reached = browser.state == expected
            let actions = Array(browser.actionLog.dropFirst(before))
            let clean = reached && actions == methods && first != nil && !refused
                && !ctrl.isSessionRunning && ctrl.issue == nil && ctrl.pendingReview == nil
            print("Driver actions", actions)
            if clean { passed += 1 }
            print("expected=\(expected) matched=\(reached) clean=\(clean) first=\(String(describing: first)) total=\(start.duration(to: .now))")
            if let issue = ctrl.issue { print(issue.title) }
            if ctrl.isSessionRunning || ctrl.issue != nil { ctrl.stopSession(); break }
        }
        ctrl.stopSession()
        await ctrl.stopLiveSession()
        let misses = browser.clickLog.filter { $0.hasPrefix("miss") }.count
        print("Workflow: \(passed)/\(tasks.count) turns. \(misses) missed clicks.")
        return passed == tasks.count && misses == 0 ? 0 : 2
    }

    private static func check(_ slot: Int, _ model: ModelConfiguration) async -> String {
        let size = CGSize(width: 640, height: 400)
        let target = CGRect(x: 64 + 320 * (slot % 2), y: 44 + 200 * (slot / 2), width: 192, height: 112)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor.blue.setFill()
        NSRect(x: target.minX, y: size.height - target.maxY, width: target.width, height: target.height).fill()
        image.unlockFocus()
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cg, maxSide: 640) else { return "image encoding failed" }

        let adapter = HTTPStreamingModelAdapter(configuration: model)
        let fixture = LiveCompanionController(transcriber: OfflineStubTranscriber())
        fixture.targetWindowBoundsCG = CGRect(origin: .zero, size: size)
        let instruction = "Click the center of the blue rectangle once. Use only the click tool."
        let coordinator = fixture.coordinator
        let revision = coordinator.steer(instruction: instruction).steeringRevision
        let observation = fixture.publishFreshFixtureObservation(jpegData: jpeg)
        let start = ContinuousClock.now
        let (events, output) = AsyncStream<String>.makeStream()
        adapter.setUpdateHandler { update in
            switch coordinator.ingest(update, liveObservation: observation) {
            case .actionReady(let action):
                guard action.kind == .click, let point = action.targetPointCG else {
                    output.yield("unexpected action")
                    return
                }
                print("Proposed point in a 640 × 400 image: \(point)")
                output.yield(target.contains(point) ? "hit" : "miss")
            default:
                if update.op == .ready { output.yield("unexpected tool") }
            }
        }
        adapter.onTaskFinished = { output.yield("no tool") }
        adapter.onServerError = { code, _ in output.yield("provider error: " + code) }
        adapter.onAuthRejected = { output.yield("authorization required") }
        let timeout = Task {
            try await Task.sleep(for: .seconds(25))
            output.finish()
        }
        await adapter.submitInstruction(instruction, observation: observation, frame: fixture.capturePipeline.mailbox.peekLatest(),
                                        deicticCrop: nil, steeringRevision: revision, displayGeneration: coordinator.displayGeneration,
                                        connectionNamespace: coordinator.connectionNamespace)
        var iterator = events.makeAsyncIterator()
        let result = await iterator.next() ?? "timeout"
        print("First result after \(start.duration(to: .now))")
        timeout.cancel()
        output.finish()
        await adapter.disconnect()
        return result
    }
}
