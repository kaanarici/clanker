import ClankerCore
import Foundation

/// `--hear <24 kHz mono wav> ...`: recordings go through the real microphone path (100 ms bursts, in real time), the real
/// voice detector and the real transcriber. Prints each finished turn. No microphone, no screen, no model turn.
@MainActor
enum HearProbe {
    static func run(args: [String]) async -> Int32 {
        guard let i = args.firstIndex(of: "--hear"), let key = AppLaunch.resolveAPIKey(args) else { print("Needs an OpenAI key"); return 1 }
        if let j = args.firstIndex(of: "--rewrite") {
            for said in args[(j + 1)...] {
                let start = LiveClock.monotonicNanoseconds()
                let plainer = await PillSummarizer().rewriteSpeech(said, apiKey: key)
                print("\(Int(LiveClock.elapsedMilliseconds(since: start))) ms | \(said)\n       -> \(plainer ?? "nothing")")
            }
            return 0
        }
        for path in args[(i + 1)...].prefix(while: { !$0.hasPrefix("--") }) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let mark = data.range(of: Data("data".utf8)) else { print("Can't read \(path)"); return 1 }
            let samples = data[(mark.upperBound + 4)...].withUnsafeBytes { raw in
                (0..<raw.count / 2).map { Float(raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) / 32_768 }
            }
            let client = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: key)
            if !args.contains("--no-context") { client.context = { SpeechContext.current(locale: "en-US") } }
            let ear = Ear(client)
            let ctrl = LiveCompanionController(transcriber: ear)
            do { try await ear.start() } catch { print("ERROR: \(error)"); return 1 }
            try? await Task.sleep(for: .milliseconds(600))
            let room = { (seconds: Double) in (0..<Int(24_000 * seconds)).map { _ in Float.random(in: -0.0015...0.0015) } }
            let all = room(2.6) + samples + room(3)
            let pipeline = ctrl.audioPipeline
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                Thread.detachNewThread {
                    let start = LiveClock.monotonicNanoseconds()
                    for (n, from) in stride(from: 0, to: all.count, by: 2_400).enumerated() {
                        for piece in stride(from: from, to: min(all.count, from + 2_400), by: 480) {
                            pipeline.ingestFloatSamples(Array(all[piece..<min(all.count, piece + 480)]))
                        }
                        let due = start + UInt64(n + 1) * 100_000_000, now = LiveClock.monotonicNanoseconds()
                        if due > now { usleep(UInt32((due - now) / 1_000)) }
                    }
                    done.resume()
                }
            }
            try? await Task.sleep(for: .seconds(2.5))
            print("FILE \(URL(fileURLWithPath: path).lastPathComponent)")
            ear.finals.forEach { print("TURN \($0)") }
            ctrl.stopSession()
            await ear.stop()
        }
        return 0
    }
}

/// Passes everything on to the real transcriber and keeps the finished turns.
private final class Ear: StreamingTranscriber, @unchecked Sendable {
    let backend = TranscriptionBackendKind.gptLiveTranscribe
    private let real: GPTLiveTranscribeClient
    private let lock = NSLock()
    private var turns: [String] = []
    var finals: [String] { lock.withLock { turns } }
    init(_ real: GPTLiveTranscribeClient) { self.real = real }
    func setHandlers(onDelta: (@Sendable (TranscriptUtterance) -> Void)?, onFinal: (@Sendable (TranscriptUtterance) -> Void)?) {
        real.setHandlers(onDelta: nil, onFinal: { [weak self] u in self?.lock.withLock { self?.turns.append(u.text) } })
    }
    func start() async throws { try await real.start() }
    func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async { await real.appendAudioChunk(chunk, speechOnset: speechOnset) }
    func commitTurn(endedAtMonotonicNS: UInt64) async { await real.commitTurn(endedAtMonotonicNS: endedAtMonotonicNS) }
    func stop() async { await real.stop() }
}
