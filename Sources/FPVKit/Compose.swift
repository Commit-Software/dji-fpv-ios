import AVFoundation
import CoreImage
import Foundation

// The video is never rendered to look at it: the session is turned into a composition that the
// player shows live and the exporter writes out, both drawing each frame the same way.

public enum Quality: Sendable { case preview, final }

/// One stretch of the finished video: a piece of a flight, or the pilot talking after it.
public struct Mark: Hashable, Sendable {
    public var flight: String
    public var outro: Bool
    /// Where it starts in the finished video, the time on the flight clip's clock there, and how long it runs.
    public var at: Double
    public var start: Double
    public var length: Double
}

public struct Built: @unchecked Sendable {
    public let composition: AVMutableComposition
    public let video: AVMutableVideoComposition
    public let seconds: Double
    public let marks: [Mark]
    /// How loud each sound track is, when a sound file was added or the recordings' sound turned down.
    public var mix: AVAudioMix?
    /// Files the video takes sound from that nothing else keeps open.
    var held: [AVAsset] = []

    /// The finished-video time that shows `time` on `flight`'s clock, if that moment is in it.
    public func position(of flight: String, at time: Double) -> Double? {
        marks.first { $0.flight == flight && time >= $0.start && time <= $0.start + $0.length }.map { $0.at + time - $0.start }
    }
    public func mark(at position: Double) -> Mark? {
        marks.last { $0.at <= position + 0.001 } ?? marks.first
    }
}

struct LensSpec {
    var lens: Int
    /// The camera's small copy holds both lenses side by side; the full recording has a track for each.
    var sideBySide: Bool
    var keys: [(Double, Framing)]
    /// The camera's own clock at the start of the stretch, which the key frames are timed on.
    var clockAtStart: Double
}

struct LayerSpec {
    var track: CMPersistentTrackID
    var rect: CGRect
    var cover: Bool
    var order: Int
    var lens: LensSpec?
    /// For the goggle display: the part that is the flight's picture. The rest is read-outs on
    /// black bars, and the black is dropped so the read-outs float over what is behind.
    var picture: CGRect?
}

final class SceneInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let layers: [LayerSpec]

    init(timeRange: CMTimeRange, layers: [LayerSpec], shiftedBy: Double = 0) {
        self.timeRange = timeRange
        self.layers = layers.sorted { $0.order < $1.order }.map { layer in
            var layer = layer
            layer.lens?.clockAtStart += shiftedBy
            return layer
        }
        requiredSourceTrackIDs = layers.map { NSNumber(value: $0.track) }
    }
}

// MARK: - Drawing a frame

/// Flattens part of a fisheye lens picture. For each point of the flat picture it finds the
/// direction that point looks in, turns it by the yaw and pitch, and reads the lens picture
/// where an equidistant fisheye puts that direction.
private let flatKernel = CIWarpKernel(source: """
kernel vec2 flatten(vec2 size, vec2 origin, float lens, vec2 tanHalf, vec4 turn, float lensHalf) {
    vec2 n = destCoord() / size * 2.0 - 1.0;
    // Outside the picture, read from far outside the lens picture, where there is nothing.
    if (abs(n.x) > 1.0 || abs(n.y) > 1.0) { return vec2(-100000.0); }
    vec3 ray = normalize(vec3(n.x * tanHalf.x, n.y * tanHalf.y, 1.0));
    float y1 = ray.y * turn.z + ray.z * turn.w;
    float z1 = ray.z * turn.z - ray.y * turn.w;
    float x2 = ray.x * turn.x + z1 * turn.y;
    float z2 = z1 * turn.x - ray.x * turn.y;
    float r = acos(clamp(z2, -1.0, 1.0)) / lensHalf;
    float len = length(vec2(x2, y1));
    vec2 dir = len > 0.0 ? vec2(x2, y1) / len : vec2(0.0);
    return origin + vec2(0.5 * lens) + dir * r * 0.5 * lens;
}
""")

