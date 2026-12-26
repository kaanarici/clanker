import AVFoundation

/// Original synthesized UI voice chimes (zero external copyrighted audio assets).
public final class VoiceCueSynthesizer: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    public init() {}

    public func playCue(isStart: Bool) {
        let sampleRate = 48_000.0
        let duration = isStart ? 0.14 : 0.16
        let frameCount = AVAudioFrameCount(sampleRate * duration)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else { return }
        buffer.frameLength = frameCount

        let f0: Double = isStart ? 523.25 : 659.25 // C5 -> E5 on start, E5 -> C5 on end
        let f1: Double = isStart ? 659.25 : 493.88
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frameCount) {
                let t = Double(i) / sampleRate
                let u = t / duration
                let freq = f0 + (f1 - f0) * min(1.0, u * 1.35)
                let env = sin(Double.pi * min(1.0, u)) * exp(-u * 2.2)
                channel[i] = Float(0.14 * env * sin(2.0 * Double.pi * freq * t))
            }
        }

        lock.withLock {
            let audioEngine = engine ?? AVAudioEngine()
            let node = player ?? AVAudioPlayerNode()
            if engine == nil {
                audioEngine.attach(node)
                audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
                engine = audioEngine
                player = node
            }
            do {
                if !audioEngine.isRunning {
                    try audioEngine.start()
                }
                node.stop()
                node.scheduleBuffer(buffer, at: nil, options: [])
                node.play()
            } catch {
                // Audio output unavailable (e.g. headless CI) — fail silently.
            }
        }
    }
}
