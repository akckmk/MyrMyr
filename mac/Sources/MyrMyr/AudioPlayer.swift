import AVFoundation
import Foundation

/// Plays the phone's audio (16-bit PCM) on the Mac with low latency.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let channels: Int
    private let lock = NSLock()
    private var queued = 0
    /// About 200 ms of audio; anything beyond that is dropped so sound stays in sync.
    private let maxQueued = 10

    var muted = false {
        didSet { node.volume = muted ? 0 : 1 }
    }

    init?(sampleRate: Double, channels: Int) {
        guard channels > 0, channels <= 2,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))
        else { return nil }
        self.format = format
        self.channels = channels
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            NSLog("MyrMyr: audio engine failed: \(error)")
            return nil
        }
        node.play()
    }

    func play(pcm16 bytes: [UInt8]) {
        let frameCount = bytes.count / (2 * channels)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let out = buffer.floatChannelData
        else { return }

        lock.lock()
        if queued >= maxQueued { lock.unlock(); return }
        queued += 1
        lock.unlock()

        buffer.frameLength = AVAudioFrameCount(frameCount)
        bytes.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for frame in 0..<frameCount {
                for ch in 0..<channels {
                    let s = Int16(littleEndian: samples[frame * channels + ch])
                    out[ch][frame] = Float(s) / 32768
                }
            }
        }
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.queued -= 1; self.lock.unlock()
        }
    }

    func stop() {
        node.stop()
        engine.stop()
    }
}