/// The flat picture `framing` gives from a lens picture. `origin` and `lens` say where the round
/// lens picture is in `image` and how many pixels across it is.
func flatten(_ image: CIImage, origin: CGPoint, lens: CGFloat, framing: Framing, size: CGSize) -> CIImage {
    var (image, origin, lens) = (image, origin, lens)
    // Bring a much larger lens picture down first, or reading it sparsely makes it shimmer.
    let wanted = max(1024, size.width * 2.5)
    if lens > wanted * 1.2 {
        let k = wanted / lens
        image = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        (origin, lens) = (CGPoint(x: origin.x * k, y: origin.y * k), lens * k)
    }
    let area = CGRect(origin: .zero, size: size)
    let around = CGRect(x: origin.x, y: origin.y, width: lens, height: lens)
    let half = rad(framing.fov) / 2, halfTall = rad(verticalFOV(framing.fov, aspect: Double(size.width / size.height))) / 2
    let yaw = rad(framing.yaw), pitch = rad(framing.pitch)
    guard let kernel = flatKernel, let out = kernel.apply(extent: area, roiCallback: { _, _ in around }, image: image, arguments: [
        CIVector(x: size.width, y: size.height), CIVector(x: origin.x, y: origin.y), lens,
        CIVector(x: tan(half), y: tan(halfTall)), CIVector(x: cos(yaw), y: sin(yaw), z: cos(pitch), w: sin(pitch)), rad(fisheyeFOV) / 2,
    ]) else {
        // Without the kernel, show the middle of the lens rather than nothing.
        return place(image.cropped(to: around), in: area, cover: true)
    }
    return out.cropped(to: area)
}

/// Scale `image` into `rect`: whole with bars, or filling it with the overflow cropped.
func place(_ image: CIImage, in rect: CGRect, cover: Bool) -> CIImage {
    let from = image.extent
    guard from.width > 0, from.height > 0 else { return image }
    let k = cover ? max(rect.width / from.width, rect.height / from.height) : min(rect.width / from.width, rect.height / from.height)
    let moved = image
        .transformed(by: CGAffineTransform(translationX: -from.minX, y: -from.minY))
        .transformed(by: CGAffineTransform(scaleX: k, y: k))
        .transformed(by: CGAffineTransform(translationX: rect.midX - from.width * k / 2, y: rect.midY - from.height * k / 2))
    return moved.cropped(to: rect)
}

final class Compositor: NSObject, AVVideoCompositing {
    static let context = CIContext(options: [.cacheIntermediates: false])
    static let colors = CGColorSpace(name: CGColorSpace.itur_709)!
    private let queue = DispatchQueue(label: "fpv.compositor", qos: .userInitiated)

    let sourcePixelBufferAttributes: [String: Any]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}
    func cancelAllPendingVideoCompositionRequests() {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            guard let scene = request.videoCompositionInstruction as? SceneInstruction,
                  let out = request.renderContext.newPixelBuffer() else {
                return request.finish(with: FPVError("The frame could not be drawn."))
            }
            let size = request.renderContext.size
            let frame = CGRect(origin: .zero, size: size)
            var canvas = CIImage(color: .black).cropped(to: frame)
            let into = (request.compositionTime - scene.timeRange.start).seconds
            for layer in scene.layers {
                guard let buffer = request.sourceFrame(byTrackID: layer.track) else { continue }
                var image = CIImage(cvPixelBuffer: buffer)
                // Core Image counts up from the bottom; the layout counts down from the top.
                let rect = CGRect(x: layer.rect.minX * size.width, y: (1 - layer.rect.maxY) * size.height,
                                  width: layer.rect.width * size.width, height: layer.rect.height * size.height).integral
                if let lens = layer.lens {
                    let across = lens.sideBySide ? image.extent.width / 2 : image.extent.width
                    image = flatten(image, origin: CGPoint(x: lens.sideBySide ? CGFloat(lens.lens) * across : 0, y: 0), lens: across,
                                    framing: framing(at: lens.clockAtStart + into, in: lens.keys), size: rect.size)
                }
                let placed = place(image, in: rect, cover: layer.cover)
                if let p = layer.picture, p.width < 0.99 {
                    let middle = CGRect(x: rect.minX + p.minX * rect.width, y: rect.minY, width: p.width * rect.width, height: rect.height)
                    let behind = canvas
                    canvas = placed.applyingFilter("CILightenBlendMode", parameters: [kCIInputBackgroundImageKey: behind]).cropped(to: frame)
                    canvas = placed.cropped(to: middle).composited(over: canvas)
                } else if layer.lens != nil {
                    // A flattened picture does not keep to its area when cropped, so it is cut out with a mask.
                    canvas = placed.applyingFilter("CIBlendWithMask", parameters: [
                        kCIInputBackgroundImageKey: canvas, kCIInputMaskImageKey: CIImage(color: .white).cropped(to: rect),
                    ]).cropped(to: frame)
                } else {
                    canvas = placed.composited(over: canvas)
                }
            }
            Compositor.context.render(canvas, to: out, bounds: frame, colorSpace: Compositor.colors)
            request.finish(withComposedVideoFrame: out)
        }
    }
}

