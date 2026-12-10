import AVFoundation
import CoreMedia
import Foundation

/// Records a phone's screen (and audio) to a .mov without re-encoding the video.
final class Recorder {
    let url: URL
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private var audioInput: AVAssetWriterInput?
    private var audioFormat: CMAudioFormatDescription?
    private var started = false
    private var finished = false
    private var startTime = CMTime.invalid
    let videoFormat: CMVideoFormatDescription

    init(url: URL, videoFormat: CMVideoFormatDescription, audio: (sampleRate: Double, channels: Int)?) throws {
        self.url = url
        self.videoFormat = videoFormat
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else { throw RecorderError.cannotRecord }
        writer.add(videoInput)

        if let audio {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: audio.sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: UInt32(2 * audio.channels),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(2 * audio.channels),
                mChannelsPerFrame: UInt32(audio.channels),
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var format: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
            )
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audio.sampleRate,
                AVNumberOfChannelsKey: audio.channels,
                AVEncoderBitRateKey: 160_000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            if let format, writer.canAdd(input) {
                writer.add(input)
                audioInput = input
                audioFormat = format
            }
        }
        guard writer.startWriting() else {
            let error: Error = writer.error ?? RecorderError.cannotRecord
            throw error
        }
    }

    /// Video must begin on a key frame; earlier frames are skipped.
    func appendVideo(_ sample: CMSampleBuffer, isKeyframe: Bool) {
        guard !finished else { return }
        if !started {
            guard isKeyframe else { return }
            startTime = CMSampleBufferGetPresentationTimeStamp(sample)
            writer.startSession(atSourceTime: startTime)
            started = true
        }
        if videoInput.isReadyForMoreMediaData {
            videoInput.append(sample)
        }
    }

    func appendAudio(pcm16 bytes: [UInt8], pts: Int64, channels: Int) {
        guard started, !finished, let input = audioInput, let format = audioFormat, input.isReadyForMoreMediaData else { return }
        let time = CMTime(value: pts, timescale: 1_000_000)
        guard time >= startTime else { return }
        let frames = bytes.count / (2 * channels)
        guard frames > 0 else { return }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes.count, flags: 0, blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else { return }
        let copied = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard copied == kCMBlockBufferNoErr else { return }

        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: frames, presentationTimeStamp: time, packetDescriptions: nil,
            sampleBufferOut: &sample
        ) == noErr, let sample else { return }
        input.append(sample)
    }

    func finish(completion: @escaping (URL?) -> Void) {
        guard !finished else { return }
        finished = true
        guard started else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            completion(nil)
            return
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting { [writer, url] in
            completion(writer.status == .completed ? url : nil)
        }
    }

    enum RecorderError: Error, LocalizedError {
        case cannotRecord
        var errorDescription: String? { "This video format can't be recorded" }
    }
}
