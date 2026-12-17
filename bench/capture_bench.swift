import AppKit
import ComputahLiveCore
import CoreGraphics
import Foundation
import ImageIO

/// Real-path screen capture benchmark comparing `ScreenCapturePipeline.captureDisplaySnapshot`
/// across builds (no mocks, no fake clocks). Every captured JPEG is independently decoded with
/// ImageIO and downsampled to 16x16 luma to verify real non-black display output.
@main
struct CaptureBench {
    struct DecodeCheck {
        let decodedOK: Bool
        let nonBlack: Bool
        let meanLuma: Double
        let decodedWidth: Int
        let decodedHeight: Int
    }

    static func verifyJPEG(_ data: Data, expectedWidth: Int, expectedHeight: Int, maxSide: Int) -> DecodeCheck {
        guard data.count > 1024,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return DecodeCheck(decodedOK: false, nonBlack: false, meanLuma: 0, decodedWidth: 0, decodedHeight: 0)
        }
        let w = img.width
        let h = img.height
        let dimsOK = w == expectedWidth && h == expectedHeight && w > 0 && h > 0 && max(w, h) <= maxSide

        let gw = 16, gh = 16
        var pixels = [UInt8](repeating: 0, count: gw * gh)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: gw,
            height: gh,
            bitsPerComponent: 8,
            bytesPerRow: gw,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return DecodeCheck(decodedOK: dimsOK, nonBlack: false, meanLuma: 0, decodedWidth: w, decodedHeight: h)
        }
        ctx.interpolationQuality = .low
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: gw, height: gh))
        let sum = pixels.reduce(0) { $0 + Int($1) }
        let mean = Double(sum) / Double(pixels.count)
        let nonBlack = pixels.contains { $0 > 4 }
        return DecodeCheck(decodedOK: dimsOK, nonBlack: nonBlack, meanLuma: mean, decodedWidth: w, decodedHeight: h)
    }

    static func parseArgs() -> (build: String, commit: String, round: Int, per: Int, scenarios: [String]) {
        var build = "after"
        var commit = "unknown"
        var round = 0
        var per = 10
        var scenarios = ["cold_first", "warm_steady", "post_action_static", "own_window_churn"]
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--build": i += 1; if i < args.count { build = args[i] }
            case "--commit": i += 1; if i < args.count { commit = args[i] }
            case "--round": i += 1; if i < args.count { round = Int(args[i]) ?? 0 }
            case "--per": i += 1; if i < args.count { per = Int(args[i]) ?? 10 }
            case "--scenarios": i += 1; if i < args.count { scenarios = args[i].split(separator: ",").map(String.init) }
            default: break
            }
            i += 1
        }
        return (build, commit, round, per, scenarios)
    }

    static func isoNow() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date())
    }

    static func csvEscape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") {
            return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return s
    }

    static func emit(
        build: String,
        commit: String,
        round: Int,
        scenario: String,
        trial: Int,
        ok: Bool,
        ms: Double,
        bytes: Int,
        width: Int,
        height: Int,
        decodedOK: Bool,
        nonBlack: Bool,
        meanLuma: Double,
        error: String
    ) {
        let fields = [
            isoNow(),
            build,
            commit,
            String(round),
            scenario,
            String(trial),
            ok ? "1" : "0",
            String(format: "%.3f", ms),
            String(bytes),
            String(width),
            String(height),
            decodedOK ? "1" : "0",
            nonBlack ? "1" : "0",
            String(format: "%.2f", meanLuma),
            csvEscape(error)
        ]
        print(fields.joined(separator: ","))
        fflush(stdout)
    }

    static func runOne(
        pipeline: ScreenCapturePipeline,
        displayID: CGDirectDisplayID,
        maxSide: Int,
        minFrameNS: UInt64,
        build: String,
        commit: String,
        round: Int,
        scenario: String,
        trial: Int
    ) async {
        let t0 = LiveClock.monotonicNanoseconds()
        do {
            let shot = try await pipeline.captureDisplaySnapshot(
                displayID: displayID,
                maxSide: maxSide,
                keepingOwnWindows: [],
                minFrameNS: minFrameNS,
                quality: 0.72
            )
            let ms = LiveClock.elapsedMilliseconds(since: t0)
            let check = verifyJPEG(shot.jpegData, expectedWidth: shot.width, expectedHeight: shot.height, maxSide: maxSide)
            let ok = check.decodedOK && check.nonBlack
            let err = ok ? "" : "verify failed decoded=\(check.decodedOK) nonBlack=\(check.nonBlack) dims=\(check.decodedWidth)x\(check.decodedHeight)"
            emit(
                build: build, commit: commit, round: round, scenario: scenario, trial: trial,
                ok: ok, ms: ms, bytes: shot.jpegData.count, width: shot.width, height: shot.height,
                decodedOK: check.decodedOK, nonBlack: check.nonBlack, meanLuma: check.meanLuma, error: err
            )
        } catch {
            let ms = LiveClock.elapsedMilliseconds(since: t0)
            emit(
                build: build, commit: commit, round: round, scenario: scenario, trial: trial,
                ok: false, ms: ms, bytes: 0, width: 0, height: 0,
                decodedOK: false, nonBlack: false, meanLuma: 0, error: error.localizedDescription
            )
        }
    }

    static func main() async {
        // Register as an accessory app (no Dock icon, no focus steal) so SCShareableContent can identify our process.
        await MainActor.run {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
        }

        let cfg = parseArgs()
        let displayID = CGMainDisplayID()
        let maxSide = 1280

        guard CGPreflightScreenCaptureAccess() else {
            fputs("error: Screen Recording permission not granted\n", stderr)
            exit(2)
        }

        for scenario in cfg.scenarios {
            switch scenario {
            case "cold_first":
                let pipeline = ScreenCapturePipeline()
                await runOne(
                    pipeline: pipeline, displayID: displayID, maxSide: maxSide, minFrameNS: 0,
                    build: cfg.build, commit: cfg.commit, round: cfg.round, scenario: scenario, trial: 0
                )
                await pipeline.stop()

            case "warm_steady":
                let pipeline = ScreenCapturePipeline()
                // Warm up the stream once before timing steady-state calls.
                _ = try? await pipeline.captureDisplaySnapshot(displayID: displayID, maxSide: maxSide, keepingOwnWindows: [], minFrameNS: 0, quality: 0.72)
                for t in 0..<cfg.per {
                    try? await Task.sleep(nanoseconds: 25_000_000)
                    await runOne(
                        pipeline: pipeline, displayID: displayID, maxSide: maxSide, minFrameNS: 0,
                        build: cfg.build, commit: cfg.commit, round: cfg.round, scenario: scenario, trial: t
                    )
                }
                await pipeline.stop()

            case "post_action_static":
                let pipeline = ScreenCapturePipeline()
                _ = try? await pipeline.captureDisplaySnapshot(displayID: displayID, maxSide: maxSide, keepingOwnWindows: [], minFrameNS: 0, quality: 0.72)
                for t in 0..<cfg.per {
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    let minFrameNS = LiveClock.monotonicNanoseconds()
                    await runOne(
                        pipeline: pipeline, displayID: displayID, maxSide: maxSide, minFrameNS: minFrameNS,
                        build: cfg.build, commit: cfg.commit, round: cfg.round, scenario: scenario, trial: t
                    )
                }
                await pipeline.stop()

            case "own_window_churn":
                // Create a tiny offscreen/transparent window so WindowServer lists our process in
                // SCShareableContent.applications, matching ComputahLive.app's real overlay process.
                let anchorWindow: NSWindow = await MainActor.run {
                    let w = NSWindow(
                        contentRect: NSRect(x: 0, y: 0, width: 4, height: 4),
                        styleMask: .borderless,
                        backing: .buffered,
                        defer: false
                    )
                    w.isOpaque = false
                    w.backgroundColor = .clear
                    w.alphaValue = 0.01
                    w.ignoresMouseEvents = true
                    w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
                    w.orderBack(nil)
                    return w
                }
                let anchorID = await MainActor.run { CGWindowID(anchorWindow.windowNumber) }
                let pipeline = ScreenCapturePipeline()
                pipeline.setExcludedWindowNumbers([anchorID])
                _ = try? await pipeline.captureDisplaySnapshot(displayID: displayID, maxSide: maxSide, keepingOwnWindows: [], minFrameNS: 0, quality: 0.72)
                for t in 0..<cfg.per {
                    try? await Task.sleep(nanoseconds: 25_000_000)
                    // Simulate an own-process overlay/label/widget window ID being added or retired.
                    let syntheticOwnID = CGWindowID(900_000 + cfg.round * 100 + t)
                    pipeline.setExcludedWindowNumbers([anchorID, syntheticOwnID])
                    await runOne(
                        pipeline: pipeline, displayID: displayID, maxSide: maxSide, minFrameNS: 0,
                        build: cfg.build, commit: cfg.commit, round: cfg.round, scenario: scenario, trial: t
                    )
                }
                await pipeline.stop()
                await MainActor.run { anchorWindow.orderOut(nil) }

            default:
                fputs("error: unknown scenario \(scenario)\n", stderr)
                exit(2)
            }
        }
    }
}