// MARK: - Building the video

private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60000) }

private struct Opened {
    var asset: AVURLAsset // kept, since a track is no use once its recording has been let go
    var video: [AVAssetTrack]
    var audio: AVAssetTrack?
    var seconds: Double
}

/// Turn a session into something that can be played and exported. `preview` reads the cameras'
/// small copies where they exist and draws 30 frames a second, so it plays smoothly on a phone.
public func build(_ session: Session, quality: Quality) async throws -> Built {
    let composition = AVMutableComposition()
    var opened: [URL: Opened] = [:]
    func open(_ clip: Clip, small: Bool) async throws -> Opened {
        let url = (small ? session.proxyURL(clip) : nil) ?? session.url(clip)
        if let have = opened[url] { return have }
        let source = asset(url)
        let found = Opened(asset: source, video: try await source.loadTracks(withMediaType: .video),
                           audio: try await source.loadTracks(withMediaType: .audio).first,
                           seconds: try await source.load(.duration).seconds)
        opened[url] = found
        return found
    }
    var tracks: [Role: AVMutableCompositionTrack] = [:]
    func track(_ role: Role) -> AVMutableCompositionTrack {
        if let have = tracks[role] { return have }
        let made = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        tracks[role] = made
        return made
    }
    var sound: AVMutableCompositionTrack?
    /// Put `length` seconds of `source` from `from` at `at`, leaving out what the recording does not have.
    func put(_ target: AVMutableCompositionTrack, _ source: AVAssetTrack, from: Double, length: Double, at: CMTime, limit: Double, floor: Double = 0) throws -> Double {
        let a = max(floor, from), b = min(limit, from + length)
        guard b - a > 0.05 else { return 0 }
        try target.insertTimeRange(CMTimeRange(start: time(a), duration: time(b - a)), of: source, at: at + time(a - from))
        return b - a
    }
    func hear(_ source: AVAssetTrack?, from: Double, length: Double, at: CMTime, limit: Double) throws -> Bool {
        guard let source else { return false }
        if sound == nil { sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
        return try put(sound!, source, from: from, length: length, at: at, limit: limit) > 0
    }
    /// The lens picture to use from an Osmo 360 recording: a track of its own in the full
    /// recording, half of the one picture in the small copy.
    func lensTrack(_ found: Opened, lens: Int?) -> (AVAssetTrack?, Bool) {
        guard let lens else { return (found.video.first, false) }
        return found.video.count > 1 ? (found.video[min(lens, found.video.count - 1)], false) : (found.video.first, true)
    }

    let small = quality == .preview
    var instructions: [SceneInstruction] = []
    var marks: [Mark] = []
    var cursor = CMTime.zero
    var canvas = wideCanvas, pixels = CGSize(width: 1920, height: 1080)

    for flight in session.flights where flight.keep {
        guard let clip = session.clip(flight.clip) else { continue }
        let main = try await open(clip, small: false)
        guard let picture = main.video.first else { continue }
        if session.layout == .corners, instructions.isEmpty { pixels = CGSize(width: clip.width / 2 * 2, height: clip.height / 2 * 2) }

        for (a, b) in flight.pieces where b - a > 0.1 {
            let length = min(b, main.seconds) - a
            guard length > 0.1 else { continue }
            var layers: [Role: LayerSpec] = [:]
            var insets: [Inset] = [], osdInset: Inset?
            _ = try put(track(.flight), picture, from: a, length: length, at: cursor, limit: main.seconds)
            layers[.flight] = LayerSpec(track: track(.flight).trackID, rect: .zero, cover: false, order: 0)

            if let osd = flight.osd, osd.enabled, let goggles = session.clip(osd.clip) {
                let found = try await open(goggles, small: false)
                if let source = found.video.first, try put(track(.osd), source, from: a + osd.offset, length: length, at: cursor, limit: found.seconds - (osd.drop ?? 0), floor: osd.skip ?? 0) > 0 {
                    osdInset = Inset(role: .osd, aspect: goggles.aspect, corner: osd.corner, size: osd.size)
                    layers[.osd] = LayerSpec(track: track(.osd).trackID, rect: .zero, cover: true, order: 0,
                                             picture: pictureCrop(goggles: goggles, flight: clip))
                }
            }
            if let pilot = session.pilot, let epoch = clip.epoch {
                var heard: Source? // the sound comes from one camera only
                for source in pilot.sources {
                    guard let view = pilot.view(source), view.enabled else { continue }
                    var shown = 0.0, sideBySide = false
                    for shot in pilot.shots.sorted(by: { $0.begin < $1.begin }) where shot.source == source {
                        guard let camera = session.clip(shot.clip) else { continue }
                        let from = epoch + a - pilot.begin(shot)
                        guard overlap(from, from + length, 0, camera.duration) > 0.05 else { continue }
                        let found = try await open(camera, small: small)
                        let (lens, halved) = lensTrack(found, lens: view.lens)
                        guard let lens else { continue }
                        sideBySide = halved
                        // A trimmed camera's picture starts later or stops sooner; its sound is still used whole.
                        shown += try put(track(.camera(source)), lens, from: from, length: length, at: cursor, limit: found.seconds - (shot.drop ?? 0), floor: shot.skip ?? 0)
                        if heard == nil || heard == source {
                            // The sound is laid in only where it has not been cut out of the flight.
                            for (lo, hi) in flight.audible(from: a, to: a + length) {
                                if try hear(found.audio, from: from + lo - a, length: hi - lo, at: cursor + time(lo - a), limit: found.seconds) { heard = source }
                            }
                        }
                    }
                    guard shown >= min(Tune.minOverlap, length / 2) else { continue }
                    insets.append(Inset(role: .camera(source), aspect: view.aspect, corner: view.corner, size: view.size))
                    layers[.camera(source)] = LayerSpec(
                        track: track(.camera(source)).trackID, rect: .zero, cover: true, order: 0,
                        lens: view.lens.map { LensSpec(lens: $0, sideBySide: sideBySide, keys: session.keys(source),
                                                       clockAtStart: epoch + a - pilot.shift - view.shift) })
                }
            }
            let (shape, placed) = arrange(session.layout, flight: clip.aspect, osd: osdInset, cameras: insets)
            canvas = shape
            let specs = placed.compactMap { p -> LayerSpec? in
                guard var spec = layers[p.role] else { return nil }
                (spec.rect, spec.cover, spec.order) = (p.rect, p.cover, p.order)
                return spec
            }
            instructions.append(SceneInstruction(timeRange: CMTimeRange(start: cursor, duration: time(length)), layers: specs))
            marks.append(Mark(flight: flight.clip, outro: false, at: cursor.seconds, start: a, length: length))
            cursor = cursor + time(length)
        }

        // The pilot talking after the flight fills the frame, with its own sound. It may be in several pieces.
        if let outro = flight.outro, outro.enabled, let pilot = session.pilot, let epoch = clip.epoch,
           let shot = session.shot(at: epoch + outro.start, prefer: outro.source, need: 1, sound: true),
           let camera = session.clip(shot.clip), let view = pilot.view(shot.source) {
            let found = try await open(camera, small: small)
            let (lens, halved) = lensTrack(found, lens: view.lens)
            for (begins, ends) in outro.pieces {
                let from = epoch + begins - pilot.begin(shot)
                let length = min(found.seconds, from + ends - begins) - from
                guard let lens, length > 0.5, try put(track(.camera(shot.source)), lens, from: from, length: length, at: cursor, limit: found.seconds) > 0 else { continue }
                _ = try hear(found.audio, from: from, length: length, at: cursor, limit: found.seconds)
                let spec = LayerSpec(track: track(.camera(shot.source)).trackID, rect: CGRect(x: 0, y: 0, width: 1, height: 1), cover: true, order: 0,
                                     lens: view.lens.map { LensSpec(lens: $0, sideBySide: halved, keys: session.keys(shot.source),
                                                                    clockAtStart: epoch + begins - pilot.shift - view.shift) })
                instructions.append(SceneInstruction(timeRange: CMTimeRange(start: cursor, duration: time(length)), layers: [spec]))
                marks.append(Mark(flight: flight.clip, outro: true, at: cursor.seconds, start: begins, length: length))
                cursor = cursor + time(length)
            }
        }
    }
    guard !instructions.isEmpty else { throw FPVError("No flight is ticked, so there is nothing to show.") }
    if session.layout != .corners { pixels = CGSize(width: (1080 * canvas / 2).rounded() * 2, height: 1080) }

    let video = AVMutableVideoComposition()
    video.customVideoCompositorClass = Compositor.self
    video.instructions = instructions
    video.renderSize = pixels
    video.frameDuration = small ? CMTime(value: 1001, timescale: 30000) : CMTime(value: 1001, timescale: 60000)
    video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    var built = Built(composition: composition, video: video, seconds: cursor.seconds, marks: marks)

    // The user's own sound file runs under it all on a track of its own, and each track gets its loudness.
    var levels: [AVMutableAudioMixInputParameters] = []
    if let own = sound, let volume = session.soundVolume, volume < 0.999 {
        let level = AVMutableAudioMixInputParameters(track: own)
        level.setVolume(Float(max(0, volume)), at: .zero)
        levels.append(level)
    }
    // The file must stay open for as long as the video is in use, or what was taken from it goes bad.
    let file = session.musicURL.map { AVURLAsset(url: $0) }
    if let file { built.held.append(file) }
    if let music = session.music, let file,
       let source = try? await file.loadTracks(withMediaType: .audio).first,
       let bed = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
        var ends = CMTime.zero
        for part in music.plays(over: cursor.seconds) {
            try? bed.insertTimeRange(CMTimeRange(start: time(part.from), duration: time(part.length)), of: source, at: time(part.at))
            ends = time(part.at + part.length)
        }
        let level = AVMutableAudioMixInputParameters(track: bed)
        level.setVolume(Float(max(0, music.volume)), at: .zero)
        // It fades away over its last second and a half, not stopping dead.
        let fade = min(1.5, ends.seconds / 2)
        if fade > 0.1 {
            level.setVolumeRamp(fromStartVolume: Float(max(0, music.volume)), toEndVolume: 0, timeRange: CMTimeRange(start: ends - time(fade), duration: time(fade)))
        }
        levels.append(level)
    }
    if !levels.isEmpty {
        let mix = AVMutableAudioMix()
        mix.inputParameters = levels
        built.mix = mix
    }
    return built
}

