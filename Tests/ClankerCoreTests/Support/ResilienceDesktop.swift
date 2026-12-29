import CoreGraphics
import CoreText
import Foundation
@testable import ClankerCore

// A pair of editable forms behind the real process client's wire protocol. Only
// lease IDs, clicked coordinates and typed bytes determine the resulting fields.
struct ResilienceDesktop {
    typealias JSON = [String: Any]
    let names: [String]
    var width = 1000
    var sheet = false
    var front = 0
    var fields = Array(repeating: Array(repeating: "", count: 2), count: 2)
    var selection = [Int: Int]()
    var effects = [String]()
    var attempts = [String]()
    var leases = [String: Int]()
    var snapshots = [String: String]()
    var serial = 0
    var holdNextAction = false
    var delayed = [JSON]()

    init(names: [String]) { self.names = names }

    private func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> [String: Int] {
        ["x": x, "y": y, "width": w, "height": h]
    }

    private func bounds(_ id: Int) -> [String: Int] {
        id == 2 ? rect(60, 120, 300, 160) : rect(20 + id * 500, 20, 440, 480)
    }

    static func pid(_ id: Int) -> UInt32 { id == 1 ? 800002 : 800001 }

    private func app(_ id: Int) -> JSON {
        ["app_id": "test.form.\(id)", "name": names[id], "pid": Self.pid(id),
         "active": front == id, "hidden": false]
    }

    private func window(_ id: Int) -> JSON {
        ["window_id": id + 10, "pid": Self.pid(id), "title": id == 2 ? "Review" : names[id],
         "bounds": bounds(id), "layer": 0, "on_screen": true, "minimized": false,
         "selectable": true, "focused": sheet ? id == 2 : id == front]
    }

    private static let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
    private struct ImageKey: Equatable {
        let width: Int
        let sheet: Bool
        let selection: [Int: Int]
        let fields: [[String]]
    }
    private var cachedImage: (key: ImageKey, data: Data)?

    mutating func cachedJPEG() -> Data? {
        let key = ImageKey(width: width, sheet: sheet, selection: selection, fields: fields)
        if let cached = cachedImage, cached.key == key { return cached.data }
        guard let data = image() else { return nil }
        cachedImage = (key, data)
        return data
    }

