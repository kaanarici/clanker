import Foundation

/// 20 ms RMS gate with an adaptive noise floor. While quiet it only keeps the last 540 ms of audio;
/// on sound it hands that pre-roll plus live audio to the recognizer until a 1 s quiet tail passes.
public struct WakeWordGate: Sendable {
    public static let frameMS = 20.0
    public static let preRollMS = 540.0
    public static let tailMS = 1000.0
    static let roomCutoffHz: Float = 180
    static let roomBoost: Float = 1.5

    public let sampleRate: Double
    public var sensitivity: WakeWordSensitivity {
        didSet { if sensitivity != oldValue { reset() } }
    }
    public private(set) var isOpen = false
    public private(set) var noiseFloor: Float = 0.002

    private var ring: [Float]
    private var ringWrite = 0
    private var ringCount = 0
    private var pending: [Float] = []
    private var tailFramesLeft = 0
    private var hpPrimed = false
    private var hpPrevIn: Float = 0
    private var hpPrevOut: Float = 0

    public init(sampleRate: Double = 24_000, sensitivity: WakeWordSensitivity = .balanced) {
        self.sampleRate = sampleRate
        self.sensitivity = sensitivity
        self.ring = Array(repeating: 0, count: Int(sampleRate * Self.preRollMS / 1000))
    }

    public var frameSize: Int { Int(sampleRate * Self.frameMS / 1000) }
    public var preRollCapacity: Int { ring.count }
    /// Audio held in memory right now (pre-roll plus an unfinished frame).
    public var bufferedSampleCount: Int { ringCount + pending.count }

    private var tailFrames: Int { Int(Self.tailMS / Self.frameMS) }
    private var minimumRMS: Float { sensitivity == .room ? 0.015 : 0.008 }
    private var floorRatio: Float { sensitivity == .room ? 4 : 3 }

    /// Drops every buffered sample and filter state.
    public mutating func reset() {
        ringWrite = 0
        ringCount = 0
        pending.removeAll()
        isOpen = false
        tailFramesLeft = 0
        hpPrimed = false
        hpPrevIn = 0
        hpPrevOut = 0
    }

    public mutating func process(_ samples: [Float]) -> WakeWordGateOutput {
        pending.append(contentsOf: samples)
        var out = WakeWordGateOutput()
        let size = frameSize
        var start = 0
        while pending.count - start >= size {
            let frame = conditioned(Array(pending[start..<start + size]))
            start += size
            processFrame(frame, into: &out)
        }
        pending.removeFirst(start)
        return out
    }

    private mutating func processFrame(_ frame: [Float], into out: inout WakeWordGateOutput) {
        let rms = (frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(1, frame.count))).squareRoot()
        let loud = rms > max(minimumRMS, noiseFloor * floorRatio)
        if isOpen {
            out.samples += frame
            if loud {
                tailFramesLeft = tailFrames
            } else {
                tailFramesLeft -= 1
                if tailFramesLeft <= 0 { isOpen = false; out.ended = true }
            }
        } else if loud {
            out.onset = true
            out.samples += preRoll() + frame
            ringWrite = 0
            ringCount = 0
            isOpen = true
            tailFramesLeft = tailFrames
        } else {
            for s in frame {
                ring[ringWrite] = s
                ringWrite = (ringWrite + 1) % ring.count
            }
            ringCount = min(ring.count, ringCount + frame.count)
            // Falls fast, rises slowly, so a steady hum raises the bar but a voice doesn't.
            noiseFloor = max(0.0001, rms < noiseFloor ? noiseFloor * 0.8 + rms * 0.2 : noiseFloor * 0.98 + rms * 0.02)
        }
    }

    private func preRoll() -> [Float] {
        let start = (ringWrite - ringCount + ring.count) % ring.count
        return (0..<ringCount).map { ring[(start + $0) % ring.count] }
    }

    /// Room mode: first-order high-pass near 180 Hz plus a mild boost, to drop desk thumps and AC rumble.
    private mutating func conditioned(_ frame: [Float]) -> [Float] {
        guard sensitivity == .room, let first = frame.first else { return frame }
        if !hpPrimed { hpPrevIn = first; hpPrevOut = 0; hpPrimed = true }
        let rc = 1 / (2 * Float.pi * Self.roomCutoffHz)
        let a = rc / (rc + 1 / Float(sampleRate))
        return frame.map { x in
            hpPrevOut = a * (hpPrevOut + x - hpPrevIn)
            hpPrevIn = x
            return hpPrevOut * Self.roomBoost
        }
    }
}

public struct WakeWordGateOutput: Equatable, Sendable {
    /// Audio for the recognizer; empty while the room is quiet.
    public var samples: [Float] = []
    /// Sound just started; `samples` begins with the pre-roll.
    public var onset = false
    /// The post-sound tail ran out; the utterance is over.
    public var ended = false
}