/// Write the finished video to `url`, reporting how far along it is from 0 to 1.
public func export(_ built: Built, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
    try? FileManager.default.removeItem(at: url)
    guard let session = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetHEVCHighestQuality) else {
        throw FPVError("This device cannot write the video.")
    }
    session.videoComposition = built.video
    session.audioMix = built.mix
    session.outputURL = url
    session.outputFileType = .mp4
    session.shouldOptimizeForNetworkUse = true
    let box = UncheckedBox(session)
    let watch = Task {
        while !Task.isCancelled {
            progress(Double(box.value.progress))
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }
    defer { watch.cancel() }
    await withTaskCancellationHandler {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            box.value.exportAsynchronously { done.resume() }
        }
    } onCancel: {
        box.value.cancelExport()
    }
    if box.value.status == .cancelled { throw CancellationError() }
    if box.value.status != .completed { throw box.value.error ?? FPVError("The video could not be written.") }
    progress(1)
}

/// Only part of a built video, for trying things quickly.
public func trimmed(_ built: Built, from: Double, to: Double) throws -> Built {
    let part = AVMutableComposition()
    let range = CMTimeRange(start: time(from), end: time(min(to, built.seconds)))
    try part.insertTimeRange(range, of: built.composition, at: .zero)
    // Track numbers must stay the same for the drawing instructions to find their pictures.
    let video = built.video.mutableCopy() as! AVMutableVideoComposition
    video.instructions = built.video.instructions.compactMap { $0 as? SceneInstruction }.compactMap { scene in
        let shared = scene.timeRange.intersection(range)
        guard shared.duration > .zero else { return nil }
        return SceneInstruction(timeRange: CMTimeRange(start: shared.start - range.start, duration: shared.duration), layers: scene.layers, shiftedBy: (shared.start - scene.timeRange.start).seconds)
    }
    return Built(composition: part, video: video, seconds: range.duration.seconds, marks: built.marks)
}

