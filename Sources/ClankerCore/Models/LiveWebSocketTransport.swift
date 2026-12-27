import Foundation

public protocol LiveWebSocketTransport: AnyObject, Sendable {
    func connect(url: URL, headers: [String: String]) async throws
    func send(text: String) async throws
    func receiveText() async throws -> String
    func close()
    /// The HTTP status of the opening handshake once known (401 means the key was rejected).
    var handshakeStatus: Int? { get }
}

public extension LiveWebSocketTransport {
    var handshakeStatus: Int? { nil }
}

public enum LiveWebSocketTransportError: Error, LocalizedError, Equatable {
    case notConnected
    case closed
    case nonTextFrame

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "WebSocket transport is not connected."
        case .closed: return "WebSocket transport closed."
        case .nonTextFrame: return "Received non-text WebSocket frame."
        }
    }
}

// Requests may contain private images. Require the configured endpoint to answer directly,
// including when the user chose a loopback server.
package final class DirectNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    package static let shared = DirectNoRedirectDelegate()

    package func urlSession(_ session: URLSession, task: URLSessionTask,
                            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                            completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

package final class DirectURLSessions: @unchecked Sendable {
    package let remote: URLSession
    package let local: URLSession
    private let ownsSessions: Bool

    package init(
        session: URLSession? = nil,
        remoteTimeouts: (request: TimeInterval, resource: TimeInterval)? = nil,
        localTimeouts: (request: TimeInterval, resource: TimeInterval)? = nil,
        attachDelegate: Bool = true
    ) {
        if let session {
            self.remote = session
            self.local = session
            self.ownsSessions = false
            return
        }
        func makeConfig(bypassProxies: Bool, timeouts: (request: TimeInterval, resource: TimeInterval)?) -> URLSessionConfiguration {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.urlCache = nil
            cfg.httpShouldSetCookies = false
            if bypassProxies { cfg.connectionProxyDictionary = [:] }
            if let timeouts {
                cfg.timeoutIntervalForRequest = timeouts.request
                cfg.timeoutIntervalForResource = timeouts.resource
            }
            return cfg
        }
        let delegate: URLSessionDelegate? = attachDelegate ? DirectNoRedirectDelegate.shared : nil
        self.remote = URLSession(configuration: makeConfig(bypassProxies: false, timeouts: remoteTimeouts), delegate: delegate, delegateQueue: nil)
        self.local = URLSession(configuration: makeConfig(bypassProxies: true, timeouts: localTimeouts), delegate: delegate, delegateQueue: nil)
        self.ownsSessions = true
    }

    package func session(for url: URL?, allowWebSocket: Bool = false) -> URLSession {
        let isLocal = url.map { ModelProviderKind.isLocalEndpoint($0.absoluteString, allowWebSocket: allowWebSocket) } ?? false
        return isLocal ? local : remote
    }

    package func invalidate(cancelTasks: Bool) {
        guard ownsSessions else { return }
        if cancelTasks {
            remote.invalidateAndCancel()
            local.invalidateAndCancel()
        } else {
            remote.finishTasksAndInvalidate()
            local.finishTasksAndInvalidate()
        }
    }
}

public final class URLSessionLiveWebSocketTransport: LiveWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private let sessions: DirectURLSessions
    private static let maxFrameBytes = 16 << 20

    public init(session: URLSession? = nil) {
        self.sessions = DirectURLSessions(session: session, attachDelegate: true)
    }

    deinit {
        task?.cancel(with: .normalClosure, reason: nil)
        sessions.invalidate(cancelTasks: true)
    }

    public func connect(url: URL, headers: [String: String]) async throws {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.httpShouldHandleCookies = false
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let session = sessions.session(for: url, allowWebSocket: true)
        let wsTask = session.webSocketTask(with: req)
        wsTask.maximumMessageSize = Self.maxFrameBytes
        lock.withLock {
            task?.cancel(with: .normalClosure, reason: nil)
            task = wsTask
        }
        wsTask.resume()
    }

    public func send(text: String) async throws {
        guard let ws = lock.withLock({ task }) else {
            throw LiveWebSocketTransportError.notConnected
        }
        try await ws.send(.string(text))
    }

    public func receiveText() async throws -> String {
        guard let ws = lock.withLock({ task }) else {
            throw LiveWebSocketTransportError.notConnected
        }
        let msg = try await ws.receive()
        switch msg {
        case .string(let s):
            return s
        case .data(let d):
            guard let s = String(data: d, encoding: .utf8) else {
                throw LiveWebSocketTransportError.nonTextFrame
            }
            return s
        @unknown default:
            throw LiveWebSocketTransportError.nonTextFrame
        }
    }

    public var handshakeStatus: Int? {
        (lock.withLock { task }?.response as? HTTPURLResponse)?.statusCode
    }

    public func close() {
        let ws = lock.withLock { () -> URLSessionWebSocketTask? in
            let current = task
            task = nil
            return current
        }
        ws?.cancel(with: .normalClosure, reason: nil)
    }
}
