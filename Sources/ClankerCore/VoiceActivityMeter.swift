import Accelerate
import Foundation

/// Real-time speech activity detector, 85 Hz high-pass front-end, 8-band energy meter, and
/// prosodic turn-end model with adaptive noise floor.
/// A completed utterance commits early once silence passes the turn-end window (`fastEndSilenceMS`),
/// ambiguous or abrupt stops wait `endSilenceMS`, and mid-phrase transcripts hold to `holdSilenceMS`.
public final class VoiceActivityMeter: @unchecked Sendable {
    /// Default fallback end-of-speech silence for ambiguous/abrupt stops.
    public static let defaultEndSilenceMS = 960
    public static let defaultHoldSilenceMS = 1600
    /// Fast end-of-speech silence used when acoustic/prosodic cues confirm a completed turn.
    public static let fastEndSilenceMS = 440
    public static let moderateEndSilenceMS = 540
    /// Minimum sustained voiced duration before raising speech onset (rejects 20–80 ms keyboard/mouse clicks).
    static let minOnsetMS = 140
    /// High-pass cutoff (Hz) suppressing DC offset, desk thumps, 50/60 Hz hum, and HVAC rumble.
    public static let highPassCutoffHz: Float = 85.0

    private static let bandFreqs: [Float] = [180, 340, 580, 920, 1400, 2100, 3100, 4400]

    private let lock = NSLock()
    private var smoothedLevel: Float = 0
    private var noiseFloor: Float = 0.012
    private var consecutiveSpeechMS: Double = 0
    /// Clearly voiced time inside the onset run: real speech has some, clicks and fans have none.
    private var onsetVoicedMS: Double = 0
    private var silentMS: Double = 0
    private var speaking = false
    public var isSpeaking: Bool { lock.withLock { speaking } }

    // Causal 2nd-order Butterworth 85 Hz high-pass filter state.
    private var hpRate: Double = 0
    private var hpB0: Float = 1
    private var hpB1: Float = 0
    private var hpB2: Float = 0
    private var hpA1: Float = 0
    private var hpA2: Float = 0
    private var hpX1: Float = 0
    private var hpX2: Float = 0
    private var hpY1: Float = 0
    private var hpY2: Float = 0

    // Cached Hann window & Goertzel coefficients for fast zero-trig per-frame analysis.
    private var cachedWindowLength: Int = 0
    private var cachedHannWindow: [Float] = []
    private var cachedGoertzelRate: Double = 0
    private var cachedGoertzelCoeffs: [Float] = []

    // Per-utterance prosodic & cadence state for turn-end estimation.
    private var utteranceVoicedMS: Double = 0
    private var longestInternalPauseMS: Double = 0
    private var recentVoicedRMS: [Float] = []
    private var utteranceF0History: [Float] = []
    private var recentVoicedF0: [Float] = []
    /// Turn-completion probability (0...1) computed at the last turn-end check.
    public var lastTurnEndProbability: Float { lock.withLock { turnEndProbability } }
    private var turnEndProbability: Float = 0

    public var endSilenceMS: Int {
        get { lock.withLock { _endSilenceMS } }
        set { lock.withLock { _endSilenceMS = max(60, newValue) } }
    }
    public var holdSilenceMS: Int {
        get { lock.withLock { _holdSilenceMS } }
        set { lock.withLock { _holdSilenceMS = max(60, newValue) } }
    }
    /// Set from live transcript partials: the words so far stop mid-phrase, so wait for the hold.
    public var transcriptLooksUnfinished: Bool {
        get { lock.withLock { _unfinished } }
        set { lock.withLock { _unfinished = newValue } }
    }
    /// The silence that ended the last turn.
    public var lastEndSilenceMS: Int { lock.withLock { endedAfterMS } }
    private var endedAfterMS = 0
    private var _endSilenceMS: Int
    private var _holdSilenceMS: Int
    private var _unfinished = false

    private let attackCoeff: Float = 0.42
    private let releaseCoeff: Float = 0.14
    private let speakingThresholdMultiplier: Float = 2.6
    private let minSpeakingRMS: Float = 0.032
    private let minHoldRMS: Float = 0.018

    public init(
        endSilenceMS: Int = VoiceActivityMeter.defaultEndSilenceMS,
        holdSilenceMS: Int = VoiceActivityMeter.defaultHoldSilenceMS
    ) {
        _endSilenceMS = max(60, endSilenceMS)
        _holdSilenceMS = max(60, holdSilenceMS)
    }

