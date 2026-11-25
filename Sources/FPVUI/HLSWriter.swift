import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Repackages the goggle H.264 as live HLS, so players, AirPlay and Chromecast can take it.
///
/// A Chromecast cannot show a web page or motion JPEG; it plays proper video from an HLS playlist.
/// We feed the already-compressed frames (no re-encoding) into an AVAssetWriter set to HLS mode, which
/// hands back a fragmented-MP4 init segment and a run of media segments. Those, plus a sliding-window
/// playlist, are served by `Cast`. Frames are stamped at 25 fps since the goggle stream has no timing.
final class HLSWriter: NSObject, AVAssetWriterDelegate {
    private struct Segment { var seq: Int; var data: Data; var duration: Double }

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var frame: Int64 = 0
    private let fps: Int32 = 25
    private var initSegment: Data?
    private var segments: [Segment] = []
    private var nextSeq = 0
    /// How long each piece of the stream is, in frames at 25 a second, and how many pieces are kept.
    /// Short pieces and a short list keep a TV close to the live moment: a player starts about three
    /// pieces behind the newest one.
    private let pieceFrames: Int64
    private let window: Int

    init(pieceFrames: Int64 = 25, window: Int = 4) {
        (self.pieceFrames, self.window) = (pieceFrames, window)
    }
    private let lock = NSLock()
    private var complained = false
    /// Told what goes wrong, for the log.
    var onNote: ((String) -> Void)?

    var isReady: Bool { lock.withLock { initSegment != nil && !segments.isEmpty } }

    /// Begin a new stream. Call once the picture format is known, with a keyframe appended first.
    func start(format: CMFormatDescription) {
        stop()
        let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(value: pieceFrames, timescale: fps)
        writer.initialSegmentStartTime = .zero
        writer.delegate = self
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { onNote?("hls: cannot add the video input"); return }
        writer.add(input)
        guard writer.startWriting() else { onNote?("hls: could not start: \(String(describing: writer.error))"); return }
        complained = false
        onNote?("hls: started")
        writer.startSession(atSourceTime: .zero)
        (self.writer, self.input, frame) = (writer, input, 0)
    }

    func stop() {
        input?.markAsFinished()
        writer?.finishWriting {}
        writer = nil; input = nil
        lock.withLock { initSegment = nil; segments.removeAll(); nextSeq = 0 }
    }

    /// Add one compressed picture. Re-stamped onto a steady 25 fps clock.
    func append(_ sample: CMSampleBuffer) {
        guard let input, let writer else { return }
        guard writer.status == .writing else {
            if !complained { complained = true; onNote?("hls: writer stopped, status \(writer.status.rawValue): \(String(describing: writer.error))") }
            return
        }
        guard input.isReadyForMoreMediaData else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: fps),
                                        presentationTimeStamp: CMTime(value: frame, timescale: fps),
                                        decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
                                                    sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                    sampleBufferOut: &copy) == noErr, let copy else { return }
        if input.append(copy) { frame += 1 }
        else if !complained { complained = true; onNote?("hls: append failed at frame \(frame): \(String(describing: writer.error))") }
    }

    // MARK: Serving

    func playlist() -> String? {
        lock.withLock {
            guard initSegment != nil, let first = segments.first else { return nil }
            let target = Int(ceil(segments.map(\.duration).max() ?? 1))
            var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n"
            // Ask the player to sit three pieces behind live, not further.
            let behind = 3 * (segments.map(\.duration).max() ?? 1)
            text += "#EXT-X-SERVER-CONTROL:HOLD-BACK=\(String(format: "%.3f", behind))\n"
            text += "#EXT-X-MEDIA-SEQUENCE:\(first.seq)\n#EXT-X-MAP:URI=\"init.mp4\"\n"
            for seg in segments { text += "#EXTINF:\(String(format: "%.3f", seg.duration)),\nseg\(seg.seq).m4s\n" }
            return text
        }
    }

    func initData() -> Data? { lock.withLock { initSegment } }
    func segmentData(_ seq: Int) -> Data? { lock.withLock { segments.first { $0.seq == seq }?.data } }

    // MARK: AVAssetWriterDelegate

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType,
                     segmentReport: AVAssetSegmentReport?) {
        lock.withLock {
            switch segmentType {
            case .initialization:
                initSegment = data
                onNote?("hls: init segment \(data.count) bytes")
            case .separable:
                let duration = segmentReport?.trackReports.first?.duration.seconds ?? 1.0
                segments.append(Segment(seq: nextSeq, data: data, duration: duration))
                if nextSeq < 3 { onNote?("hls: segment \(nextSeq) \(data.count) bytes \(duration)s") }
                nextSeq += 1
                if segments.count > window { segments.removeFirst() }
            @unknown default:
                break
            }
        }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T { lock(); defer { unlock() }; return body() }
}
