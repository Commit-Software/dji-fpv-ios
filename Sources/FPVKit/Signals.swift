import AVFoundation
import CoreGraphics
import Foundation

/// Opens a recording. The Osmo 360's .OSV and the cameras' .LRF copies are ordinary MP4 files
/// under other names, so the system is told what they are.
public func asset(_ url: URL) -> AVURLAsset {
    let ext = url.pathExtension.lowercased()
    let options: [String: Any] = ext == "osv" || ext == "lrf" ? [AVURLAssetOverrideMIMETypeKey: "video/mp4"] : [:]
    return AVURLAsset(url: url, options: options)
}

private func window(_ start: Double?, _ length: Double?) -> CMTimeRange {
    CMTimeRange(start: CMTime(seconds: start ?? 0, preferredTimescale: 60000),
                duration: length.map { CMTime(seconds: $0, preferredTimescale: 60000) } ?? .positiveInfinity)
}

/// Mean absolute difference between consecutive pictures, `fps` times a second: about 1 for a
/// quad on the ground, 10 to 90 in flight. `crop` is the part of the picture looked at, as
/// fractions of it.
public func motionSamples(_ url: URL, fps: Int = Tune.sampleFPS, start: Double? = nil, length: Double? = nil,
                          crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) async throws -> [Double] {
    let source = asset(url)
    guard let track = try await source.loadTracks(withMediaType: .video).first else { return [] }
    let (w, h) = (160, 120)
    // The whole picture is decoded small enough that the cropped part comes out 160 wide.
    let fullW = Int((Double(w) / Double(crop.width)).rounded()), fullH = Int((Double(h) / Double(crop.height)).rounded())
    let x0 = min(fullW - w, Int((Double(crop.minX) * Double(fullW)).rounded()))
    let y0 = min(fullH - h, Int((Double(crop.minY) * Double(fullH)).rounded()))
    let reader = try AVAssetReader(asset: source)
    reader.timeRange = window(start, length)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferWidthKey as String: fullW, kCVPixelBufferHeightKey as String: fullH,
    ])
    output.alwaysCopiesSampleData = false
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }

    var samples: [Double] = []
    var previous = [UInt8](repeating: 0, count: w * h), current = previous
    var have = false
    var next = start ?? 0
    let step = 1 / Double(fps)
    while let buffer = output.copyNextSampleBuffer() {
        let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        guard time >= next - 0.004, let image = CMSampleBufferGetImageBuffer(buffer) else { continue }
        next += step
        if time > next { next = time + step } // a gap in the recording
        CVPixelBufferLockBaseAddress(image, .readOnly)
        if let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            let rows = min(h, CVPixelBufferGetHeightOfPlane(image, 0) - y0)
            let cols = min(w, CVPixelBufferGetWidthOfPlane(image, 0) - x0)
            let pixels = base.assumingMemoryBound(to: UInt8.self)
            var total = 0
            for y in 0..<max(0, rows) {
                let row = pixels + (y + y0) * stride + x0
                for x in 0..<max(0, cols) {
                    // Video range luma runs 16 to 235; stretch it to the full 0 to 255 scale.
                    let v = UInt8(max(0, min(255, (Int(row[x]) - 16) * 255 / 219)))
                    current[y * w + x] = v
                    total += abs(Int(v) - Int(previous[y * w + x]))
                }
            }
            if have { samples.append((Double(total) / Double(w * h) * 10).rounded() / 10) }
            swap(&previous, &current)
            have = true
        }
        CVPixelBufferUnlockBaseAddress(image, .readOnly)
        try Task.checkCancellation()
    }
    return samples
}

public enum SoundFilter: Sendable {
    case all
    case above(Double) // keeps a quad's motor whine and drops voices and room noise
    case band(Double, Double) // such as the range of a voice
}

