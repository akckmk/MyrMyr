import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Turns the phone's H.264 stream into frames the Mac can show and record.
final class VideoDecoder {
    /// Called with each compressed sample (for recording) before it is decoded.
    var onCompressedSample: ((CMSampleBuffer, Bool) -> Void)?
    /// Called with each decoded frame.
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// Called when the decoder needs a fresh key frame from the phone.
    var onNeedKeyframe: (() -> Void)?

    private(set) var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sps: [UInt8] = []
    private var pps: [UInt8] = []
    private var waitingForKeyframe = true

    var dimensions: CMVideoDimensions? {
        formatDescription.map { CMVideoFormatDescriptionGetDimensions($0) }
    }

    func handleConfig(_ data: [UInt8]) {
        for nal in H264.splitAnnexB(data) {
            storeParameterSet(nal)
        }
        rebuildFormatIfNeeded(force: true)
    }

    func handleFrame(_ data: [UInt8], pts: Int64, isKeyframe: Bool) {
        var units: [[UInt8]] = []
        var changed = false
        for nal in H264.splitAnnexB(data) {
            guard let first = nal.first else { continue }
            switch first & 0x1F {
            case 7, 8:
                changed = storeParameterSet(nal) || changed
            case 9:
                continue // access unit delimiter
            default:
                units.append(nal)
            }
        }
        if changed { rebuildFormatIfNeeded(force: true) }
        guard !units.isEmpty, let format = formatDescription else { return }

        let containsIDR = units.contains { ($0.first ?? 0) & 0x1F == 5 }
        let key = isKeyframe || containsIDR
        if waitingForKeyframe {
            guard key else { return }
            waitingForKeyframe = false
        }

        guard let sample = makeSample(units: units, format: format, pts: pts, isKeyframe: key) else { return }
        onCompressedSample?(sample, key)
        decode(sample)
    }

    func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        formatDescription = nil
        waitingForKeyframe = true
    }

    // MARK: - Internals

    @discardableResult
    private func storeParameterSet(_ nal: [UInt8]) -> Bool {
        guard let first = nal.first else { return false }
        switch first & 0x1F {
        case 7 where nal != sps: sps = nal; return true
        case 8 where nal != pps: pps = nal; return true
        default: return false
        }
    }

    private func rebuildFormatIfNeeded(force: Bool) {
        guard !sps.isEmpty, !pps.isEmpty else { return }
        var newFormat: CMFormatDescription?
        let status: OSStatus = sps.withUnsafeBufferPointer { spsPtr in
            pps.withUnsafeBufferPointer { ppsPtr in
                let pointers: [UnsafePointer<UInt8>] = [spsPtr.baseAddress!, ppsPtr.baseAddress!]
                let sizes: [Int] = [spsPtr.count, ppsPtr.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat
                )
            }
        }
        guard status == noErr, let newFormat else {
            NSLog("MyrMyr: bad H.264 parameters (\(status))")
            return
        }
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: newFormat) {
            formatDescription = newFormat
            return
        }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        formatDescription = newFormat
        waitingForKeyframe = true
        createSession(format: newFormat)
        onNeedKeyframe?()
    }

    private func createSession(format: CMVideoFormatDescription) {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        if status != noErr { NSLog("MyrMyr: decoder create failed (\(status))") }
        if let newSession {
            VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        session = newSession
    }

    private func makeSample(units: [[UInt8]], format: CMVideoFormatDescription, pts: Int64, isKeyframe: Bool) -> CMSampleBuffer? {
        // Annex-B -> AVCC: replace start codes with 4-byte big-endian lengths.
        var avcc = [UInt8]()
        avcc.reserveCapacity(units.reduce(0) { $0 + $1.count + 4 })
        for unit in units {
            let n = UInt32(unit.count)
            avcc.append(UInt8(n >> 24)); avcc.append(UInt8((n >> 16) & 0xFF))
            avcc.append(UInt8((n >> 8) & 0xFF)); avcc.append(UInt8(n & 0xFF))
            avcc.append(contentsOf: unit)
        }

        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: 0, blockBufferOut: &block
        )
        guard status == kCMBlockBufferNoErr, let block else { return nil }
        status = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: pts, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = avcc.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { return nil }
        if !isKeyframe, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }

    private func decode(_ sample: CMSampleBuffer) {
        guard let session else { return }
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, pts, _ in
            guard status == noErr, let imageBuffer else { return }
            self?.onFrame?(imageBuffer, pts)
        }
        if status != noErr {
            NSLog("MyrMyr: decode failed (\(status)); asking for a key frame")
            waitingForKeyframe = true
            if status == kVTInvalidSessionErr, let format = formatDescription {
                VTDecompressionSessionInvalidate(session)
                self.session = nil
                createSession(format: format)
            }
            onNeedKeyframe?()
        }
    }
}

enum H264 {
    /// Splits an Annex-B byte stream (00 00 01 / 00 00 00 01 start codes) into NAL units.
    static func splitAnnexB(_ data: [UInt8]) -> [[UInt8]] {
        var units: [[UInt8]] = []
        var i = 0
        var unitStart = -1
        let n = data.count
        while i + 2 < n {
            if data[i] == 0, data[i + 1] == 0, data[i + 2] == 1 {
                if unitStart >= 0 {
                    var end = i
                    if end > unitStart, data[end - 1] == 0 { end -= 1 } // 4-byte start code
                    if end > unitStart { units.append(Array(data[unitStart..<end])) }
                }
                i += 3
                unitStart = i
            } else {
                i += 1
            }
        }
        if unitStart >= 0, unitStart < n {
            units.append(Array(data[unitStart..<n]))
        } else if unitStart < 0, !data.isEmpty {
            units.append(data) // no start codes: treat as a single unit
        }
        return units
    }
}
