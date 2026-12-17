import AppKit
import ApplicationServices
import ComputahLiveCore
import CoreGraphics
import Foundation

/// Real-app open/switch check for TextEdit, Safari, and Finder on the Built-in Retina Display.
/// Never touches external displays, restores the cursor on exit, and closes only windows it opened.
@main @MainActor
struct NavRealAppCheck {
    struct TrialResult {
        let app: String
        let trial: Int
        let receiptOK: Bool
        let frontmostOK: Bool
        let frontWindowOK: Bool
        let zTopOK: Bool
        let elapsedMS: Double
        let refusal: String?
        let message: String?

        var passed: Bool { receiptOK && frontmostOK && frontWindowOK && zTopOK }
    }

    static func main() async {
        do {
            try await run()
        } catch {
            fputs("NavRealAppCheck error: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func currentCursor() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    private static func restoreCursor(_ pt: CGPoint?) {
        guard let pt else { return }
        CGWarpMouseCursorPosition(pt)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private static func builtinDisplay() -> (id: CGDirectDisplayID, bounds: CGRect)? {
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID,
                  CGDisplayIsBuiltin(id) != 0 else { continue }
            return (id, CGDisplayBounds(id))
        }
        return nil
    }

    private static func onScreenStandardWindowIDs(pid: UInt32, on displayBounds: CGRect) -> [UInt64] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var ids: [UInt64] = []
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? Int, UInt32(owner) == pid,
                  let num = w[kCGWindowNumber as String] as? Int,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  width > 90, height > 90 else { continue }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            if rect.intersects(displayBounds) {
                ids.append(UInt64(num))
            }
        }
        return ids
    }

