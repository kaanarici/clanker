import CoreGraphics
import Foundation

/// Encodes requests to, and decodes replies from, the `computah` driver's newline-delimited JSON protocol.
public enum ComputahNDJSONWire {
    /// The control an action names. Only a window on another desktop has one: everywhere else actions aim at a point.
    public static func resolveElementTarget(proposal: ValidatedActionProposal) -> ComputahElementSummary? {
        proposal.payload.elementToken.flatMap { proposal.sourceObservation.element(forToken: $0) }
    }

    public static func encodeEnvelope(requestID: String, method: String, params: [String: Any] = [:]) throws -> Data {
        let envelope: [String: Any] = ["request_id": requestID, "method": method, "params": params]
        guard var data = SafeJSON.data(envelope, options: [.sortedKeys]) else {
            throw ComputahClientError.invalidResponse("Non-serializable NDJSON envelope for \(method)")
        }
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
        if let wid = request.windowID { params["window_id"] = NSNumber(value: wid) }
        return try encodeEnvelope(requestID: requestID, method: "start", params: params)
    }

    public static func encodeObserveEnvelope(requestID: String, request: ComputahObserveRequest) throws -> Data {
        var params: [String: Any] = [
            "lease_id": request.leaseID,
            "whole": request.whole,
            "include_screenshot": request.includeScreenshot
        ]
        if let gen = request.generation { params["generation"] = NSNumber(value: gen) }
        if let fp = request.permissionFingerprint { params["permission_fingerprint"] = fp }
        if let wid = request.windowID { params["window_id"] = NSNumber(value: wid) }
        return try encodeEnvelope(requestID: requestID, method: "observe", params: params)
    }

    public static func encodeForegroundEnvelope(requestID: String, leaseID: String, windowID: UInt64? = nil, reason: String, maxDurationMS: UInt64? = 5_000) throws -> Data {
        var params: [String: Any] = ["lease_id": leaseID, "reason": reason]
        if let windowID { params["window_id"] = NSNumber(value: windowID) }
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
            kindDict = dict
        case .scroll:
            let rawDir = proposal.payload.scrollDirection?.lowercased() ?? "down"
            let dir = ["up", "down", "left", "right"].contains(rawDir) ? rawDir : "down"
            kindDict = ["action": "scroll", "target": targetDict, "direction": dir, "amount": max(1.0, proposal.payload.scrollAmount ?? 4.5)]
        case .drag:
            guard proposal.payload.points.count > 1 else {
                // Pressed and let go where it starts, it would be a click.
                throw ComputahClientError.driverError(ComputahProtocolError(code: "no_end_point", message: "That drag doesn't say where to let go, so nothing was pressed. Give to_x and to_y."))
            }
            let stops = proposal.payload.points.map { p -> [String: Any] in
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
            "delivery_mode": deliveryMode.rawValue,
            "kind": kindDict
        ]
        if let gen = obs.leaseGeneration { params["generation"] = NSNumber(value: gen) }
        return try encodeEnvelope(requestID: requestID, method: "act", params: params)
    }

    public static func encodeStopEnvelope(requestID: String, leaseID: String, reason: String, userInitiated: Bool = true) throws -> Data {
        try encodeEnvelope(requestID: requestID, method: "stop", params: ["lease_id": leaseID, "reason": reason, "user_initiated": userInitiated])
    }

    private struct WireHeader: Decodable {
        let type: String
        let requestID: String?
        let ok: Bool?
        let error: ComputahProtocolError?
        let event: String?
        let leaseID: String?
        let foregroundID: String?
        let reason: String?
        let message: String?

        enum CodingKeys: String, CodingKey {
            case type, ok, error, event, reason, message
            case requestID = "request_id"
            case leaseID = "lease_id"
            case foregroundID = "foreground_id"
        }
    }

    private struct ResultEnvelope<T: Decodable>: Decodable {
        let result: T
    }

    public static func decodeResult<T: Decodable>(_ type: T.Type, from lineData: Data) throws -> T {
        try JSONDecoder().decode(ResultEnvelope<T>.self, from: lineData).result
    }

    public static func decodeServerMessage(lineData: Data) throws -> ComputahServerMessage {
        let header: WireHeader
        do {
            header = try JSONDecoder().decode(WireHeader.self, from: lineData)
        } catch {
            throw ComputahClientError.invalidResponse("NDJSON frame missing object or `type`")
        }

        switch header.type {
        case "result":
            guard let requestID = header.requestID, let ok = header.ok else {
                throw ComputahClientError.invalidResponse("Result frame missing request_id or ok")
            }
            return .result(requestID: requestID, ok: ok, lineData: lineData, error: header.error)

        case "event":
            guard let event = header.event else {
                throw ComputahClientError.invalidResponse("Event frame missing `event`")
            }
            switch event {
            case "lease_stopped":
                return .event(.leaseStopped(leaseID: header.leaseID ?? "", reason: header.reason ?? ""))
            case "foreground_ended":
                return .event(.foregroundEnded(leaseID: header.leaseID ?? "", foregroundID: header.foregroundID ?? "", reason: header.reason ?? ""))
            case "shutdown_ack":
                return .event(.shutdownAck)
            default:
                return .event(.unknown(event))
            }

        case "protocol_error":
            return .protocolError(message: header.message ?? "Protocol error")

        default:
            throw ComputahClientError.invalidResponse("Unknown server message type: \(header.type)")
        }
    }
}
