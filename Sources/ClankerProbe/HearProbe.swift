import ClankerCore
import Foundation

/// `--hear <24 kHz mono wav> ...`: recordings go through the real microphone path (100 ms bursts, in real time), the real
/// voice detector and the real transcriber. Prints each finished turn. No microphone, no screen, no model turn.
@MainActor
enum HearProbe {
    static func run(args: [String]) async -> Int32 {
        guard let i = args.firstIndex(of: "--hear"), let key = AppLaunch.resolveAPIKey(args) else { print("Needs an OpenAI key"); return 1 }
        if let j = args.firstIndex(of: "--answers"), j + 1 < args.count { return await answers(args[j + 1], key: key) }
        if let j = args.firstIndex(of: "--rewrite") {
            for said in args[(j + 1)...].prefix(while: { !$0.hasPrefix("--") }) {
                let start = LiveClock.monotonicNanoseconds()
                let plainer = await PillSummarizer().rewriteSpeech(said, apiKey: key)
                print("\(Int(LiveClock.elapsedMilliseconds(since: start))) ms | \(said)\n       -> \(plainer ?? "nothing")")
            }
            return 0
        }
        var paths: [String] = []
        var idx = i + 1
        while idx < args.count {
            let token = args[idx]
            if token == "--no-context" { idx += 1; continue }
            if token == "--api-key-file" { idx += 2; continue }
            if token.hasPrefix("--") { print("Unknown option: \(token)\nUsage: --hear [--no-context] [--api-key-file <path>] <24k-mono.wav> ..."); return 1 }
            paths.append(token)
            idx += 1
        }
        guard !paths.isEmpty else { print("Usage: --hear [--no-context] <24k-mono.wav> ..."); return 1 }
        for path in paths {
            guard let samples = ProbeAudio.loadPCM24kWAV(from: URL(fileURLWithPath: path)) else { print("Can't read \(path)"); return 1 }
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

    /// `--hear --answers <cases.jsonl>`: spoken replies to approval cards, read the way the app reads them.
    private static func answers(_ path: String, key: String) async -> Int32 {
        struct Case: Decodable, Sendable { let want, card, said: String }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { print("Can't read \(path)"); return 1 }
        let cases = text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Case.self, from: Data($0.utf8)) }
        let reader = PillSummarizer()
        var rows: [(Case, SpokenAnswer, Bool, Int)] = []
        for batch in stride(from: 0, to: cases.count, by: 8) {
            await withTaskGroup(of: (Case, SpokenAnswer, Bool, Int).self) { group in
                for c in cases[batch..<min(cases.count, batch + 8)] {
                    group.addTask {
                        let local = SpokenAnswer.read(c.said, card: c.card)
                        if local != .unclear { return (c, local, true, 0) }
                        let start = LiveClock.monotonicNanoseconds()
                        let read = await reader.readAnswer(c.said, card: c.card, apiKey: key)
                        return (c, SpokenAnswer.checked(read, said: c.said), read != nil, Int(LiveClock.elapsedMilliseconds(since: start)))
                    }
                }
                for await row in group { rows.append(row) }
            }
        }
        let name = { (a: SpokenAnswer) in a == .unclear ? "other" : a.rawValue }
        for (c, got, _, ms) in rows where name(got) != c.want { print("want \(c.want) got \(name(got)) \(ms) ms | \(c.said) | \(c.card.prefix(60))") }
        let asked = rows.map(\.3).filter { $0 > 0 }.sorted()
        print("\(rows.count) cases, \(rows.filter { name($0.1) == $0.0.want }.count) as expected, wrongly approved \(rows.filter { $0.1 == .yes && $0.0.want != "yes" }.count), "
            + "yes missed \(rows.filter { $0.1 != .yes && $0.0.want == "yes" }.count), no answer \(rows.filter { !$0.2 }.count), read locally \(rows.count - asked.count)")
        if !asked.isEmpty { print("small model: median \(asked[asked.count / 2]) ms, p95 \(asked[min(asked.count - 1, asked.count * 95 / 100)]) ms, slowest \(asked[asked.count - 1]) ms") }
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
        real.setHandlers(onDelta: onDelta, onFinal: { [weak self] u in self?.lock.withLock { self?.turns.append(u.text) } })
    }
    func start() async throws { try await real.start() }
    func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async { await real.appendAudioChunk(chunk, speechOnset: speechOnset) }
    func commitTurn(endedAtMonotonicNS: UInt64) async { await real.commitTurn(endedAtMonotonicNS: endedAtMonotonicNS) }
    func stop() async { await real.stop() }
}