final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Still pictures for the editor

/// One picture from a recording at `seconds`, no larger than `size` on its longer side. For an
/// Osmo 360 recording `lens` picks which of its two round pictures to return.
public func still(_ session: Session, clip: Clip, at seconds: Double, lens: Int? = nil, size: CGFloat = 640) async -> CGImage? {
    let source = asset(session.proxyURL(clip) ?? session.url(clip))
    guard let videos = try? await source.loadTracks(withMediaType: .video), let first = videos.first else { return nil }
    var from: AVAsset = source
    if let lens, videos.count > 1 {
        // The full recording: read the lens's own track through a composition of just that track.
        let only = AVMutableComposition()
        guard let target = only.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let length = try? await source.load(.duration),
              (try? target.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: videos[min(lens, videos.count - 1)], at: .zero)) != nil
        else { return nil }
        from = only
    }
    let maker = AVAssetImageGenerator(asset: from)
    maker.appliesPreferredTrackTransform = true
    let sideBySide = lens != nil && videos.count == 1
    maker.maximumSize = CGSize(width: sideBySide ? size * 2 : size, height: size)
    maker.requestedTimeToleranceBefore = time(0.5)
    maker.requestedTimeToleranceAfter = time(0.5)
    _ = first
    guard let image = try? await maker.image(at: time(max(0, seconds))).image else { return nil }
    guard let lens, sideBySide else { return image }
    let half = image.width / 2
    return image.cropping(to: CGRect(x: lens * half, y: 0, width: half, height: image.height))
}