    private func ensureFilterLocked(sampleRate rate: Double) {
        guard rate > 0, rate != hpRate else { return }
        hpRate = rate
        let w0 = 2.0 * Double.pi * Double(Self.highPassCutoffHz) / rate
        let c = cos(w0)
        let s = sin(w0)
        let alpha = s / sqrt(2.0)
        let a0 = 1.0 + alpha
        hpB0 = Float(((1.0 + c) * 0.5) / a0)
        hpB1 = Float(-(1.0 + c) / a0)
        hpB2 = Float(((1.0 + c) * 0.5) / a0)
        hpA1 = Float((-2.0 * c) / a0)
        hpA2 = Float((1.0 - alpha) / a0)
        hpX1 = 0; hpX2 = 0; hpY1 = 0; hpY2 = 0
    }

    private func ensureAnalysisTablesLocked(windowLength n: Int, sampleRate rate: Double) {
        if cachedWindowLength != n {
            cachedWindowLength = n
            if n <= 1 {
                cachedHannWindow = [Float](repeating: 1.0, count: n)
            } else {
                let inv = 2.0 * Float.pi / Float(n - 1)
                // Multiply by 2.0 to compensate Hann coherent gain (0.5).
                cachedHannWindow = (0..<n).map { i in 1.0 - cos(inv * Float(i)) }
            }
        }
        if cachedGoertzelRate != rate {
            cachedGoertzelRate = rate
            let sr = Float(max(1.0, rate))
            cachedGoertzelCoeffs = Self.bandFreqs.map { freq in
                2.0 * cos(2.0 * Float.pi * freq / sr)
            }
        }
    }

    private func highPassLocked(_ samples: [Float], sampleRate rate: Double) -> [Float] {
        ensureFilterLocked(sampleRate: rate)
        var out = [Float](repeating: 0, count: samples.count)
        var x1 = hpX1, x2 = hpX2, y1 = hpY1, y2 = hpY2
        let b0 = hpB0, b1 = hpB1, b2 = hpB2, a1 = hpA1, a2 = hpA2
        samples.withUnsafeBufferPointer { input in
            out.withUnsafeMutableBufferPointer { output in
                var i = 0
                while i < input.count {
                    let x = input[i]
                    let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                    x2 = x1; x1 = x
                    y2 = y1; y1 = y
                    output[i] = y
                    i += 1
                }
            }
        }
        hpX1 = x1; hpX2 = x2; hpY1 = y1; hpY2 = y2
        return out
    }

    /// Estimates pitch periodicity (0...1) and fundamental frequency (Hz) via normalized
    /// autocorrelation on a decimated frame (~6–8 kHz, 75–550 Hz pitch range).
    private static func estimateVoicing(_ samples: [Float], sampleRate rate: Double) -> (periodicity: Float, f0Hz: Float) {
        let maxWindow = min(samples.count, max(64, Int(rate * 0.025)))
        let startIdx = samples.count - maxWindow
        let dec = rate >= 20_000 ? 4 : 2
        let decCount = maxWindow / dec
        guard decCount >= 16 else { return (0, 0) }
        var decimated = [Float](repeating: 0, count: decCount)
        let invDec = 1.0 / Float(dec)
        for i in 0..<decCount {
            var acc: Float = 0
            let base = startIdx + i * dec
            for j in 0..<dec { acc += samples[base + j] }
            decimated[i] = acc * invDec
        }

        let decRate = rate / Double(dec)
        let minLag = max(2, Int(decRate / 550.0))
        let maxLag = min(decCount - 2, Int(decRate / 75.0))
        guard minLag <= maxLag else { return (0, 0) }

        var cumSq = [Float](repeating: 0, count: decCount + 1)
        for i in 0..<decCount {
            let x = decimated[i]
            cumSq[i + 1] = cumSq[i] + x * x
        }
        guard cumSq[decCount] > 1e-8 else { return (0, 0) }

        var bestR: Float = 0
        var bestLag = 0
        for lag in minLag...maxLag {
            let len = decCount - lag
            let e1 = cumSq[len]
            let e2 = cumSq[decCount] - cumSq[lag]
            let denom = sqrt(e1 * e2)
            guard denom > 1e-8 else { continue }
            let num = decimated.withUnsafeBufferPointer { d in
                var sum: Float = 0
                vDSP_dotpr(d.baseAddress!, 1, d.baseAddress! + lag, 1, &sum, vDSP_Length(len))
                return sum
            }
            let r = num / denom
            if r > bestR {
                bestR = r
                bestLag = lag
            }
        }
        let f0 = bestLag > 0 ? Float(decRate / Double(bestLag)) : 0
        return (max(0, min(1, bestR)), f0)
    }

