import Foundation

/// The one line audio takes to the transcriber. The microphone hands over several pieces at once; each is sent
/// only after the piece before it, and a turn ends only after its last piece.
final class AudioLine: Sendable {
    private let steps: AsyncStream<@Sendable () async -> Void>.Continuation
    private let sender: Task<Void, Never>

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: (@Sendable () async -> Void).self)
        steps = continuation
        sender = Task(priority: .userInitiated) { for await step in stream { await step() } }
    }

    deinit { steps.finish(); sender.cancel() }

    func add(_ step: @escaping @Sendable () async -> Void) { steps.yield(step) }
}
