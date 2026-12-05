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
    /// Where each picture is drawn at a moment of the finished video, back to front.
    public func placed(at position: Double) -> [Placed] {
        let at = time(position)
        let scene = video.instructions.lazy.compactMap { $0 as? SceneInstruction }.first { $0.timeRange.containsTime(at) }
        return scene?.layers.map { Placed(role: $0.role, rect: $0.rect, cover: $0.cover, order: $0.order) } ?? []
    }
    /// How this video is drawn with one picture somewhere else, to show it while it is dragged without putting
    /// the video together again. The talking after a flight fills the frame whatever the layout, and is left as it is.
    public func moving(_ picture: Placed) -> AVVideoComposition {
        let moved = video.mutableCopy() as! AVMutableVideoComposition
        moved.instructions = video.instructions.compactMap { $0 as? SceneInstruction }.map { scene in
            guard mark(at: scene.timeRange.start.seconds)?.outro != true else { return scene }
            return SceneInstruction(timeRange: scene.timeRange, layers: scene.layers.map { layer in
                guard layer.role == picture.role else { return layer }
                var layer = layer
                (layer.rect, layer.order) = (picture.rect, picture.order)
                return layer
            })
        }
        return moved
    }
}

struct LensSpec {
    /// The front lens's track, when the recording has a track for each lens. Otherwise the layer's
    /// own track holds both, side by side.
    var front: CMPersistentTrackID?
    var rig: Rig
    var color: ColorMode?
    var keys: [(Double, Framing)]
    /// The camera's own clock at the start of the stretch, which the key frames are timed on.
    var clockAtStart: Double
}

struct LayerSpec {
    var role: Role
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
        requiredSourceTrackIDs = layers.flatMap { [$0.track] + ($0.lens?.front.map { [$0] } ?? []) }.map { NSNumber(value: $0) }
    }
}

// MARK: - The Osmo 360's two lenses

/// What to make of the sphere around the Osmo 360: a flat picture looking one way, or the whole
/// sphere unrolled, with where the front lens looks in the middle and straight up at the top.
public enum Projection: Sendable {
    case flat(Framing)
    case panorama
}

/// One moment of an Osmo 360 recording: its lens pictures as decoded, and what the camera says about them.
public struct Sphere: @unchecked Sendable {
    /// A picture for each lens, back then front, or one picture with both side by side.
    let frames: [CVPixelBuffer]
    let rig: Rig
    let color: ColorMode?

    /// `projection` drawn `size` big, colour corrected.
    func image(_ projection: Projection, size: CGSize) -> CIImage {
        // D-Log M is corrected from the values as recorded, so it is read without colour management.
        let log = color == .dLogM
        let pictures = frames.prefix(2).map { CIImage(cvPixelBuffer: $0, options: log ? [.colorSpace: NSNull()] : nil) }
        guard let first = pictures.first else { return CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)) }
        var lenses = pictures.map { ($0, $0.extent) }
        if pictures.count == 1, first.extent.width > first.extent.height * 1.5 {
            let (left, right) = first.extent.divided(atDistance: first.extent.width / 2, from: .minXEdge)
            lenses = [(first, left), (first, right)]
        }
        let out = stitch(lenses, rig: rig, projection: projection, size: size)
        return log ? graded(out) : out
    }

    /// `projection` as a picture `width` pixels across and `aspect` times as wide as it is tall.
    public func picture(_ projection: Projection, width: CGFloat, aspect: Double) -> CGImage? {
        let size = CGSize(width: width, height: (width / aspect).rounded())
        return Compositor.context.createCGImage(image(projection, size: size), from: CGRect(origin: .zero, size: size))
    }
}

