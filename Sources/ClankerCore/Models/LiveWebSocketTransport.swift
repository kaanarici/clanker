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

private final class DirectWebSocketDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class URLSessionLiveWebSocketTransport: LiveWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private let remoteSession: URLSession
    private let localSession: URLSession
    private let ownsSessions: Bool
    private static let maxFrameBytes = 16 << 20

    public init(session: URLSession? = nil) {
        if let session {
            self.remoteSession = session
            self.localSession = session
            self.ownsSessions = false
        } else {
            let remoteCfg = URLSessionConfiguration.ephemeral
            remoteCfg.urlCache = nil
            remoteCfg.httpShouldSetCookies = false
            self.remoteSession = URLSession(configuration: remoteCfg, delegate: DirectWebSocketDelegate(), delegateQueue: nil)

            let localCfg = URLSessionConfiguration.ephemeral
            localCfg.urlCache = nil
            localCfg.httpShouldSetCookies = false
            localCfg.connectionProxyDictionary = [:]
            self.localSession = URLSession(configuration: localCfg, delegate: DirectWebSocketDelegate(), delegateQueue: nil)
            self.ownsSessions = true
        }
    }

    deinit {
        task?.cancel(with: .normalClosure, reason: nil)
        if ownsSessions {
            remoteSession.invalidateAndCancel()
            localSession.invalidateAndCancel()
        }
    }

    public func connect(url: URL, headers: [String: String]) async throws {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.httpShouldHandleCookies = false
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let session = ModelProviderKind.isLocalEndpoint(url.absoluteString, allowWebSocket: true) ? localSession : remoteSession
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