/// A two-pole filter, applied in place. `high` keeps what is above `hz`, otherwise what is below.
private func biquad(_ x: inout [Float], rate: Double, hz: Double, high: Bool) {
    let w0 = 2 * Double.pi * hz / rate, alpha = sin(w0) / (2 * 0.707), c = cos(w0)
    let b1 = high ? -(1 + c) : 1 - c, b0 = abs(b1) / 2, a0 = 1 + alpha
    let (n0, n1, n2, d1, d2) = (Float(b0 / a0), Float(b1 / a0), Float(b0 / a0), Float(-2 * c / a0), Float((1 - alpha) / a0))
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    for i in x.indices {
        let y = n0 * x[i] + n1 * x1 + n2 * x2 - d1 * y1 - d2 * y2
        (x2, x1, y2, y1) = (x1, x[i], y1, y)
        x[i] = y
    }
}

/// Loudness of a recording's sound over time, `perSecond` values a second, on a 0 to 60 scale:
/// 0 is silence (-60 dB or below), 60 is as loud as the recording can be.
public func audioLevels(_ url: URL, perSecond: Int, start: Double? = nil, length: Double? = nil,
                        filter: SoundFilter = .all) async throws -> [Double] {
    let source = asset(url)
    guard let track = try await source.loadTracks(withMediaType: .audio).first else { return [] }
    var rate = 8000.0
    if case .above = filter { rate = 24000 }
    let reader = try AVAssetReader(asset: source)
    reader.timeRange = window(start, length)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ])
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
    var pcm: [Float] = []
    while let buffer = output.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
        let count = CMBlockBufferGetDataLength(block) / 2
        var chunk = [Int16](repeating: 0, count: count)
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 2, destination: &chunk)
        pcm.append(contentsOf: chunk.map(Float.init))
        try Task.checkCancellation()
    }
    switch filter {
    case .all: break
    case .above(let hz):
        biquad(&pcm, rate: rate, hz: hz, high: true)
        biquad(&pcm, rate: rate, hz: hz, high: true)
    case .band(let low, let high):
        biquad(&pcm, rate: rate, hz: low, high: true)
        biquad(&pcm, rate: rate, hz: high, high: false)
    }
    let size = Int(rate) / perSecond
    var levels: [Double] = []
    var i = 0
    while i + size <= pcm.count {
        var sum = 0.0
        for j in i..<(i + size) { sum += Double(pcm[j]) * Double(pcm[j]) }
        let rms = max(1, (sum / Double(size)).squareRoot())
        levels.append((max(0, 60 + 20 * log10(rms / 32768)) * 10).rounded() / 10)
        i += size
    }
    return levels
}

/// The lag (in samples) that best lines `other` up with `reference`, and the correlation there.
/// A positive lag means the same moment appears that many samples later in `other`.
public func bestLag(_ reference: [Double], _ other: [Double], maxLag: Int) -> (Int, Double) {
    var best = (0, -1.0)
    let mr = reference.reduce(0, +) / Double(max(1, reference.count)), mo = other.reduce(0, +) / Double(max(1, other.count))
    for lag in -maxLag...maxLag {
        var num = 0.0, da = 0.0, db = 0.0, n = 0
        for i in reference.indices where i + lag >= 0 && i + lag < other.count {
            let a = reference[i] - mr, b = other[i + lag] - mo
            num += a * b; da += a * a; db += b * b; n += 1
        }
        if n < reference.count / 2 { continue }
        let den = (da * db).squareRoot()
        let score = den > 0 ? num / den : 0
        if score > best.1 { best = (lag, score) }
    }
    return best
}

/// Seconds to add to a time in the flight recording to get the same moment in `other`, and how
/// sure that is. Both show the same flight, so their motion over time matches. Returns 0 when
/// the match is too weak to trust.
public func syncOffset(flight: URL, other: URL, start: Double, end: Double, crop: CGRect,
                       maxLag: Double = Tune.syncMaxLag) async throws -> (Double, Double) {
    let fps = Tune.syncFPS
    let length = min(Tune.syncWindow, end - start)
    let lead = min(maxLag, start)
    async let ref = motionSamples(flight, fps: fps, start: start, length: length)
    async let oth = motionSamples(other, fps: fps, start: start - lead, length: length + lead + maxLag, crop: crop)
    let (a, b) = try await (ref, oth)
    guard a.count >= fps, b.count >= fps else { return (0, 0) }
    let (lag, score) = bestLag(a, b, maxLag: Int((2 * maxLag * Double(fps)).rounded()))
    return score < Tune.syncMinScore ? (0, score) : (Double(lag) / Double(fps) - lead, score)
}