    /// Quiet since the last sound of an utterance that hasn't ended yet.
    var pauseMS: Double { lock.withLock { speaking ? silentMS : .infinity } }

    /// The microphone closed: nobody is mid-sentence any more.
    func stopSpeaking() {
        lock.withLock {
            speaking = false
            silentMS = 0
            consecutiveSpeechMS = 0
            onsetVoicedMS = 0
            resetUtteranceProsodyLocked()
        }
    }

    private func resetUtteranceProsodyLocked() {
        utteranceVoicedMS = 0
        longestInternalPauseMS = 0
        recentVoicedRMS.removeAll(keepingCapacity: true)
        utteranceF0History.removeAll(keepingCapacity: true)
        recentVoicedF0.removeAll(keepingCapacity: true)
    }

    /// Evaluates prosodic turn-completion probability (0...1) from trailing energy rolloff,
    /// syllable amplitude modulation, final F0 lowering/settling, and sustained utterance substance.
    /// Abrupt mid-vowel stops, unmodulated flat tones, and brief hesitation bursts score low.
    private func evaluateTurnEndProbabilityLocked() -> Float {
        guard utteranceVoicedMS >= 320, recentVoicedRMS.count >= 4, utteranceF0History.count >= 4 else {
            return 0.0
        }
        let peakRMS = recentVoicedRMS.max() ?? 0
        let minRMS = recentVoicedRMS.min() ?? peakRMS
        guard peakRMS > 1e-5 else { return 0.0 }
        let lastRMS = recentVoicedRMS.last ?? peakRMS
        let endRatio = lastRMS / peakRMS
        let rmsSpread = 1.0 - (minRMS / peakRMS)

        let tailCount = min(2, recentVoicedRMS.count)
        let tailMean = recentVoicedRMS.suffix(tailCount).reduce(0, +) / Float(tailCount)
        let bodySlice = recentVoicedRMS.dropLast(tailCount)
        let bodyMean = bodySlice.isEmpty ? peakRMS : bodySlice.reduce(0, +) / Float(bodySlice.count)
        let dropRatio = tailMean / max(bodyMean, 1e-5)

        let sortedF0 = utteranceF0History.sorted()
        let medianF0 = sortedF0[sortedF0.count / 2]
        let tailF0Slice = recentVoicedF0.suffix(min(4, recentVoicedF0.count))
        let tailF0 = tailF0Slice.isEmpty ? medianF0 : tailF0Slice.reduce(0, +) / Float(tailF0Slice.count)
        let f0Ratio = tailF0 / max(medianF0, 1.0)

        // Require clear trailing energy release OR natural syllable modulation with final pitch lowering
        // (handles final plosive bursts like "export" while rejecting abrupt cutoffs and flat test tones).
        let hasSmoothRelease = endRatio <= 0.55 && dropRatio <= 0.76
        let hasModulatedFinalRelease = rmsSpread >= 0.45 && f0Ratio <= 0.85 && utteranceVoicedMS >= 500
        guard hasSmoothRelease || hasModulatedFinalRelease else { return 0.1 }

        var score: Float = 0.0
        // Smooth energy release / syllable modulation
        if endRatio <= 0.25 { score += 0.36 }
        else if endRatio <= 0.42 { score += 0.28 }
        else if endRatio <= 0.58 { score += 0.18 }
        else if rmsSpread >= 0.55 { score += 0.16 }

        // Trailing amplitude rolloff slope
        if dropRatio <= 0.48 { score += 0.26 }
        else if dropRatio <= 0.65 { score += 0.20 }
        else if dropRatio <= 0.78 { score += 0.12 }
        else if rmsSpread >= 0.55 { score += 0.10 }

        // Declarative / final pitch lowering (rising questions still finish when release + length are strong)
        if f0Ratio <= 0.80 { score += 0.24 }
        else if f0Ratio <= 0.92 { score += 0.16 }
        else if f0Ratio <= 1.05 { score += 0.08 }

        // Utterance substance (complete commands vs brief hesitations)
        if utteranceVoicedMS >= 800 { score += 0.18 }
        else if utteranceVoicedMS >= 480 { score += 0.12 }
        else { score += 0.08 }

        return min(1.0, score)
    }