/// The flat picture a framing gives from one round lens picture, for showing the choice at once.
public func flatPicture(_ lens: CGImage, framing: Framing, aspect: Double, width: CGFloat = 480) -> CGImage? {
    let size = CGSize(width: width, height: (width / aspect).rounded())
    let out = flatten(CIImage(cgImage: lens), origin: .zero, lens: CGFloat(lens.width), framing: framing, size: size)
    return Compositor.context.createCGImage(out, from: CGRect(origin: .zero, size: size))
}

/// A size and kind of file a finished video can be saved again as.
public enum CopySize: String, CaseIterable, Identifiable, Sendable {
    case full264, hevc1080, p1080, p720, p540
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .full264: "Full size, plays anywhere (H.264)"
        case .hevc1080: "1080p, small file (HEVC)"
        case .p1080: "1080p (H.264)"
        case .p720: "720p (H.264)"
        case .p540: "540p, smallest (H.264)"
        }
    }
    /// A short tag for the copy's file name.
    public var tag: String {
        switch self {
        case .full264: "h264"
        case .hevc1080: "1080p-hevc"
        case .p1080: "1080p"
        case .p720: "720p"
        case .p540: "540p"
        }
    }
    var preset: String {
        switch self {
        case .full264: AVAssetExportPresetHighestQuality
        case .hevc1080: AVAssetExportPresetHEVC1920x1080
        case .p1080: AVAssetExportPreset1920x1080
        case .p720: AVAssetExportPreset1280x720
        case .p540: AVAssetExportPreset960x540
        }
    }
}

/// Save a finished video again at another size or in another kind of file. The picture keeps its shape
/// and is fitted inside the size asked for.
public func convert(_ source: URL, to url: URL, as size: CopySize, progress: @escaping @Sendable (Double) -> Void) async throws {
    try? FileManager.default.removeItem(at: url)
    guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: size.preset) else {
        throw FPVError("This device cannot write that kind of file.")
    }
    session.outputURL = url
    session.outputFileType = .mp4
    session.shouldOptimizeForNetworkUse = true
    let box = UncheckedBox(session)
    let watch = Task {
        while !Task.isCancelled {
            progress(Double(box.value.progress))
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }
    defer { watch.cancel() }
    await withTaskCancellationHandler {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            box.value.exportAsynchronously { done.resume() }
        }
    } onCancel: {
        box.value.cancelExport()
    }
    if box.value.status == .cancelled { throw CancellationError() }
    if box.value.status != .completed { throw box.value.error ?? FPVError("The copy could not be written.") }
    progress(1)
}
