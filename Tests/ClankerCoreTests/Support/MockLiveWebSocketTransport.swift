import Foundation
@testable import ClankerCore

/// Deterministic in-memory WebSocket transport for offline unit tests (zero network traffic).
final class MockLiveWebSocketTransport: LiveWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var state = (url: URL?.none, headers: [String: String](), connects: 0, closed: false, sent: [String]())
    var connectedURL: URL? { lock.withLock { state.url } }
    var connectedHeaders: [String: String] { lock.withLock { state.headers } }
    var connectCount: Int { lock.withLock { state.connects } }
    var isClosed: Bool { lock.withLock { state.closed } }
    var sentMessages: [String] { lock.withLock { state.sent } }
    /// Set by tests to play a refused handshake.
    var handshakeStatus: Int?
    /// How many of the next connections fail, as with no network.
    var refusedConnections = 0
    /// Runs while a connection is opening.
    var whileConnecting: (() async -> Void)?

    private var incomingQueue: [String] = []
    private var waitingContinuations: [CheckedContinuation<String, Error>] = []

    init() {}

    func connect(url: URL, headers: [String: String]) async throws {
        await whileConnecting?()
        if lock.withLock({ () -> Bool in defer { refusedConnections = max(0, refusedConnections - 1) }; return refusedConnections > 0 }) {
            throw URLError(.notConnectedToInternet)
        }
        lock.withLock {
            state = (url, headers, state.connects + 1, false, state.sent)
        }
    }

    func send(text: String) async throws {
        let closed = lock.withLock { () -> Bool in
            if state.closed { return true }
            state.sent.append(text)
            return false
        }
        if closed {
            throw LiveWebSocketTransportError.closed
        }
    }

    func receiveText() async throws -> String {
        return try await withCheckedThrowingContinuation { cont in
            let immediate: Result<String, Error>? = lock.withLock {
                if !incomingQueue.isEmpty {
                    return .success(incomingQueue.removeFirst())
                }
                if state.closed {
                    return .failure(LiveWebSocketTransportError.closed)
                }
                waitingContinuations.append(cont)
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
    }

    func pushIncoming(_ text: String) {
        let waiter: CheckedContinuation<String, Error>? = lock.withLock {
            if !waitingContinuations.isEmpty {
                return waitingContinuations.removeFirst()
            }
            incomingQueue.append(text)
            return nil
        }
        waiter?.resume(returning: text)
    }

    func pushIncomingJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8)
        else { return }
        pushIncoming(str)
    }

    func close() {
        let waiters: [CheckedContinuation<String, Error>] = lock.withLock {
            state.closed = true
            let w = waitingContinuations
            waitingContinuations.removeAll()
            return w
        }
        for w in waiters {
            w.resume(throwing: LiveWebSocketTransportError.closed)
        }
    }

    func sentJSONObjects() -> [[String: Any]] {
        sentMessages.compactMap { msg in
            guard let data = msg.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return obj
        }
    }

    func toolOutput(forCallID callID: String) -> String? {
        for obj in sentJSONObjects().reversed() {
            for item in (obj["input"] as? [[String: Any]]) ?? [] where item["call_id"] as? String == callID {
                if let text = item["output"] as? String { return text }
                if let parts = item["output"] as? [[String: Any]], let text = parts.first?["text"] as? String { return text }
            }
        }
        return nil
    }
}