    public func analyze(samples: [Float], sampleRate rate: Double = 24_000) -> (rms: Float, smoothed: Float, bands: [Float], isSpeech: Bool, speechOnset: Bool, speechEnd: Bool) {
        guard !samples.isEmpty else {
            return (0, 0, Array(repeating: 0, count: 8), false, false, false)
        }

        lock.lock()
        defer { lock.unlock() }

        let filtered = highPassLocked(samples, sampleRate: rate)

        // RMS and zero-crossing rate on the 85 Hz high-passed frame.
        var sumSq: Float = 0
        var zeroCrossings = 0
        filtered.withUnsafeBufferPointer { f in
            var prev = f[0], i = 0
            while i < f.count {
                let s = f[i]
                sumSq += s * s
                if (s >= 0) != (prev >= 0) { zeroCrossings += 1 }
                prev = s
                i += 1
            }
        }
        let rms = sqrt(sumSq / Float(filtered.count))
        let zcr = filtered.count > 1 ? Float(zeroCrossings) / Float(filtered.count - 1) : 0

        // Hann-windowed 8-band Goertzel speech spectrum (zero per-sample trig).
        let n = min(filtered.count, 480)
        ensureAnalysisTablesLocked(windowLength: n, sampleRate: rate)
        var windowed = [Float](repeating: 0, count: n)
        vDSP_vmul(filtered, 1, cachedHannWindow, 1, &windowed, 1, vDSP_Length(n))

        var bands = [Float](repeating: 0, count: 8)
        var logPowerSum: Double = 0
        var powerSum: Double = 0
        let invN = 1.0 / Float(max(1, n))
        for bi in 0..<8 {
            let coeff = cachedGoertzelCoeffs[bi]
            var s1: Float = 0
            var s2: Float = 0
            windowed.withUnsafeBufferPointer { w in
                var i = 0
                while i < n {
                    let s0 = w[i] + coeff * s1 - s2
                    s2 = s1
                    s1 = s0
                    i += 1
                }
            }
            let power = max(0, s1 * s1 + s2 * s2 - coeff * s1 * s2)
            let mag = sqrt(power) * invN
            bands[bi] = min(1.0, mag * 6.5)
            let bandPower = Double(mag * mag) + 1e-12
            logPowerSum += log(bandPower)
            powerSum += bandPower
        }
        let spectralFlatness = Float(exp(logPowerSum / 8.0) / max(powerSum / 8.0, 1e-12))
        let peakBand = bands.max() ?? 0
        let (periodicity, f0Hz): (Float, Float) = rms >= minHoldRMS * 0.85
            ? Self.estimateVoicing(filtered, sampleRate: rate)
            : (0, 0)

        let coeff = rms > smoothedLevel ? attackCoeff : releaseCoeff
        smoothedLevel = smoothedLevel + coeff * (rms - smoothedLevel)

        let chunkMS = Double(samples.count) / rate * 1000
        let onsetCutoff = max(minSpeakingRMS, noiseFloor * speakingThresholdMultiplier)
        let holdCutoff = max(minHoldRMS, noiseFloor * 1.9)

        // Onset needs sustained speech-band energy that isn't hiss; a real voice has consonants and
        // breathy frames, so only some of the run must be clearly voiced (counted in `onsetVoicedMS`).
        let frameSupportsOnset = rms >= onsetCutoff
            && peakBand >= 0.06
            && spectralFlatness <= 0.35
        let frameIsVoiced = periodicity >= 0.52 && spectralFlatness <= 0.22 && zcr <= 0.28

        // Hold during active speech keeps soft trailing consonants/fricatives attached to the utterance.
        let frameSupportsHold = rms >= holdCutoff
            && (peakBand >= 0.08 || (zcr > 0.18 && rms >= max(0.024, noiseFloor * 2.4)))
            && (spectralFlatness <= 0.35 || periodicity >= 0.45)

        let frameIsSpeech = speaking ? frameSupportsHold : frameSupportsOnset

        let wasSpeaking = speaking
        if frameIsSpeech {
            if speaking, silentMS > 0 {
                longestInternalPauseMS = max(longestInternalPauseMS, silentMS)
            }
            consecutiveSpeechMS += chunkMS
            if frameIsVoiced { onsetVoicedMS += chunkMS }
            silentMS = 0
            noiseFloor = noiseFloor * 0.995 + min(rms, noiseFloor * 1.5) * 0.005

            // Accumulate prosodic envelope & pitch history for active or onset-building speech.
            utteranceVoicedMS += chunkMS
            recentVoicedRMS.append(rms)
            if recentVoicedRMS.count > 16 { recentVoicedRMS.removeFirst() }
            if periodicity >= 0.52 && f0Hz >= 75 && f0Hz <= 500 {
                recentVoicedF0.append(f0Hz)
                if recentVoicedF0.count > 6 { recentVoicedF0.removeFirst() }
                utteranceF0History.append(f0Hz)
                if utteranceF0History.count > 120 { utteranceF0History.removeFirst() }
            }

            if consecutiveSpeechMS >= Double(Self.minOnsetMS) && (speaking || onsetVoicedMS >= Double(Self.minOnsetMS) * 0.4) {
                // A new utterance starts with no hold left over from the last transcript.
                if !speaking { _unfinished = false }
                speaking = true
            }
        } else {
            silentMS += chunkMS
            consecutiveSpeechMS = 0
            onsetVoicedMS = 0
            if !speaking {
                resetUtteranceProsodyLocked()
                // Adapt faster downward, steadily upward so continuous fans/hum settle into the floor.
                // Upward only by a bounded step, so a loud word that missed onset can't lift the floor over the voice.
                let adapted = rms < noiseFloor
                    ? noiseFloor * 0.85 + rms * 0.15
                    : noiseFloor * 0.94 + min(rms, noiseFloor * 1.5) * 0.06
                noiseFloor = max(0.004, min(0.12, adapted))
            } else {
                noiseFloor = max(0.004, noiseFloor * 0.97 + min(rms, noiseFloor * 1.5) * 0.03)
                let needed: Int
                if _unfinished {
                    needed = max(_endSilenceMS, _holdSilenceMS)
                    turnEndProbability = 0
                } else if _endSilenceMS <= Self.fastEndSilenceMS {
                    needed = _endSilenceMS
                    turnEndProbability = 1
                } else {
                    let pComplete = evaluateTurnEndProbabilityLocked()
                    turnEndProbability = pComplete
                    if pComplete >= 0.60 {
                        let baseFast = pComplete >= 0.75 ? Self.fastEndSilenceMS : Self.moderateEndSilenceMS
                        let cadenceFloor = longestInternalPauseMS > 0 ? Int(longestInternalPauseMS.rounded()) + 200 : 0
                        needed = min(_endSilenceMS, max(baseFast, cadenceFloor))
                    } else {
                        needed = _endSilenceMS
                    }
                }
                if silentMS >= Double(needed) {
                    speaking = false
                    endedAfterMS = needed
                    _unfinished = false
                    resetUtteranceProsodyLocked()
                }
            }
        }

        let normalizedMeter = min(1.0, smoothedLevel * 5.2)
        return (rms, normalizedMeter, bands, speaking, !wasSpeaking && speaking, wasSpeaking && !speaking)
    }
}

public enum SpeechEndpointer {
    private static let continuations: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "with", "from", "into", "onto",
        "my", "your", "this", "that", "these", "those", "then", "if", "is", "are", "was", "be", "it's", "its", "that's",
        "um", "umm", "uh", "uhh", "hmm", "er", "like", "maybe", "just", "actually", "basically", "wait", "also",
        "because", "where", "when", "which", "let", "can", "could", "would", "should",
        "click", "open", "type", "go", "find", "move", "drag", "scroll", "put", "select", "close", "circle", "draw",
        "write", "label", "highlight", "point", "show", "tell", "explain", "check", "search", "press",
    ]

    /// True when a live transcript stops mid-phrase ("open the", "click on", "and", trailing comma).
    public static func looksUnfinished(_ partial: String) -> Bool {
        let t = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = t.last else { return false }
        if ",;:-–—".contains(last) { return true }
        if ".?!".contains(last) { return false }
        let word = t.split(whereSeparator: { $0.isWhitespace }).last.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) } ?? ""
        return continuations.contains(word)
    }
}
