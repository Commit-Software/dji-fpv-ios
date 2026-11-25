import CoreImage
import CoreMedia
import Foundation
import ImageIO
import QuartzCore
import VideoToolbox

/// Turns the goggles' raw H.264 byte stream into decodable frames.
///
/// The bytes arrive as an Annex-B stream (NAL units separated by 00 00 01). We split them, pick out the
/// SPS and PPS parameter sets to build a format description, and wrap each picture NAL as a CMSampleBuffer
/// in AVCC form (a 4-byte length in place of the start code). Because we join the stream partway through,
/// nothing is emitted until the first keyframe and its parameter sets have been seen.
final class H264Parser {
    /// (sample, isKeyframe). Called on whatever thread fed `parse`.
    var onSample: ((CMSampleBuffer, Bool) -> Void)?
    /// The picture size, once known.
    var onSize: ((Int, Int) -> Void)?

    private var buffer = Data()
    private var sps: [UInt8]?
    private var pps: [UInt8]?
    private var format: CMFormatDescription?
    private var sawKeyframe = false

    func reset() {
        buffer.removeAll(); sps = nil; pps = nil; format = nil; sawKeyframe = false
    }

    func parse(_ data: Data) {
        buffer.append(data)
        let bytes = [UInt8](buffer)
        // Offsets of every start code (00 00 01).
        var starts: [Int] = []
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 { starts.append(i); i += 3 } else { i += 1 }
        }
        guard starts.count >= 2 else { return }
        for k in 0 ..< starts.count - 1 {
            let nalStart = starts[k] + 3
            var nalEnd = starts[k + 1]
            if nalEnd - 1 > nalStart, bytes[nalEnd - 1] == 0 { nalEnd -= 1 } // trim a 4-byte start code's extra 0
            if nalEnd > nalStart { handle(Array(bytes[nalStart ..< nalEnd])) }
        }
        buffer = Data(bytes[starts[starts.count - 1]...]) // keep the unfinished tail
    }

    private func handle(_ nal: [UInt8]) {
        switch nal[0] & 0x1F {
        case 7:
            // The goggles label the stream level 5.2, far above what 1080p at 25 frames a second needs.
            // Smart displays and Chromecasts refuse anything over about 4.1 on the label alone, so say 4.1.
            var fixed = nal
            if fixed.count > 3, fixed[3] > 41 { fixed[3] = 41 }
            if sps != fixed { sps = fixed; format = nil }
        case 8: if pps != nal { pps = nal; format = nil }
        case 5, 1:
            guard ensureFormat(), let format else { return }
            let key = (nal[0] & 0x1F) == 5
            if key { sawKeyframe = true }
            guard sawKeyframe, let sample = makeSample(nal, format: format, key: key) else { return }
            onSample?(sample, key)
        default: break
        }
    }

    private func ensureFormat() -> Bool {
        if format != nil { return true }
        guard let sps, let pps else { return false }
        var made: CMFormatDescription?
        let ok = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p -> OSStatus in
                let pointers = [s.baseAddress!, p.baseAddress!]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &made)
            }
        }
        guard ok == noErr, let made else { return false }
        format = made
        let d = CMVideoFormatDescriptionGetDimensions(made)
        onSize?(Int(d.width), Int(d.height))
        return true
    }

    private func makeSample(_ nal: [UInt8], format: CMFormatDescription, key: Bool) -> CMSampleBuffer? {
        var avcc = [UInt8]()
        let n = UInt32(nal.count)
        avcc.append(contentsOf: [UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)])
        avcc.append(contentsOf: nal)

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let wrote = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        guard wrote == kCMBlockBufferNoErr else { return nil }

        var sample: CMSampleBuffer?
        var sizes = [avcc.count]
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sizes, sampleBufferOut: &sample) == noErr, let sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            // Say which pictures stand alone, so a segment of the HLS stream can start on one.
            if !key {
                CFDictionarySetValue(dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                CFDictionarySetValue(dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}

/// A recorded stretch of real goggle video, played round and round, for trying the screen, the Wi-Fi
/// sharing and casting without the goggles and the quad plugged in.
final class TestFeed {
    private var units: [Data] = []
    private var next = 0
    private var timer: Timer?

    init?() {
        guard let url = Bundle.main.url(forResource: "goggles-sample", withExtension: "h264"),
              let data = try? Data(contentsOf: url) else { return nil }
        // One piece per picture: each starts at an access unit delimiter (00 00 00 01 09).
        let mark = Data([0, 0, 0, 1, 9])
        var starts: [Int] = []
        var from = data.startIndex
        while let found = data.range(of: mark, in: from ..< data.endIndex) {
            starts.append(found.lowerBound)
            from = found.upperBound
        }
        guard starts.count > 2 else { return nil }
        for (i, start) in starts.enumerated() {
            units.append(data.subdata(in: start ..< (i + 1 < starts.count ? starts[i + 1] : data.endIndex)))
        }
    }

    func start(_ feed: @escaping (Data) -> Void) {
        stop()
        next = 0
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 25, repeats: true) { [weak self] _ in
            guard let self else { return }
            feed(self.units[self.next])
            self.next = (self.next + 1) % self.units.count
        }
    }

    func stop() { timer?.invalidate(); timer = nil }
}

/// Decodes samples to pictures and hands out JPEGs for the web stream, at a gentle rate.
final class JPEGTap {
    var onJPEG: ((Data) -> Void)?
    /// Every decoded picture, in order, for the smaller copy of the stream.
    var onImage: ((CVImageBuffer) -> Void)?
    var perSecond = 12.0
    var width = 960.0

    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private let context = CIContext(options: [.useSoftwareRenderer: false])
    private let space = CGColorSpaceCreateDeviceRGB()
    private var last = 0.0
    private let queue = DispatchQueue(label: "fpv.jpeg")

    func decode(_ sample: CMSampleBuffer) {
        queue.async { self.run(sample) }
    }

    func stop() {
        queue.async {
            if let s = self.session { VTDecompressionSessionInvalidate(s) }
            self.session = nil; self.format = nil
        }
    }

    private func run(_ sample: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(sample) else { return }
        if session == nil || format != fmt {
            if let s = session { VTDecompressionSessionInvalidate(s) }
            session = nil; format = fmt
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var made: VTDecompressionSession?
            guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt,
                decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
                outputCallback: nil, decompressionSessionOut: &made) == noErr else { return }
            session = made
        }
        guard let session else { return }
        _ = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard let self, status == noErr, let image else { return }
            self.onImage?(image)
            let now = CACurrentMediaTime()
            guard now - self.last >= 1.0 / self.perSecond else { return }
            self.last = now
            self.encode(image)
        }
    }

    private func encode(_ image: CVImageBuffer) {
        var ci = CIImage(cvImageBuffer: image)
        let scale = min(1, width / ci.extent.width)
        if scale < 1 { ci = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.5,
        ]
        if let data = context.jpegRepresentation(of: ci, colorSpace: space, options: options) {
            onJPEG?(data)
        }
    }
}

