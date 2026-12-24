import AppKit
import SwiftUI
import Foundation
@testable import ClankerCore

/// Turns that asked the model for a reply (not warm-ups or preloads) sent on the mock socket.
func modelTurnCount(_ ws: MockLiveWebSocketTransport) -> Int {
    ws.sentJSONObjects().filter { ($0["type"] as? String) == "response.create" && ($0["generate"] as? Bool) != false }.count
}

/// A call's result has gone back to the model on the mock socket.
func answered(_ ws: MockLiveWebSocketTransport, _ callID: String) -> Bool {
    ws.sentJSONObjects().contains { (($0["input"] as? [[String: Any]]) ?? []).contains { ($0["call_id"] as? String) == callID } }
}

/// Starts a task and waits until its first turn went out. A reply played before that would be grounded on
/// no turn at all, which the product can't produce, and the controller rightly drops it.
@MainActor
func startTask(_ ctrl: LiveCompanionController, _ text: String, on ws: MockLiveWebSocketTransport) async {
    let before = modelTurnCount(ws)
    ctrl.submitOrSteerPrompt(text)
    _ = await waitUntil(5) { modelTurnCount(ws) > before }
}

/// Time that moves only when a test moves it. Work scheduled on it runs, in order, as it passes.
@MainActor
final class SteppedClock {
    private(set) var now = 1_000.0
    private var pending: [(due: Double, work: () -> Void)] = []

    func after(_ delay: Double, _ work: @escaping () -> Void) { pending.append((now + delay, work)) }

    func advance(_ seconds: Double, step: Double = 0.01, _ each: () -> Void = {}) {
        let end = now + seconds
        while now < end - 1e-9 {
            now = min(end, now + step)
            while let i = pending.indices.filter({ pending[$0].due <= now + 1e-9 }).min(by: { pending[$0].due < pending[$1].due }) {
                pending.remove(at: i).work()
            }
            each()
        }
    }
}

/// How tall a view is at a width, laid out by AppKit as it is in the app.
@MainActor
func laidOutHeight(_ view: some View, width: CGFloat) -> CGFloat {
    NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true)).fittingSize.height
}

extension LiveCompanionController {
    /// Every action receipt from now on.
    func receipts() -> TestBox<[ComputahActionReceipt]> {
        let all = TestBox([ComputahActionReceipt]())
        onActionReceipt = { receipt in all.mutate { $0.append(receipt) } }
        return all
    }
}

extension FrameChangeDetector {
    /// A picture with a pattern in it; another seed, another picture.
    static func makeSyntheticCGImage(width: Int = 320, height: Int = 200, seed: UInt8 = 42) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                pixels[idx] = UInt8((x + Int(seed)) & 0xFF)
                pixels[idx + 1] = UInt8((y + Int(seed)) & 0xFF)
                pixels[idx + 2] = UInt8(((x ^ y) + Int(seed)) & 0xFF)
                pixels[idx + 3] = 255
            }
        }
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
