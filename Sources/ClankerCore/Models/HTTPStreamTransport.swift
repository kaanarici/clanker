import Foundation

public struct HTTPStreamResponse: Sendable {
    public let statusCode: Int
    public let lines: AsyncThrowingStream<String, Error>
}

public protocol LiveHTTPStreamTransport: AnyObject, Sendable {
    func stream(request: URLRequest) async throws -> HTTPStreamResponse
}

public enum LiveHTTPStreamTransportError: Error, LocalizedError, Equatable {
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return "The model server returned a malformed HTTP response."
        }
    }
}

// Requests may contain private images. Require the configured endpoint to
// answer directly, including when the user chose a loopback server.
private final class DirectRequest: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class URLSessionLiveHTTPStreamTransport: LiveHTTPStreamTransport, @unchecked Sendable {
    private let remoteSession: URLSession
    private let localSession: URLSession
    private let ownsSessions: Bool
    private let configLock = NSLock()
    private var _longestReply = 16 << 20
    /// Far beyond any reply. A server that never stops sending would fill the memory.
    var longestReply: Int {
        get { configLock.withLock { _longestReply } }
        set { configLock.withLock { _longestReply = newValue } }
    }

    public init(session: URLSession? = nil) {
        if let session {
            self.remoteSession = session
            self.localSession = session
            self.ownsSessions = false
        } else {
            let remoteCfg = URLSessionConfiguration.ephemeral
            remoteCfg.timeoutIntervalForRequest = 60
            remoteCfg.timeoutIntervalForResource = 180
            self.remoteSession = URLSession(configuration: remoteCfg)

            // Bypass system/environment proxies for local loopback model servers (Ollama, LM Studio, vLLM).
            let localCfg = URLSessionConfiguration.ephemeral
            localCfg.timeoutIntervalForRequest = 120
            localCfg.timeoutIntervalForResource = 300
            localCfg.connectionProxyDictionary = [:]
            self.localSession = URLSession(configuration: localCfg)
            self.ownsSessions = true
        }
    }

    deinit {
        if ownsSessions {
            remoteSession.finishTasksAndInvalidate()
            localSession.finishTasksAndInvalidate()
        }
    }

    public func stream(request: URLRequest) async throws -> HTTPStreamResponse {
        let isLocal = request.url.map { ModelProviderKind.isLocalEndpoint($0.absoluteString) } ?? false
        let session = isLocal ? localSession : remoteSession
        let (bytes, response) = try await session.bytes(for: request, delegate: DirectRequest())
        guard let http = response as? HTTPURLResponse else {
            throw LiveHTTPStreamTransportError.invalidResponse
        }
        let longestReply = longestReply
        let lineStream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    var buffer = Data(), read = 0
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        read += 1
                        guard read <= longestReply else { throw LiveHTTPStreamTransportError.invalidResponse }
                        if byte == 0x0A { // '\n'
                            if buffer.last == 0x0D { buffer.removeLast() }
                            continuation.yield(String(decoding: buffer, as: UTF8.self))
                            buffer.removeAll(keepingCapacity: true)
                        } else {
                            buffer.append(byte)
                        }
                    }
                    if !buffer.isEmpty {
                        if buffer.last == 0x0D { buffer.removeLast() }
                        continuation.yield(String(decoding: buffer, as: UTF8.self))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPStreamResponse(statusCode: http.statusCode, lines: lineStream)
    }
}