/// Makes a 720p copy of the video. Smart displays (the Nest Hub kind) cannot play anything larger,
/// so the stream is offered in both sizes and each device takes the one it can show.
final class Shrinker {
    /// (sample, isKeyframe), ready for an HLS writer.
    var onSample: ((CMSampleBuffer, Bool) -> Void)?
    private var session: VTCompressionSession?
    private var frame: Int64 = 0
    private let queue = DispatchQueue(label: "fpv.shrink")

    func encode(_ image: CVImageBuffer) {
        queue.async { self.run(image) }
    }

    func stop() {
        queue.async {
            if let s = self.session { VTCompressionSessionInvalidate(s) }
            self.session = nil; self.frame = 0
        }
    }

    private func run(_ image: CVImageBuffer) {
        if session == nil {
            var made: VTCompressionSession?
            guard VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: 1280, height: 720,
                codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made) == noErr,
                let made else { return }
            let set = { (key: CFString, value: CFTypeRef) in _ = VTSessionSetProperty(made, key: key, value: value) }
            set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_3_1)
            set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
            set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 12 as CFNumber) // two keyframes a second, one per piece of the stream
            set(kVTCompressionPropertyKey_ExpectedFrameRate, 25 as CFNumber)
            set(kVTCompressionPropertyKey_AverageBitRate, 3_000_000 as CFNumber)
            VTCompressionSessionPrepareToEncodeFrames(made)
            session = made
        }
        guard let session else { return }
        let time = CMTime(value: frame, timescale: 25)
        frame += 1
        _ = VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: time,
            duration: CMTime(value: 1, timescale: 25), frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self, status == noErr, let sample else { return }
            var key = true
            if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false), CFArrayGetCount(list) > 0 {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFDictionary.self)
                key = !CFDictionaryContainsKey(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
            }
            self.onSample?(sample, key)
        }
    }
}
