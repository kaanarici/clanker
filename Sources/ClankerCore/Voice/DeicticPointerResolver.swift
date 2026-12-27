import CoreGraphics
import Foundation

public struct DeicticPointerResolver: Sendable {
    /// Ordered longest-first so multi-word phrases ("this one", "right here") match before single words.
    public static let deicticPhrases: [[String]] = [
        ["the", "one", "right", "here"],
        ["right", "here"],
        ["over", "here"],
        ["right", "there"],
        ["this", "one"],
        ["that", "one"],
        ["this", "button"],
        ["that", "button"],
        ["this", "item"],
        ["that", "item"],
        ["this", "box"],
        ["this", "tab"],
        ["this", "link"],
        ["this"],
        ["that"],
        ["here"]
    ]

    /// How much of the screen around the spot goes along, as a share of its width and height.
    private static let cropSide = 0.26

    public init() {}

    public func findDeicticSpan(in words: [TimedWord]) -> (phrase: String, startNS: UInt64, endNS: UInt64)? {
        guard !words.isEmpty else { return nil }
        let normalized = words.map { Self.normalizeToken($0.word) }

        for phraseTokens in Self.deicticPhrases {
            let plen = phraseTokens.count
            guard normalized.count >= plen else { continue }
            for i in 0...(normalized.count - plen) {
                var matched = true
                for j in 0..<plen {
                    if normalized[i + j] != phraseTokens[j] {
                        matched = false
                        break
                    }
                }
                if matched {
                    return (
                        phraseTokens.joined(separator: " "),
                        words[i].startMonotonicNS,
                        words[i + plen - 1].endMonotonicNS
                    )
                }
            }
        }
        return nil
    }

    public func resolve(
        utterance: TranscriptUtterance,
        cursorLog: CursorTrajectoryLog,
        observation: Observation,
        frameImage: CGImage? = nil
    ) -> DeicticCropAttachment? {
        guard let span = findDeicticSpan(in: utterance.words) else {
            return nil
        }
        guard let cursorCG = cursorLog.centroid(from: span.startNS, to: span.endNS) else { return nil }

        let bounds = observation.transform.targetBoundsCG
        guard cursorCG.x.isFinite, cursorCG.y.isFinite, bounds.width > 0, bounds.height > 0,
              bounds.contains(cursorCG) else { return nil }
        let rawNormX = (cursorCG.x - bounds.origin.x) / bounds.width
        let rawNormY = (cursorCG.y - bounds.origin.y) / bounds.height
        let normPt = CGPoint(
            x: max(0.0, min(1.0, rawNormX)),
            y: max(0.0, min(1.0, rawNormY))
        )

        let side = Self.cropSide
        let cropRect = CGRect(x: max(0, min(1 - side, normPt.x - side / 2)), y: max(0, min(1 - side, normPt.y - side / 2)), width: side, height: side)

        let cropJPEG = frameImage.flatMap {
            FrameChangeDetector.encodeJPEG(cgImage: $0, normalizedCrop: cropRect, maxSide: 512, quality: 0.82)
        }

        return DeicticCropAttachment(phrase: span.phrase, normalizedPoint: normPt, cropJPEGData: cropJPEG)
    }

    private static func normalizeToken(_ raw: String) -> String {
        raw.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}

public struct DeicticCropAttachment: Equatable, Sendable {
    public let phrase: String
    public let normalizedPoint: CGPoint
    public let cropJPEGData: Data?
}

/// Bounded ring buffer of physical mouse positions stamped with monotonic nanoseconds
/// so spoken deictic references ("this one", "right here") resolve to what the user
/// pointed at while speaking those exact words.
public final class CursorTrajectoryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [CursorSample] = []
    private let maxSamples: Int
    private let retentionNS: UInt64

    public init(maxSamples: Int = 2048, retentionSeconds: Double = 30.0) {
        self.maxSamples = max(16, maxSamples)
        self.retentionNS = UInt64(max(1.0, retentionSeconds) * 1_000_000_000.0)
    }