/// For each point of the picture made, the direction it looks in; then, for each lens, where its
/// picture shows that direction and how much to trust it there. The two are mixed by that trust,
/// which falls to nothing over the last 4 degrees of what a lens sees. The lens model and the
/// usable field of view (195.18 degrees) are OpenOSV's (docs/GEOMETRY.md).
private let stitchKernel = CIKernel(source: """
vec3 onLens(vec3 d, vec4 pin, vec4 k, float k5, vec2 edge) {
    float t = atan(length(d.xy), d.z);
    float t2 = t * t;
    float r = t * (1.0 + t2 * (k.x + t2 * (k.y + t2 * (k.z + t2 * (k.w + t2 * k5)))));
    float len = length(d.xy);
    vec2 dir = len > 0.0 ? d.xy / len : vec2(0.0);
    return vec3(pin.z + pin.x * r * dir.x, pin.w - pin.y * r * dir.y, 1.0 - smoothstep(edge.x, edge.y, t));
}
float inside(vec2 p, vec4 box) { return step(box.x, p.x) * step(box.y, p.y) * step(p.x, box.z) * step(p.y, box.w); }
kernel vec4 stitch(sampler a, sampler b, vec2 size, float panorama, vec2 tanHalf, vec2 edge,
                   vec3 a0, vec3 a1, vec3 a2, vec4 aPin, vec4 aK, float aK5, vec4 aBox,
                   vec3 b0, vec3 b1, vec3 b2, vec4 bPin, vec4 bK, float bK5, vec4 bBox) {
    vec2 p = destCoord() / size;
    vec3 ray;
    if (panorama > 0.5) {
        float lon = (p.x - 0.5) * 6.28318531;
        float lat = (p.y - 0.5) * 3.14159265;
        ray = vec3(sin(lon) * cos(lat), cos(lon) * cos(lat), sin(lat));
    } else {
        vec2 n = p * 2.0 - 1.0;
        ray = normalize(vec3(n.x * tanHalf.x, 1.0, n.y * tanHalf.y));
    }
    vec3 pa = onLens(vec3(dot(a0, ray), dot(a1, ray), dot(a2, ray)), aPin, aK, aK5, edge);
    vec3 pb = onLens(vec3(dot(b0, ray), dot(b1, ray), dot(b2, ray)), bPin, bK, bK5, edge);
    float wa = pa.z * inside(pa.xy, aBox);
    float wb = pb.z * inside(pb.xy, bBox);
    vec4 sum = (wa > 0.0 ? sample(a, samplerTransform(a, pa.xy)) * wa : vec4(0.0))
             + (wb > 0.0 ? sample(b, samplerTransform(b, pb.xy)) * wb : vec4(0.0));
    return wa + wb > 0.0 ? vec4(sum.rgb / (wa + wb), 1.0) : vec4(0.0, 0.0, 0.0, 1.0);
}
""")

/// The view `projection` asks for, from the lens pictures: each is an image and the part of it
/// that lens fills, back lens first.
func stitch(_ lenses: [(CIImage, CGRect)], rig: Rig, projection: Projection, size: CGSize) -> CIImage {
    var lenses = lenses
    // Bring much larger lens pictures down first, or reading them sparsely makes them shimmer.
    let side = lenses[0].1.width, wanted = max(1024, size.width * 2.5)
    let k = side > wanted * 1.2 ? wanted / side : 1
    if k < 1 { lenses = lenses.map { ($0.0.transformed(by: CGAffineTransform(scaleX: k, y: k)), $0.1.applying(CGAffineTransform(scaleX: k, y: k))) } }
    // Where the view looks, on the body: turned right by the yaw after being tilted up by the pitch.
    var turn = [[1.0, 0, 0], [0, 1, 0], [0, 0, 1]], tanHalf = CGPoint.zero
    if case .flat(let f) = projection {
        let (y, p) = (rad(-f.yaw), rad(f.pitch))
        turn = times([[cos(y), -sin(y), 0], [sin(y), cos(y), 0], [0, 0, 1]], [[1, 0, 0], [0, cos(p), -sin(p)], [0, sin(p), cos(p)]])
        tanHalf = CGPoint(x: tan(rad(f.fov) / 2), y: tan(rad(verticalFOV(f.fov, aspect: Double(size.width / size.height))) / 2))
    }
    let limit = rad(195.18) / 2
    var arguments: [Any] = [lenses[0].0, (lenses.count > 1 ? lenses[1] : lenses[0]).0, CIVector(x: size.width, y: size.height),
                            projection.isPanorama ? 1 : 0, CIVector(cgPoint: tanHalf), CIVector(x: limit - rad(4), y: limit)]
    for i in 0..<2 {
        let lens = rig.lenses[min(i, rig.lenses.count - 1)]
        guard i < lenses.count else { arguments += [CIVector(x: 0, y: 0, z: 1), CIVector(x: 0, y: 0, z: 1), CIVector(x: 0, y: 0, z: 1),
                                                    CIVector(x: 0, y: 0, z: 0, w: 0), CIVector(x: 0, y: 0, z: 0, w: 0), 0, CIVector(x: 0, y: 0, z: -1, w: -1)]; break }
        let box = lenses[i].1, whole = box.width / k
        // The lens picture is the middle of the calibration frame, scaled; the frame counts rows down from the
        // top. A picture half as tall as it is wide is the bottom half (measured on 3840 by 1920 recordings).
        let s = rig.scale(side: whole) * k, middle = rig.frame / 2
        let rows = times(lens.rows, turn).map { CIVector(x: $0[0], y: $0[1], z: $0[2]) }
        arguments += rows + [
            CIVector(x: lens.fx * s, y: lens.fy * s, z: box.midX + (lens.cx - middle) * s, w: box.minY + box.width / 2 - (lens.cy - middle) * s),
            CIVector(x: lens.k[0], y: lens.k[1], z: lens.k[2], w: lens.k[3]), lens.k[4],
            CIVector(x: box.minX + 1, y: box.minY + 1, z: box.maxX - 1, w: box.maxY - 1),
        ]
    }
    let area = CGRect(origin: .zero, size: size)
    let regions = lenses.map { $0.1.insetBy(dx: -2, dy: -2) }
    guard let kernel = stitchKernel,
          let out = kernel.apply(extent: area, roiCallback: { i, _ in regions[min(Int(i), regions.count - 1)] }, arguments: arguments)
    else { return CIImage(color: .black).cropped(to: area) }
    return out.cropped(to: area)
}

