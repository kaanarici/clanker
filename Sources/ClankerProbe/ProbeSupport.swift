import ClankerCore
import Foundation

func probeArg(_ name: String, in args: [String]) -> String? {
    args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
}

enum ProbeAudio {
    /// Decodes a 16-bit little-endian PCM RIFF/WAVE file by walking chunk headers safely.
    static func loadPCM24kWAV(from url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url), data.count >= 12,
              data.starts(with: Data("RIFF".utf8)),
              data[8..<12] == Data("WAVE".utf8) else { return nil }
        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = data[offset..<(offset + 4)]
            let size = data[(offset + 4)..<(offset + 8)].withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
            let payloadStart = offset + 8
            guard size >= 0, payloadStart + size <= data.count else { return nil }
            if chunkID == Data("data".utf8) {
                let pcm = data[payloadStart..<(payloadStart + size)]
                return pcm.withUnsafeBytes { raw in
                    (0..<(raw.count / 2)).map { Float(raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self).littleEndian) / 32_768 }
                }
            }
            // RIFF chunks are padded to even byte boundaries.
            offset = payloadStart + size + (size & 1)
        }
        return nil
    }

    /// 24 kHz mono samples of `text` from macOS `say`.
    static func spokenSamples(_ text: String) -> [Float]? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-speech-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", url.path, "--file-format=WAVE", "--data-format=LEI16@24000", text]
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return loadPCM24kWAV(from: url)
    }
}

/// Shared NDJSON driver responses for synthetic single-window probes (`PageProbe` and `StepProbe`).
enum ProbeDriver {
    static func answer(
        method: String,
        params: [String: Any],
        window: ComputahWindowInfo,
        appID: String,
        appName: String,
        elements: () async -> Any = { [] },
        onAct: ([String: Any]) async -> Void
    ) async -> Any {
        let box: [String: Any] = ["x": window.bounds.x, "y": window.bounds.y, "width": window.bounds.width, "height": window.bounds.height]
        let app: [String: Any] = ["app_id": appID, "name": appName, "pid": window.pid, "active": true, "hidden": false]
        let lease = params["lease_id"] as? String ?? "lease-\(window.windowID)"
        switch method {
        case "health":
            return ["ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1, "active_leases": 0, "idle": true,
                    "permissions": ["accessibility_trusted": true, "screen_recording_trusted": true, "input_monitoring_trusted": true,
                                    "screen_locked": false, "secure_input_active": false, "responsible_self": false]]
        case "displays":
            return [["display_id": 1, "bounds": box, "visible_bounds": box, "scale": 2.0, "is_main": true]]
        case "apps":
            return [app]
        case "windows":
            return [["window_id": window.windowID, "pid": window.pid, "title": window.title, "bounds": box,
                     "focused": true, "selectable": true, "minimized": false, "on_screen": true, "layer": 0]]
        case "start":
            return ["lease_id": "lease-\(window.windowID)", "generation": 1, "window_id": window.windowID,
                    "delivery_mode": "background", "app": app]
        case "observe":
            return ["snapshot_id": "snap-\(UUID().uuidString.prefix(6))", "lease_id": lease, "generation": 1,
                    "window_id": window.windowID, "title": window.title, "bounds": box, "scale_x": 1.0, "scale_y": 1.0,
                    "root_kind": "window", "elements": await elements(), "elapsed_ms": 30]
        case "act":
            await onAct(params["kind"] as? [String: Any] ?? [:])
            return ["snapshot_id": params["snapshot_id"] ?? "", "lease_id": lease, "generation": 1,
                    "delivery_mode": params["delivery_mode"] ?? "background", "effect": "confirmed", "evidence": [], "elapsed_ms": 60]
        case "foreground":
            return ["foreground_id": "fg", "lease_id": lease, "active": true]
        case "end_foreground":
            return ["ended": true, "lease_id": lease]
        case "stop":
            return ["stopped": true, "lease_id": lease, "stop_generation": 2]
        default:
            return ["ok": true, "shutdown": true]
        }
    }
}
