import Foundation
@testable import ComputahLiveCore

/// Deterministic in-memory WebSocket transport for offline unit tests (zero network traffic).
final class MockLiveWebSocketTransport: LiveWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var connectedURL: URL?
    private(set) var connectedHeaders: [String: String] = [:]
    private(set) var connectCount: Int = 0
    private(set) var isClosed: Bool = false
    private(set) var sentMessages: [String] = []
    /// Set by tests to play a refused handshake.
    var handshakeStatus: Int?

    private var incomingQueue: [String] = []
    private var waitingContinuations: [CheckedContinuation<String, Error>] = []

    init() {}

    func connect(url: URL, headers: [String: String]) async throws {
        lock.withLock {
            connectedURL = url
            connectedHeaders = headers
            connectCount += 1
            isClosed = false
        }
    }

    func send(text: String) async throws {
        let closed = lock.withLock { () -> Bool in
            if isClosed { return true }
            sentMessages.append(text)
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
                if isClosed {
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
            isClosed = true
            let w = waitingContinuations
            waitingContinuations.removeAll()
            return w
        }
        for w in waiters {
            w.resume(throwing: LiveWebSocketTransportError.closed)
        }
    }

    func sentJSONObjects() -> [[String: Any]] {
        let msgs = lock.withLock { sentMessages }
        return msgs.compactMap { msg in
            guard let data = msg.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return obj
        }
    }
}