    private static func topmostStandardWindowPID(on displayBounds: CGRect, ignoring ownPID: UInt32) -> UInt32? {
        let passThrough: Set<String> = [
            "Window Server", "Dock", "SystemUIServer", "Control Center", "Notification Center",
            "NotificationCenter", "ControlCenter", "WindowManager", "screencaptureui", "Screenshot"
        ]
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? Int,
                  UInt32(owner) != ownPID,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  width > 90, height > 90 else { continue }
            let ownerName = w[kCGWindowOwnerName as String] as? String ?? ""
            if passThrough.contains(ownerName) { continue }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            if displayBounds.contains(center) {
                return UInt32(owner)
            }
        }
        return nil
    }

    private static func runningPID(named name: String) -> UInt32? {
        NSWorkspace.shared.runningApplications
            .first { $0.activationPolicy == .regular && !$0.isTerminated && $0.localizedName == name }
            .map { UInt32($0.processIdentifier) }
    }

    @discardableResult
    private static func runOSAScript(_ source: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func ensureLaptopWindow(for app: String, displayBounds: CGRect, slotIndex: Int) async -> (pid: UInt32, createdWindow: Bool)? {
        if let pid = runningPID(named: app), !onScreenStandardWindowIDs(pid: pid, on: displayBounds).isEmpty {
            return (pid, false)
        }
        let x = Int(displayBounds.minX) + 120 + slotIndex * 60
        let y = Int(displayBounds.minY) + 100 + slotIndex * 50
        let r = x + 760
        let b = y + 520
        switch app {
        case "TextEdit":
            _ = runOSAScript("""
            tell application "TextEdit"
                make new document
                set bounds of front window to {\(x), \(y), \(r), \(b)}
            end tell
            """)
        case "Safari":
            _ = runOSAScript("""
            tell application "Safari"
                make new document with properties {URL:"about:blank"}
                set bounds of front window to {\(x), \(y), \(r), \(b)}
            end tell
            """)
        case "Finder":
            _ = runOSAScript("""
            tell application "Finder"
                make new Finder window
                set bounds of front window to {\(x), \(y), \(r), \(b)}
            end tell
            """)
        default:
            break
        }
        for _ in 0..<40 {
            if let pid = runningPID(named: app), !onScreenStandardWindowIDs(pid: pid, on: displayBounds).isEmpty {
                return (pid, true)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private static func closeCreatedWindow(for app: String) {
        switch app {
        case "TextEdit":
            _ = runOSAScript("tell application \"TextEdit\" to close front window saving no")
        case "Safari":
            _ = runOSAScript("tell application \"Safari\" to close front window")
        case "Finder":
            _ = runOSAScript("tell application \"Finder\" to close front window")
        default:
            break
        }
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
        return sorted[idx]
    }

    private static func run() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        guard AXIsProcessTrusted() else {
            fputs("Accessibility permission is required.\n", stderr)
            exit(2)
        }
        guard let builtin = builtinDisplay() else {
            fputs("Built-in Retina Display not found.\n", stderr)
            exit(2)
        }

        let trialsPerApp = Int(ProcessInfo.processInfo.environment["TRIALS_PER_APP"] ?? "20") ?? 20
        let apps = ["TextEdit", "Safari", "Finder"]
        let savedCursor = currentCursor()
        var createdApps: [String] = []
        defer {
            for app in createdApps {
                closeCreatedWindow(for: app)
            }
            restoreCursor(savedCursor)
        }

        var pids: [String: UInt32] = [:]
        for (i, app) in apps.enumerated() {
            guard let info = await ensureLaptopWindow(for: app, displayBounds: builtin.bounds, slotIndex: i) else {
                fputs("Failed to ensure a laptop-display window for \(app)\n", stderr)
                exit(3)
            }
            pids[app] = info.pid
            if info.createdWindow {
                createdApps.append(app)
            }
        }

        let driverURL: URL
        if let envBin = ProcessInfo.processInfo.environment["COMPUTAH_BINARY"],
           FileManager.default.isExecutableFile(atPath: envBin) {
            driverURL = URL(fileURLWithPath: envBin)
        } else if let found = ComputahProcessClient.locateBinary() {
            driverURL = found
        } else {
            fputs("computah driver binary not found; set COMPUTAH_BINARY.\n", stderr)
            exit(4)
        }

        var prefs = CompanionPreferences()
        prefs.model = .defaultOfflineRehearsal
        prefs.preferForegroundControl = true
        let ctrl = AppLaunch.makeController(prefs, key: nil)
        let syntheticJPEG = FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40)
            .flatMap { FrameChangeDetector.encodeJPEG(cgImage: $0) } ?? Data()
        ctrl.displayForNewTask = { builtin.id }
        ctrl.displayScreenshotProvider = { _ in
            (syntheticJPEG, Int(builtin.bounds.width), Int(builtin.bounds.height), builtin.bounds)
        }

        let client = ComputahProcessClient(binaryURL: driverURL)
        await ctrl.startLiveSession(driver: client)
        defer {
            Task { @MainActor in await ctrl.stopLiveSession() }
        }
        guard ctrl.isLiveCapture else {
            fputs("Failed to start live computah driver.\n", stderr)
            exit(5)
        }

        let initialObs = try await ctrl.observeScreen(displayID: builtin.id).observation
        let ownPID = UInt32(ProcessInfo.processInfo.processIdentifier)

        // Start from Finder so trial 1 (TextEdit) is always a genuine cross-app switch.
        if let finderApp = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == "Finder" }) {
            finderApp.activate()
            try? await Task.sleep(for: .milliseconds(150))
        }

        var results: [TrialResult] = []
        var seq: UInt64 = 1

        for trial in 1...trialsPerApp {
            for app in apps {
                guard let targetPID = pids[app] else { continue }
                let callID = "nav-\(app)-\(trial)"
                let obs = ctrl.coordinator.latestObservation ?? initialObs
                let startNS = LiveClock.monotonicNanoseconds()

                let receipt: ComputahActionReceipt = await withCheckedContinuation { cont in
                    var resumed = false
                    ctrl.onActionReceipt = { r in
                        guard !resumed, r.toolCallID == callID else { return }
                        resumed = true
                        cont.resume(returning: r)
                    }
                    let update = CommandUpdate(
                        connectionNamespace: ctrl.coordinator.connectionNamespace,
                        sequenceID: seq,
                        commandID: callID,
                        op: .ready,
                        kind: .openApp,
                        sourceFrameID: obs.frameID,
                        steeringRevision: ctrl.coordinator.steeringRevision,
                        displayGeneration: ctrl.coordinator.displayGeneration,
                        payload: CommandPayload(text: app, toolCallID: callID)
                    )
                    seq += 1
                    ctrl.handleIncomingUpdate(update)
                }

                let wallMS = LiveClock.elapsedMilliseconds(since: startNS)
                let frontmostPID = NSWorkspace.shared.frontmostApplication.map { UInt32($0.processIdentifier) }
                let frontmostOK = frontmostPID == targetPID
                let frontWindowOK = LiveCompanionController.windowServerFrontWindow(pid: targetPID) != nil
                let zTopPID = topmostStandardWindowPID(on: builtin.bounds, ignoring: ownPID)
                let zTopOK = zTopPID == targetPID

                results.append(TrialResult(
                    app: app,
                    trial: trial,
                    receiptOK: receipt.ok,
                    frontmostOK: frontmostOK,
                    frontWindowOK: frontWindowOK,
                    zTopOK: zTopOK,
                    elapsedMS: receipt.elapsedMS > 0 ? receipt.elapsedMS : wallMS,
                    refusal: receipt.refusalCode,
                    message: receipt.message
                ))
            }
        }

        await ctrl.stopLiveSession()

        print("=== NavRealAppCheck (Built-in Retina Display id=\(builtin.id), \(trialsPerApp) trials/app) ===")
        for app in apps {
            let sub = results.filter { $0.app == app }
            let passed = sub.filter(\.passed).count
            let times = sub.map(\.elapsedMS).sorted()
            let mean = times.reduce(0, +) / Double(max(1, times.count))
            print(String(format: "%-10s %2d/%2d passed | p50=%5.1fms p95=%5.1fms max=%5.1fms mean=%5.1fms",
                         (app as NSString).utf8String!, passed, sub.count,
                         percentile(times, 0.50), percentile(times, 0.95), times.last ?? 0, mean))
            let fails = sub.filter { !$0.passed }
            if !fails.isEmpty {
                for f in fails.prefix(5) {
                    print("   FAIL trial \(f.trial): receiptOK=\(f.receiptOK) frontmost=\(f.frontmostOK) frontWin=\(f.frontWindowOK) zTop=\(f.zTopOK) refusal=\(f.refusal ?? "none") ms=\(String(format: "%.1f", f.elapsedMS))")
                }
            }
        }
        let totalPassed = results.filter(\.passed).count
        let allTimes = results.map(\.elapsedMS).sorted()
        let allMean = allTimes.reduce(0, +) / Double(max(1, allTimes.count))
        print(String(format: "TOTAL      %2d/%2d passed | p50=%5.1fms p95=%5.1fms max=%5.1fms mean=%5.1fms",
                     totalPassed, results.count,
                     percentile(allTimes, 0.50), percentile(allTimes, 0.95), allTimes.last ?? 0, allMean))
        if totalPassed < results.count {
            exit(1)
        }
    }
}