    public func record(
        pointCG: CGPoint,
        displayID: UInt32 = CGMainDisplayID(),
        atMonotonicNS timestampNS: UInt64 = LiveClock.monotonicNanoseconds()
    ) {
        lock.withLock {
            if let last = samples.last, timestampNS < last.monotonicNS {
                // Keep chronological ordering if out-of-order test sample arrives
                let idx = samples.firstIndex { $0.monotonicNS > timestampNS } ?? samples.endIndex
                samples.insert(CursorSample(monotonicNS: timestampNS, pointCG: pointCG, displayID: displayID), at: idx)
            } else {
                samples.append(CursorSample(monotonicNS: timestampNS, pointCG: pointCG, displayID: displayID))
            }

            if let newest = samples.last?.monotonicNS, newest > retentionNS {
                let cutoff = newest - retentionNS
                if let firstValid = samples.firstIndex(where: { $0.monotonicNS >= cutoff }), firstValid > 0 {
                    samples.removeFirst(firstValid)
                }
            }
            if samples.count > maxSamples {
                samples.removeFirst(samples.count - maxSamples)
            }
        }
    }

    public func count() -> Int {
        lock.withLock { samples.count }
    }

    public func latestPointCG() -> CGPoint? {
        lock.withLock { samples.last?.pointCG }
    }

    public func clear() {
        lock.withLock { samples.removeAll() }
    }

    /// Returns an interpolated (or nearest within `maxToleranceNS`) cursor sample at `targetNS`.
    public func sample(atMonotonicNS targetNS: UInt64, maxToleranceNS: UInt64 = 500_000_000) -> CursorSample? {
        lock.withLock {
            guard !samples.isEmpty else { return nil }
            if samples.count == 1 {
                let only = samples[0]
                let diff = targetNS >= only.monotonicNS ? (targetNS - only.monotonicNS) : (only.monotonicNS - targetNS)
                return diff <= maxToleranceNS ? only : nil
            }

            if targetNS <= samples[0].monotonicNS {
                let diff = samples[0].monotonicNS - targetNS
                return diff <= maxToleranceNS ? samples[0] : nil
            }
            if targetNS >= samples[samples.count - 1].monotonicNS {
                let diff = targetNS - samples[samples.count - 1].monotonicNS
                return diff <= maxToleranceNS ? samples[samples.count - 1] : nil
            }

            // Binary search for bracketing pair
            var lo = 0
            var hi = samples.count - 1
            while lo + 1 < hi {
                let mid = (lo + hi) / 2
                if samples[mid].monotonicNS <= targetNS {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let a = samples[lo]
            let b = samples[hi]
            if a.monotonicNS == b.monotonicNS {
                return a
            }
            let span = Double(b.monotonicNS - a.monotonicNS)
            let t = CGFloat(Double(targetNS - a.monotonicNS) / span)
            let pt = CGPoint(
                x: a.pointCG.x + (b.pointCG.x - a.pointCG.x) * t,
                y: a.pointCG.y + (b.pointCG.y - a.pointCG.y) * t
            )
            return CursorSample(monotonicNS: targetNS, pointCG: pt, displayID: t < 0.5 ? a.displayID : b.displayID)
        }
    }

    /// The middle of where the cursor was from `startNS` to `endNS`.
    public func centroid(from startNS: UInt64, to endNS: UInt64) -> CGPoint? {
        let inWindow = lock.withLock { samples.filter { $0.monotonicNS >= startNS && $0.monotonicNS <= endNS } }.map(\.pointCG)
        guard !inWindow.isEmpty else { return sample(atMonotonicNS: startNS + (max(startNS, endNS) - startNS) / 2)?.pointCG }
        return CGPoint(x: inWindow.map(\.x).reduce(0, +) / CGFloat(inWindow.count), y: inWindow.map(\.y).reduce(0, +) / CGFloat(inWindow.count))
    }
}

public struct CursorSample: Equatable, Codable, Sendable {
    public let monotonicNS: UInt64
    public let pointCG: CGPoint
    public let displayID: UInt32
}
