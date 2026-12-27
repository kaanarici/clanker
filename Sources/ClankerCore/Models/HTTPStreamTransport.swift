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

public final class URLSessionLiveHTTPStreamTransport: LiveHTTPStreamTransport, @unchecked Sendable {
    private let sessions: DirectURLSessions
    private let configLock = NSLock()
    private var _longestReply = 16 << 20
    /// Far beyond any reply. A server that never stops sending would fill the memory.
    var longestReply: Int {
        get { configLock.withLock { _longestReply } }
        set { configLock.withLock { _longestReply = newValue } }
    }

    public init(session: URLSession? = nil) {
        // Bypass system/environment proxies for local loopback model servers (Ollama, LM Studio, vLLM).
        self.sessions = DirectURLSessions(
            session: session,
            remoteTimeouts: (request: 60, resource: 180),
            localTimeouts: (request: 120, resource: 300),
            attachDelegate: false
        )
    }

    deinit {
        sessions.invalidate(cancelTasks: false)
    }

    public func stream(request: URLRequest) async throws -> HTTPStreamResponse {
        let session = sessions.session(for: request.url)
        let (bytes, response) = try await session.bytes(for: request, delegate: DirectNoRedirectDelegate.shared)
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
