import Foundation

/// Persistent USD spend cap for live API runs. Cost is computed from `usage` on completed responses.
public final class LiveBudget: @unchecked Sendable {
    public struct Rates: Sendable {
        public let input: Double, cachedInput: Double, output: Double
        public var audioInput: Double = 0, imageInput: Double = 0
    }

    private let fileURL: URL
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "clanker.budget.io", qos: .utility)
    private var spent: Double
    private var cap: Double
    /// Called with the new total after each recorded response (on the socket's thread).
    public var onChange: (@Sendable (Double) -> Void)?

    /// Spending stops once the total reaches this many US dollars (the user's setting).
    public var capUSD: Double {
        get { lock.withLock { cap } }
        set { lock.withLock { cap = max(0, newValue) } }
    }

    public init(capUSD: Double, fileURL: URL = LiveBudget.defaultFileURL) {
        self.cap = max(0, capUSD)
        self.fileURL = fileURL
        let data = try? Data(contentsOf: fileURL)
        spent = data.flatMap { try? JSONDecoder().decode([String: Double].self, from: $0)["spent_usd"] } ?? 0
    }

    public static var defaultFileURL: URL { UserFiles.folder.appendingPathComponent("spend.json") }

    public var spentUSD: Double { lock.withLock { spent } }
    public var allowsMore: Bool { lock.withLock { spent < cap } }

    /// Per-million-token USD rates. Fast doubles Standard on OpenAI models; local loopback endpoints bill $0.
    public static func rates(model: String, tier: ModelSpeedTier, isLocal: Bool = false) -> Rates {
        if isLocal {
            return Rates(input: 0, cachedInput: 0, output: 0)
        }
        let lower = model.lowercased()
        if lower.contains("realtime") {
            return Rates(input: 4.0, cachedInput: 0.40, output: 24.0, audioInput: 32.0, imageInput: 5.0)
        }
        if lower.contains("claude") {
            if lower.contains("haiku") {
                return Rates(input: 1.0, cachedInput: 0.10, output: 5.0)
            }
            if lower.contains("opus") || lower.contains("fable") {
                return Rates(input: 15.0, cachedInput: 1.50, output: 75.0)
            }
            return Rates(input: 3.0, cachedInput: 0.30, output: 15.0)
        }
        if lower.contains("gemini") {
            if lower.contains("flash") {
                return Rates(input: 0.30, cachedInput: 0.075, output: 2.50)
            }
            return Rates(input: 2.0, cachedInput: 0.50, output: 12.0)
        }
        if lower.contains("luna") {
            return Rates(input: 0.10, cachedInput: 0.01, output: 0.50)
        }
        let base: Rates = lower.contains("terra")
            ? Rates(input: 1.0, cachedInput: 0.05, output: 5.0)
            : Rates(input: 2.0, cachedInput: 0.10, output: 10.0)
        let m: Double = tier == .fast ? 2 : 1
        return Rates(input: base.input * m, cachedInput: base.cachedInput * m, output: base.output * m)
    }

    @discardableResult
    public func record(usage: [String: Any], model: String, tier: ModelSpeedTier, isLocal: Bool = false) -> Double {
        let input = SafeJSON.tokens(usage["input_tokens"]) ?? 0
        let details = usage["input_tokens_details"] as? [String: Any]
        let cached = SafeJSON.tokens(details?["cached_tokens"]) ?? 0
        let output = SafeJSON.tokens(usage["output_tokens"]) ?? 0
        let r = Self.rates(model: model, tier: tier, isLocal: isLocal)
        // Realtime splits fresh input into audio and image tokens; priced as fresh (cache hits cost far less).
        let audio = r.audioInput > 0 ? SafeJSON.tokens(details?["audio_tokens"]) ?? 0 : 0
        let image = r.imageInput > 0 ? SafeJSON.tokens(details?["image_tokens"]) ?? 0 : 0
        // Cache writes bill at 1.25× input (30-minute lifetime).
        let writes = SafeJSON.tokens(details?["cache_write_tokens"]) ?? 0
        let text = max(0, input - cached - writes - audio - image)
        let cost = (Double(text) * r.input + Double(writes) * r.input * 1.25 + Double(cached) * r.cachedInput
                    + Double(audio) * r.audioInput + Double(image) * r.imageInput + Double(output) * r.output) / 1_000_000
        add(cost)
        return cost
    }

    /// Live transcription is billed by the minute of audio sent, silence included.
    public static let transcriptionUSDPerSecond = 0.017 / 60

    public func add(_ cost: Double) {
        guard cost.isFinite, cost > 0 else { return }
        let total = lock.withLock { () -> Double in
            spent += cost
            return spent
        }
        let url = fileURL
        writeQueue.sync {
            if let data = try? JSONEncoder().encode(["spent_usd": total]) {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
        }
        onChange?(total)
    }
}