private extension Projection {
    var isPanorama: Bool { if case .panorama = self { true } else { false } }
}

private func times(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
    a.map { row in (0..<3).map { j in (0..<3).reduce(0) { $0 + row[$1] * b[$1][j] } } }
}

/// DJI's look for D-Log M as OpenOSV fits it: from the values the camera recorded to Rec.709.
private let dLogMLook: (size: Int, data: Data)? = Bundle.module
    .url(forResource: "DJI_Osmo_DLogM_to_Rec709_DJI_Look", withExtension: "cube", subdirectory: "OpenOSV").flatMap(readCube)

/// D-Log M values as recorded, colour corrected and turned into ordinary Rec.709 pictures.
func graded(_ image: CIImage) -> CIImage {
    guard let look = dLogMLook else { return image }
    return image.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": look.size, "inputCubeData": look.data])
        .matchedToWorkingSpace(from: Compositor.colors) ?? image
}

/// A .cube file as CIColorCube takes it: how many steps a side, and RGBA floats with red changing fastest.
func readCube(_ url: URL) -> (size: Int, data: Data)? {
    guard var text = try? Data(contentsOf: url) else { return nil }
    text.append(0)
    var size = 0, values: [Float] = []
    text.withUnsafeBytes { raw in
        var p = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
        while p.pointee != 0 {
            if strncmp(p, "LUT_3D_SIZE", 11) == 0 {
                size = strtol(p + 11, nil, 10)
                values.reserveCapacity(size * size * size * 4)
            } else if isdigit(Int32(p.pointee)) != 0 || p.pointee == 0x2d || p.pointee == 0x2e {
                var at: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: p)
                for _ in 0..<3 { values.append(strtof(at!, &at)) }
                values.append(1)
            }
            while p.pointee != 0 && p.pointee != 0x0a { p += 1 }
            if p.pointee == 0x0a { p += 1 }
        }
    }
    guard size > 1, values.count == size * size * size * 4 else { return nil }
    return (size, values.withUnsafeBufferPointer { Data(buffer: $0) })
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
        // Ten bits, so that the flat D-Log M recordings do not band once their colour is corrected.
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange],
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
                    let front = lens.front.flatMap { request.sourceFrame(byTrackID: $0) }
                    image = Sphere(frames: [buffer] + (front.map { [$0] } ?? []), rig: lens.rig, color: lens.color)
                        .image(.flat(framing(at: lens.clockAtStart + into, in: lens.keys)), size: rect.size)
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
    struct Slot: Hashable { var role: Role, front = false }
    var tracks: [Slot: AVMutableCompositionTrack] = [:]
    /// The track a picture goes in. An Osmo 360's front lens has a second one when its recording has a track for it.
    func track(_ role: Role, front: Bool = false) -> AVMutableCompositionTrack {
        if let have = tracks[Slot(role: role, front: front)] { return have }
        let made = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        tracks[Slot(role: role, front: front)] = made
        return made
    }
    var sound: AVMutableCompositionTrack?
    /// Put `length` seconds of `source` from `from` at `at`, leaving out what the recording does not have.
    /// Returns the part of the stretch that went in, in seconds from its start.
    func put(_ target: AVMutableCompositionTrack, _ source: AVAssetTrack, from: Double, length: Double, at: CMTime, limit: Double, floor: Double = 0) throws -> (Double, Double)? {
        let a = max(floor, from), b = min(limit, from + length)
        guard b - a > 0.05 else { return nil }
        try target.insertTimeRange(CMTimeRange(start: time(a), duration: time(b - a)), of: source, at: at + time(a - from))
        return (a - from, b - from)
    }
    func hear(_ source: AVAssetTrack?, from: Double, length: Double, at: CMTime, limit: Double) throws -> (Double, Double)? {
        guard let source else { return nil }
        if sound == nil { sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
        return try put(sound!, source, from: from, length: length, at: at, limit: limit)
    }
    /// Lay in a camera's picture. The full recording of an Osmo 360 has a track for each lens, and
    /// both go in; its small copy has both lenses side by side in one.
    func lay(_ found: Opened, _ source: Source, from: Double, length: Double, at: CMTime, limit: Double, floor: Double = 0) throws -> (Double, Double)? {
        guard let back = found.video.first else { return nil }
        if source == .osmo360, found.video.count > 1 {
            _ = try put(track(.camera(source), front: true), found.video[1], from: from, length: length, at: at, limit: limit, floor: floor)
        }
        return try put(track(.camera(source)), back, from: from, length: length, at: at, limit: limit, floor: floor)
    }
    func lens(_ source: Source, _ camera: Clip, clockAtStart: Double) -> LensSpec? {
        guard source == .osmo360 else { return nil }
        return LensSpec(front: tracks[Slot(role: .camera(source), front: true)]?.trackID, rig: camera.rig ?? .ideal, color: camera.color,
                        keys: session.keys(source), clockAtStart: clockAtStart)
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

        for (start, end) in flight.pieces where end - start > 0.1 {
            let whole = min(end, main.seconds) - start
            guard whole > 0.1 else { continue }
            marks.append(Mark(flight: flight.clip, outro: false, at: cursor.seconds, start: start, length: whole))
            // Each picture shown somewhere in the piece goes in once, recording by recording, and so does the sound. Where
            // each has footage is planned from the files that go in, as a camera's small copy may stop sooner: one that
            // cannot be read, or has no picture, has none. The parts then say where each is drawn, going by what went in.
            _ = try put(track(.flight), picture, from: start, length: whole, at: cursor, limit: main.seconds)
            var seconds: [String: Double] = [:]
            for bar in session.overlays(flight, from: start, to: start + whole) {
                guard let recording = session.clip(bar.recording) else { continue }
                let found = try? await open(recording, small: small && bar.kind != .osd)
                seconds[recording.id] = found.flatMap { $0.video.isEmpty ? nil : $0.seconds } ?? 0
            }
            let planned = session.footage(flight, from: start, to: start + whole, seconds: seconds)
            let shown = Set(flight.parts(from: start, to: start + whole, footage: planned).flatMap(\.shown.keys))
            var footage = planned.mapValues { _ in [Run]() }
            if let osd = flight.osd, shown.contains(.osd), let goggles = session.clip(osd.clip) {
                let found = try await open(goggles, small: false)
                for run in planned[.osd] ?? [] {
                    guard let source = found.video.first,
                          let (lo, hi) = try put(track(.osd), source, from: run.from + osd.offset, length: run.to - run.from, at: cursor + time(run.from - start),
                                                 limit: found.seconds - (osd.drop ?? 0), floor: osd.skip ?? 0) else { continue }
                    footage[.osd, default: []].append(Run(from: run.from + lo, to: run.from + hi, clip: run.clip))
                }
            }
            if let pilot = session.pilot, let epoch = clip.epoch {
                // The sound comes from one camera only, and from one recording at a time.
                var heard: Source?, heardTo = start
                for source in pilot.sources where pilot.view(source)?.enabled == true {
                    let shots = pilot.shots.filter { $0.source == source }.sorted { $0.begin < $1.begin }
                    for run in planned[.camera(source)] ?? [] where shown.contains(.camera(source)) {
                        guard let shot = shots.first(where: { $0.clip == run.clip }), let camera = session.clip(shot.clip) else { continue }
                        let found = try await open(camera, small: small)
                        if let (lo, hi) = try lay(found, source, from: run.from - (pilot.begin(shot) - epoch), length: run.to - run.from, at: cursor + time(run.from - start),
                                                  limit: found.seconds - (shot.drop ?? 0), floor: shot.skip ?? 0) {
                            footage[.camera(source), default: []].append(Run(from: run.from + lo, to: run.from + hi, clip: run.clip))
                        }
                    }
                    guard heard == nil || heard == source else { continue }
                    for shot in shots {
                        guard let camera = session.clip(shot.clip) else { continue }
                        let begins = pilot.begin(shot) - epoch
                        guard overlap(heardTo, start + whole, begins, begins + camera.duration) > 0.05 else { continue }
                        let found = try await open(camera, small: small)
                        // A trimmed camera's picture starts later or stops sooner; its sound is still used whole, but only
                        // where it has not been cut out of the flight.
                        for (lo, hi) in flight.audible(from: heardTo, to: start + whole) {
                            if let (_, end) = try hear(found.audio, from: lo - begins, length: hi - lo, at: cursor + time(lo - start), limit: found.seconds) {
                                (heard, heardTo) = (source, lo + end)
                            }
                        }
                    }
                }
            }
            var at = cursor
            for part in flight.parts(from: start, to: start + whole, footage: footage) {
                let ends = part.to < start + whole ? cursor + time(part.to - start) : cursor + time(whole)
                guard ends > at else { continue }
                var layers: [Role: LayerSpec] = [.flight: LayerSpec(role: .flight, track: track(.flight).trackID, rect: .zero, cover: false, order: 0)]
                if let goggles = part.shown[.osd].flatMap(session.clip) {
                    layers[.osd] = LayerSpec(role: .osd, track: track(.osd).trackID, rect: .zero, cover: true, order: 0, picture: pictureCrop(goggles: goggles, flight: clip))
                }
                if let pilot = session.pilot, let epoch = clip.epoch {
                    for source in pilot.sources {
                        guard let view = pilot.view(source), let camera = part.shown[.camera(source)].flatMap(session.clip) else { continue }
                        layers[.camera(source)] = LayerSpec(role: .camera(source), track: track(.camera(source)).trackID, rect: .zero, cover: true, order: 0,
                                                            lens: lens(source, camera, clockAtStart: epoch + part.from - pilot.shift - view.shift))
                    }
                }
                let (osdInset, insets) = session.insets(part.shown, in: flight)
                let (shape, placed) = arrange(session.layout, flight: clip.aspect, osd: osdInset, cameras: insets, custom: session.custom ?? [])
                canvas = shape
                let specs = placed.compactMap { p -> LayerSpec? in
                    guard var spec = layers[p.role] else { return nil }
                    (spec.rect, spec.cover, spec.order) = (p.rect, p.cover, p.order)
                    return spec
                }
                instructions.append(SceneInstruction(timeRange: CMTimeRange(start: at, end: ends), layers: specs))
                at = ends
            }
            cursor = cursor + time(whole)
        }

        // The pilot talking after the flight fills the frame, with its own sound. It may be in several pieces.
        if let outro = flight.outro, outro.enabled, let pilot = session.pilot, let epoch = clip.epoch,
           let shot = session.shot(at: epoch + outro.start, prefer: outro.source, need: 1, sound: true),
           let camera = session.clip(shot.clip), let view = pilot.view(shot.source) {
            let found = try await open(camera, small: small)
            for (begins, ends) in outro.pieces {
                let from = epoch + begins - pilot.begin(shot)
                let length = min(found.seconds, from + ends - begins) - from
                guard length > 0.5, try lay(found, shot.source, from: from, length: length, at: cursor, limit: found.seconds) != nil else { continue }
                _ = try hear(found.audio, from: from, length: length, at: cursor, limit: found.seconds)
                let spec = LayerSpec(role: .camera(shot.source), track: track(.camera(shot.source)).trackID, rect: CGRect(x: 0, y: 0, width: 1, height: 1), cover: true, order: 0,
                                     lens: lens(shot.source, camera, clockAtStart: epoch + begins - pilot.shift - view.shift))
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

// MARK: - The Osmo 360 at one moment, for the editor

/// Both lens pictures of an Osmo 360 recording (`url`, the full recording or its small copy) at
/// `seconds`, decoded as the video decodes them.
public func sphere(_ url: URL, at seconds: Double, rig: Rig, color: ColorMode?) async -> Sphere? {
    let source = asset(url)
    guard let videos = try? await source.loadTracks(withMediaType: .video), !videos.isEmpty,
          let reader = try? AVAssetReader(asset: source) else { return nil }
    let outputs = videos.prefix(2).map {
        AVAssetReaderTrackOutput(track: $0, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange])
    }
    outputs.forEach(reader.add)
    reader.timeRange = CMTimeRange(start: time(max(0, seconds)), duration: time(1))
    guard reader.startReading() else { return nil }
    let frames = outputs.compactMap { $0.copyNextSampleBuffer().flatMap(CMSampleBufferGetImageBuffer) }
    reader.cancelReading()
    return frames.count == outputs.count ? Sphere(frames: frames, rig: rig, color: color) : nil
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
