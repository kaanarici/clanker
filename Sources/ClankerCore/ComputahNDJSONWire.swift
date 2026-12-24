import CoreGraphics
import Foundation

/// Encodes requests to, and decodes replies from, the `computah` driver's newline-delimited JSON protocol.
public enum ComputahNDJSONWire {
    public static func parseElementID(fromToken token: String) -> UInt32? {
        guard token.hasPrefix("el-") else { return nil }
        let rest = token.dropFirst(3)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return UInt32(rest[..<dash])
    }

    public static func resolveElementTarget(proposal: ValidatedActionProposal) -> (elementID: UInt32, elementToken: String)? {
        if let token = proposal.payload.elementToken, !token.isEmpty {
            if let match = proposal.sourceObservation.element(forToken: token) {
                return (match.elementID, match.elementToken)
            }
            if let explicitID = proposal.payload.elementID { return (explicitID, token) }
            if let parsedID = parseElementID(fromToken: token) { return (parsedID, token) }
            return (1, token)
        }
        if proposal.kind == .text, let pt = proposal.targetPointCG,
           let editable = proposal.sourceObservation.editableElement(atCGPoint: pt) {
            return (editable.elementID, editable.elementToken)
        }
        return nil
    }

    public static func encodeEnvelope(requestID: String, method: String, params: [String: Any] = [:]) throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: ["request_id": requestID, "method": method, "params": params],
            options: [.sortedKeys]
        )
        data.append(0x0A)
        return data
    }

    public static func encodeWindowsEnvelope(requestID: String, pid: UInt32? = nil, appID: String? = nil, leaseID: String? = nil) throws -> Data {
        var params: [String: Any] = [:]
        if let pid { params["pid"] = NSNumber(value: pid) }
        if let appID { params["app_id"] = appID }
        if let leaseID { params["lease_id"] = leaseID }
        return try encodeEnvelope(requestID: requestID, method: "windows", params: params)
    }

    public static func encodeStartEnvelope(requestID: String, request: ComputahStartRequest) throws -> Data {
        var params: [String: Any] = [
            "session_id": request.sessionID,
            "permission_fingerprint": request.permissionFingerprint,
            "delivery_mode": request.deliveryMode.rawValue,
            "reset_user_stop": request.resetUserStop
        ]
        if let appID = request.appID { params["app_id"] = appID }
        if let pid = request.pid { params["pid"] = NSNumber(value: pid) }
        if let wid = request.windowID { params["window_id"] = ComputahWindowIDWire.jsonValue(wid) }
        return try encodeEnvelope(requestID: requestID, method: "start", params: params)
    }

    public static func encodeObserveEnvelope(requestID: String, request: ComputahObserveRequest) throws -> Data {
        var params: [String: Any] = [
            "lease_id": request.leaseID,
            "surface": request.surface.rawValue,
            "whole": request.whole,
            "disable_diffing": request.disableDiffing,
            "skip_diff_baseline": request.skipDiffBaseline,
            "include_screenshot": request.includeScreenshot
        ]
        if let gen = request.generation { params["generation"] = NSNumber(value: gen) }
        if let fp = request.permissionFingerprint { params["permission_fingerprint"] = fp }
        if let wid = request.windowID { params["window_id"] = ComputahWindowIDWire.jsonValue(wid) }
        if let q = request.query { params["query"] = q }
        if let maxChars = request.maxChars { params["max_chars"] = maxChars }
        return try encodeEnvelope(requestID: requestID, method: "observe", params: params)
    }

    public static func encodeForegroundEnvelope(requestID: String, leaseID: String, windowID: UInt64? = nil, reason: String, maxDurationMS: UInt64? = 5_000) throws -> Data {
        var params: [String: Any] = ["lease_id": leaseID, "reason": reason]
        if let windowID { params["window_id"] = ComputahWindowIDWire.jsonValue(windowID) }
        if let maxDurationMS { params["max_duration_ms"] = NSNumber(value: maxDurationMS) }
        return try encodeEnvelope(requestID: requestID, method: "foreground", params: params)
    }

    public static func encodeEndForegroundEnvelope(requestID: String, leaseID: String, foregroundID: String? = nil, reason: String? = nil) throws -> Data {
        var params: [String: Any] = ["lease_id": leaseID]
        if let foregroundID { params["foreground_id"] = foregroundID }
        if let reason { params["reason"] = reason }
        return try encodeEnvelope(requestID: requestID, method: "end_foreground", params: params)
    }

    /// Encodes `act` for `proposal`. Element targets emit `element_id` + `element_token`; point targets
    /// convert global CG desktop points into screenshot-pixel coordinates for `LeaseManager::map_screenshot_point`.
    public static func encodeActEnvelope(
        requestID: String,
        proposal: ValidatedActionProposal,
        deliveryMode: ComputahDeliveryMode = .background
    ) throws -> Data {
        guard let leaseID = proposal.sourceObservation.leaseID else {
            throw ComputahClientError.missingLease
        }
        let obs = proposal.sourceObservation
        let resolvedEl = resolveElementTarget(proposal: proposal)

        func actionTarget(_ ptCG: CGPoint?) -> [String: Any] {
            if let el = resolvedEl {
                return ["kind": "element", "element_id": NSNumber(value: el.elementID), "element_token": el.elementToken]
            }
            let shot = ptCG.map { obs.screenshotPoint(fromCGDesktopPoint: $0) } ?? .zero
            return ["kind": "point", "x": Double(shot.x), "y": Double(shot.y)]
        }

        let targetDict = actionTarget(proposal.targetPointCG)
        let kindDict: [String: Any]
        switch proposal.kind {
        case .click:
            kindDict = proposal.payload.option.map { ["action": "choose_option", "target": targetDict, "value": $0] }
                ?? ["action": "click", "target": targetDict, "button": "left", "click_count": 1].merging(proposal.payload.heldKey.map { ["held": $0] } ?? [:]) { $1 }
        case .doubleClick:
            kindDict = ["action": "click", "target": targetDict, "button": "left", "click_count": 2]
        case .rightClick:
            kindDict = ["action": "click", "target": targetDict, "button": "right", "click_count": 1]
        case .move, .hover:
            kindDict = ["action": "hover", "target": targetDict]
        case .text:
            var dict: [String: Any] = ["action": "type_text", "text": proposal.payload.text ?? "", "soft_line_breaks": proposal.payload.softLineBreaks]
            if let el = resolvedEl {
                dict["target"] = ["element_id": NSNumber(value: el.elementID), "element_token": el.elementToken]
            }
            kindDict = dict
        case .hotkey:
            let chord = proposal.payload.hotkeyChord ?? "escape"
            var dict: [String: Any] = ["action": "press_key", "chord": chord]
            dict["key_code"] = chord.split(separator: "+").last.flatMap { KeyboardLayout.latest.keyCode(typing: $0.trimmingCharacters(in: .whitespaces)) }.map { Int($0) }
            if let el = resolvedEl {
                dict["target"] = ["element_id": NSNumber(value: el.elementID), "element_token": el.elementToken]
            }
            kindDict = dict
        case .scroll:
            let rawDir = proposal.payload.scrollDirection?.lowercased() ?? "down"
            let dir = ["up", "down", "left", "right"].contains(rawDir) ? rawDir : "down"
            kindDict = ["action": "scroll", "target": targetDict, "direction": dir, "amount": max(1.0, proposal.payload.scrollAmount ?? 4.5)]
        case .drag:
            let pts = proposal.payload.points
            let start = pts.first ?? .zero
            let stops = (pts.count < 2 ? [start, start] : pts).map { p -> [String: Any] in
                let shot = obs.screenshotPoint(fromCGDesktopPoint: proposal.payload.normalizedCoordinates ? obs.transform.normalizedToCGDesktop(p) : p)
                return ["kind": "point", "x": Double(shot.x), "y": Double(shot.y)]
            }
            kindDict = ["action": "drag", "from": stops[0], "to": stops[stops.count - 1]]
                .merging(stops.count > 2 ? ["via": Array(stops[1..<(stops.count - 1)])] : [:]) { $1 }
        default:
            kindDict = ["action": "hover", "target": targetDict]
        }

        var params: [String: Any] = [
            "lease_id": leaseID,
            "snapshot_id": obs.snapshotID,
            "tool_call_id": proposal.toolCallID,
            "delivery_mode": deliveryMode.rawValue,
            "kind": kindDict
        ]
        if let gen = obs.leaseGeneration { params["generation"] = NSNumber(value: gen) }
        return try encodeEnvelope(requestID: requestID, method: "act", params: params)
    }

    public static func encodeStopEnvelope(requestID: String, leaseID: String, reason: String, userInitiated: Bool = true) throws -> Data {
        try encodeEnvelope(requestID: requestID, method: "stop", params: ["lease_id": leaseID, "reason": reason, "user_initiated": userInitiated])
    }

    public static func decodeServerMessage(lineData: Data) throws -> ComputahServerMessage {
        guard let obj = try JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let type = obj["type"] as? String
        else { throw ComputahClientError.invalidResponse("NDJSON frame missing object or `type`") }

        switch type {
        case "result":
            guard let requestID = obj["request_id"] as? String, let ok = obj["ok"] as? Bool else {
                throw ComputahClientError.invalidResponse("Result frame missing request_id or ok")
            }
            let resultData = (obj["result"].flatMap { $0 is NSNull ? nil : $0 }).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            let protoErr: ComputahProtocolError? = try (obj["error"].flatMap { $0 is NSNull ? nil : $0 }).map {
                try JSONDecoder().decode(ComputahProtocolError.self, from: JSONSerialization.data(withJSONObject: $0))
            }
            return .result(requestID: requestID, ok: ok, resultData: resultData, error: protoErr)

        case "event":
            guard let event = obj["event"] as? String else {
                throw ComputahClientError.invalidResponse("Event frame missing `event`")
            }
            switch event {
            case "lease_stopped":
                return .event(.leaseStopped(leaseID: (obj["lease_id"] as? String) ?? "", reason: (obj["reason"] as? String) ?? ""))
            case "foreground_ended":
                return .event(.foregroundEnded(leaseID: (obj["lease_id"] as? String) ?? "", foregroundID: (obj["foreground_id"] as? String) ?? "", reason: (obj["reason"] as? String) ?? ""))
            case "shutdown_ack":
                return .event(.shutdownAck)
            default:
                throw ComputahClientError.invalidResponse("Unknown async event: \(event)")
            }

        case "protocol_error":
            return .protocolError(message: (obj["message"] as? String) ?? "Protocol error")

        default:
            throw ComputahClientError.invalidResponse("Unknown server message type: \(type)")
        }
    }
}
