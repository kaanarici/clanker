import ComputahLiveCore
import Foundation

/// Deterministic offline HTTP stream transport for unit tests (zero network traffic).
final class MockLiveHTTPStreamTransport: LiveHTTPStreamTransport, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let url: URL?
        let method: String?
        let headers: [String: String]
        let bodyData: Data?

        func jsonBody() -> [String: Any]? {
            guard let bodyData else { return nil }
            return try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        }
    }

    struct ScriptedResponse: Sendable {
        let statusCode: Int
        let contentType: String?
        let lines: [String]
        let delayPerLineNS: UInt64

        init(statusCode: Int = 200, contentType: String? = "text/event-stream", lines: [String], delayPerLineNS: UInt64 = 0) {
            self.statusCode = statusCode
            self.contentType = contentType
            self.lines = lines
            self.delayPerLineNS = delayPerLineNS
        }
    }

    private let lock = NSLock()
    private var requests: [RecordedRequest] = []
    var recordedRequests: [RecordedRequest] { lock.withLock { requests } }
    private var queued: [ScriptedResponse] = []

    init() {}

    func enqueue(_ response: ScriptedResponse) {
        lock.withLock { queued.append(response) }
    }

    func enqueueSSE(_ jsonEvents: [[String: Any]], statusCode: Int = 200, delayPerLineNS: UInt64 = 0) {
        var lines: [String] = []
        for obj in jsonEvents {
            if let data = try? JSONSerialization.data(withJSONObject: obj),
               let str = String(data: data, encoding: .utf8) {
                lines.append("data: \(str)")
                lines.append("")
            }
        }
        enqueue(ScriptedResponse(statusCode: statusCode, contentType: "text/event-stream", lines: lines, delayPerLineNS: delayPerLineNS))
    }

    func enqueueAnthropicSSE(_ events: [(event: String, data: [String: Any])], statusCode: Int = 200, delayPerLineNS: UInt64 = 0) {
        var lines: [String] = []
        for item in events {
            if let data = try? JSONSerialization.data(withJSONObject: item.data),
               let str = String(data: data, encoding: .utf8) {
                lines.append("event: \(item.event)")
                lines.append("data: \(str)")
                lines.append("")
            }
        }
        enqueue(ScriptedResponse(statusCode: statusCode, contentType: "text/event-stream", lines: lines, delayPerLineNS: delayPerLineNS))
    }

    func enqueueJSON(_ obj: [String: Any], statusCode: Int = 200) {
        let line: String
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let str = String(data: data, encoding: .utf8) {
            line = str
        } else {
            line = "{}"
        }
        enqueue(ScriptedResponse(statusCode: statusCode, contentType: "application/json", lines: [line]))
    }

    func stream(request: URLRequest) async throws -> HTTPStreamResponse {
        let scripted: ScriptedResponse? = lock.withLock {
            requests.append(RecordedRequest(
                url: request.url,
                method: request.httpMethod,
                headers: request.allHTTPHeaderFields ?? [:],
                bodyData: request.httpBody
            ))
            guard !queued.isEmpty else { return nil }
            return queued.removeFirst()
        }
        guard let scripted else { throw URLError(.resourceUnavailable) }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                for line in scripted.lines {
                    if Task.isCancelled { break }
                    if scripted.delayPerLineNS > 0 {
                        try? await Task.sleep(nanoseconds: scripted.delayPerLineNS)
                    }
                    if Task.isCancelled { break }
                    continuation.yield(line)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPStreamResponse(statusCode: scripted.statusCode, contentType: scripted.contentType, lines: stream)
    }
}