    func image(scale: CGFloat = 0.5) -> Data? {
        let pw = max(1, Int((CGFloat(width) * scale).rounded())), ph = Int((540 * scale).rounded())
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        func paint(_ id: Int, _ offset: Int, _ height: Int, _ shade: CGFloat, _ text: String) {
            let box = bounds(id)
            let x = box["x"]!, y = 540 - box["y"]! - offset - height
            ctx.setFillColor(gray: shade, alpha: 1)
            ctx.fill(CGRect(x: x, y: y, width: box["width"]!, height: height))
            ctx.textPosition = CGPoint(x: x + 10, y: y + 10)
            let line = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): Self.font
            ])
            CTLineDraw(CTLineCreateWithAttributedString(line), ctx)
        }
        for app in fields.indices {
            for row in fields[app].indices {
                paint(app, row * 80, 76, selection[app] == row ? 0.72 : 1,
                      "\(names[app]) \(row + 1)   \(fields[app][row])")
            }
        }
        if sheet { paint(2, 0, 160, 0.55, "Review required") }
        return ctx.makeImage().flatMap { FrameChangeDetector.encodeJPEG(cgImage: $0, maxSide: pw) }
    }

    private mutating func act(_ p: JSON) -> JSON {
        let lease = p["lease_id"] as? String ?? ""
        let snap = p["snapshot_id"] as? String ?? ""
        let kind = p["kind"] as? JSON ?? [:]
        let action = kind["action"] as? String ?? ""
        let text = kind["text"] as? String ?? ""
        attempts.append("\(lease) \(action) \(text)")
        let result: JSON = ["snapshot_id": snap, "lease_id": lease, "generation": 1, "delivery_mode": "background",
                            "effect": "confirmed", "evidence": [], "elapsed_ms": 1]
        func refused(_ code: String) -> JSON {
            result.merging(["effect": "refused", "code": code, "reason": "input blocked"]) { $1 }
        }
        guard let app = leases[lease], snapshots[snap] == lease, p["delivery_mode"] as? String == "background"
        else { return refused("invalid_action") }
        if app == 2 || (sheet && app == 0) { return refused("covered_target") }
        if action == "click", let point = kind["target"] as? JSON,
           let x = point["x"] as? Double, let y = point["y"] as? Double,
           (0..<440).contains(x), (0..<480).contains(y) {
            let row = Int(y) / 80
            guard row < fields[app].count else { return refused("invalid_action") }
            selection[app] = row
            effects.append("select \(app).\(row)")
        } else if action == "type_text", let row = selection[app], !text.isEmpty {
            fields[app][row] += text
            effects.append("write \(app).\(row) \(text)")
        } else { return refused("invalid_action") }
        return result
    }

    mutating func respond(_ req: JSON) -> [JSON] {
        serial += 1
        let p = req["params"] as? JSON ?? [:]
        let id = (p["window_id"] as? Int ?? 0) - 10
        let lease = p["lease_id"] as? String ?? ""
        let request = req["request_id"] as? String ?? ""
        func ok(_ result: Any) -> [JSON] { [["type": "result", "request_id": request, "ok": true, "result": result]] }
        switch req["method"] as? String {
        case "health":
            return ok(["ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1, "active_leases": 0, "idle": true,
                       "permissions": ["accessibility_trusted": true, "screen_recording_trusted": true,
                                       "input_monitoring_trusted": true, "screen_locked": false,
                                       "secure_input_active": false, "responsible_self": false]])
        case "displays":
            let screen = rect(0, 0, width, 540)
            return ok([["display_id": 1, "bounds": screen, "visible_bounds": screen, "scale": 1, "is_main": true]])
        case "apps": return ok([app(0), app(1)])
        case "windows":
            // Deliver the old click receipt during the next turn's observation.
            defer { delayed = [] }
            return delayed + ok((sheet ? [2] : []).map(window) + [window(front), window(1 - front)])
        case "start" where (0...2).contains(id):
            let key = "w\(id)-\(serial)"
            leases[key] = id
            return ok(["lease_id": key, "generation": 1, "window_id": id + 10, "delivery_mode": "background",
                       "app": app(id == 2 ? 0 : id)])
        case "observe" where leases[lease] == id:
            let snap = "s\(serial)"
            snapshots[snap] = lease
            return ok(["snapshot_id": snap, "lease_id": lease, "generation": 1, "window_id": id + 10,
                       "title": window(id)["title"]!, "bounds": bounds(id), "scale_x": 1, "scale_y": 1,
                       "root_kind": "window", "elements": [], "elapsed_ms": 1])
        case "act":
            let receipt = ok(act(p))
            guard holdNextAction else { return receipt }
            holdNextAction = false
            delayed = receipt
            return []
        case "stop":
            leases[lease] = nil
            return ok(["stopped": true, "lease_id": lease, "stop_generation": 2])
        case "shutdown": return ok(["ok": true, "shutdown": true])
        default: return [["type": "result", "request_id": request, "ok": false,
                          "error": ["code": "invalid_action", "message": "Unexpected fixture request"]]]
        }
    }

    @MainActor
    static func makeController(
        names: [String],
        preferences: CompanionPreferences = CompanionPreferences(),
        transcriber: any StreamingTranscriber = OfflineStubTranscriber()
    ) async -> (desktop: TestBox<ResilienceDesktop>, controller: LiveCompanionController,
                adapter: OpenAIResponsesWebSocketAdapter, socket: MockLiveWebSocketTransport) {
        let desktop = TestBox(ResilienceDesktop(names: names))
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: socket)
        let ctrl = LiveCompanionController(preferences: preferences, deltaIntervalMS: 0, modelAdapter: adapter, transcriber: transcriber)
        ctrl.outcomeTimeScale = 0
        ctrl.displayForNewTask = { 1 }
        ctrl.userIdleSeconds = { 10 }
        ctrl.pageState = { _ in nil }
        ctrl.displayScreenshotProvider = { _ in
            let (jpeg, w) = desktop.mutate { ($0.cachedJPEG() ?? Data(), $0.width) }
            return (jpeg, w, 540, CGRect(x: 0, y: 0, width: w, height: 540))
        }
        ctrl.frontAppPID = { Self.pid(desktop.get().front) }
        ctrl.systemFocusedPID = { Self.pid(desktop.get().front) }
        let driver = ComputahProcessClient(transport: MockComputahNDJSONTransport { req in
            desktop.mutate { $0.respond(req) }
        })
        await ctrl.startLiveSession(driver: driver)
        return (desktop, ctrl, adapter, socket)
    }
}
