import Foundation

// The decisions of the automatic edit, as plain functions over numbers so they can be tested
// without any video. They follow the Mac pipeline (fpvpipe) so both make the same edit.

public enum Tune {
    public static let sampleFPS = 5
    /// Calibrated on Meteor75 O4 samples: sitting on the ground reads about 1, flying reads 10 to 90.
    public static let motionThreshold = 6.0
    public static let minClip = 5.0
    public static let pairMaxStartDiff = 5.0
    public static let pairMaxDurationDiff = 3.0
    public static let syncFPS = 30
    public static let syncWindow = 20.0
    public static let syncMaxLag = 2.0
    public static let syncWideLag = 10.0 // tried when nothing matches within syncMaxLag
    public static let syncMinScore = 0.5
    public static let minOverlap = 3.0
    public static let soundRate = 10
    public static let soundReach = 300.0 // how far apart two camera clocks may be and still be matched
    public static let soundMinOverlap = 20.0
    public static let soundMinScore = 0.6
    public static let takeoffRate = 10
    public static let takeoffLook = 30.0
    public static let motorHz = 4000.0 // motor whine is above this; voices and room noise are mostly below
    public static let motorSpan = 3.0
    public static let motorMargin = 15.0
    public static let talkRate = 4
    public static let talkBand = (200.0, 3000.0)
    public static let talkLook = 120.0
    public static let talkMinFootage = 5.0
    public static let minOutro = 2.0
    public static let newOutro = 10.0
}

public func overlap(_ a0: Double, _ a1: Double, _ b0: Double, _ b1: Double) -> Double {
    max(0, min(a1, b1) - max(a0, b0))
}

func median(_ values: [Double]) -> Double {
    let s = values.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

/// (start, end) seconds spanning the first to the last sustained motion, or nil if there is none.
/// Only the dead time at the two ends is cut. Pauses in the middle are kept.
public func activeRange(_ samples: [Double], duration: Double, threshold: Double = Tune.motionThreshold,
                        minRun: Double = 1, pad: Double = 1, fps: Int = Tune.sampleFPS) -> (Double, Double)? {
    let need = max(1, Int((minRun * Double(fps)).rounded()))
    var runs: [(Int, Int)] = []
    var start: Int?
    for (i, value) in (samples + [0]).enumerated() {
        if value > threshold {
            if start == nil { start = i }
        } else if let s = start {
            if i - s >= need { runs.append((s, i)) }
            start = nil
        }
    }
    guard let first = runs.first, let last = runs.last else { return nil }
    return (max(0, Double(first.0) / Double(fps) - pad), min(duration, Double(last.1) / Double(fps) + pad))
}

/// The lag (in samples) at which `other` best matches `reference`, and the correlation there.
/// Sample i of the reference is sample i + lag of the other. Lags from `around - reach` to
/// `around + reach` are tried; the score is -1 if they never overlap by `minOverlap` samples.
public func soundLag(_ reference: [Double], _ other: [Double], around: Int, reach: Int, minOverlap: Int) -> (Int, Double) {
    var best = (around, -1.0)
    reference.withUnsafeBufferPointer { a in
        other.withUnsafeBufferPointer { b in
            for lag in (around - reach)...(around + reach) {
                let first = max(0, -lag), last = min(a.count, b.count - lag)
                let n = last - first
                if n < minOverlap || n <= 0 { continue }
                var sa = 0.0, sb = 0.0
                for i in first..<last { sa += a[i]; sb += b[i + lag] }
                let ma = sa / Double(n), mb = sb / Double(n)
                var num = 0.0, da = 0.0, db = 0.0
                for i in first..<last {
                    let x = a[i] - ma, y = b[i + lag] - mb
                    num += x * y; da += x * x; db += y * y
                }
                let den = (da * db).squareRoot()
                let score = den > 0 ? num / den : 0
                if score > best.1 { best = (lag, score) }
            }
        }
    }
    return best
}

/// Whole hours to add to a camera's times so its recordings fall on the flights (a camera left
/// on another time zone). 0 when they already overlap or no whole-hour shift is convincing.
public func clockShiftHours(flights: [(Double, Double)], shots: [(Double, Double)]) -> Int {
    func total(_ hours: Int) -> Double {
        let d = Double(hours) * 3600
        return flights.reduce(0) { sum, f in sum + shots.reduce(0) { $0 + overlap(f.0, f.1, $1.0 + d, $1.1 + d) } }
    }
    if total(0) > 0 { return 0 }
    let best = (-14...14).max { total($0) < total($1) } ?? 0
    return total(best) >= 30 ? best : 0
}

/// Seconds to add to every camera recording so they fit the way a session is filmed: cameras
/// are started before a flight and stopped after it, so no recording should begin or end in
/// mid-flight. Returns the shift and how far either side of it the true answer may lie.
public func settleShift(flights: [(Double, Double)], shots: [(Double, Double)]) -> (Double, Double) {
    let step = 0.5, reach = 300.0
    func fits(_ shift: Double) -> Bool {
        for shot in shots {
            for edge in [shot.0 + shift, shot.1 + shift] where flights.contains(where: { $0.0 < edge && edge < $0.1 }) {
                return false
            }
        }
        return true
    }
    func cover(_ shift: Double) -> Double {
        flights.reduce(0) { sum, f in sum + shots.reduce(0) { $0 + overlap(f.0, f.1, $1.0 + shift, $1.1 + shift) } }
    }
    let steps = Int((reach / step).rounded())
    let grid = (-steps...steps).map { Double($0) * step }
    var covers: [Double: Double] = [:]
    for shift in grid where fits(shift) { covers[shift] = cover(shift) }
    let best = covers.values.max() ?? 0
    if best < Tune.minOverlap { return (0, 0) }
    let good = grid.filter { (covers[$0] ?? -1) >= best - step }
    if good.contains(0) { return (0, 0) }
    var runs: [[Double]] = []
    for shift in good {
        if let last = runs.last?.last, shift - last <= step { runs[runs.count - 1].append(shift) } else { runs.append([shift]) }
    }
    guard let run = runs.min(by: { min(abs($0.first!), abs($0.last!)) < min(abs($1.first!), abs($1.last!)) }) else { return (0, 0) }
    return ((run.first! + run.last!) / 2, (run.last! - run.first!) / 2)
}

/// Seconds into a quad clip at which the props start, if the clip begins with the quad at rest.
public func takeOff(_ motion: [Double], perSecond: Int = Tune.takeoffRate) -> Double? {
    let rest = 2 * perSecond, run = perSecond, level = 3.0
    guard motion.count >= run else { return nil }
    for i in 0...(motion.count - run) where motion[i] > level {
        let moving = motion[i..<(i + run)].filter { $0 > level }.count
        return i >= rest && Double(moving) >= Double(run) * 0.8 ? Double(i) / Double(perSecond) : nil
    }
    return nil
}

/// Where motor whine comes up out of quiet: (seconds into `levels`, how many dB it rose).
public func motorsStart(_ levels: [Double], perSecond: Int = Tune.takeoffRate) -> (Double, Double)? {
    let span = Int((Tune.motorSpan * Double(perSecond)).rounded())
    guard levels.count >= 2 * span else { return nil }
    var best: (rise: Double, index: Int, before: Double)?
    for i in span...(levels.count - span) {
        let before = levels[(i - span)..<i].reduce(0, +) / Double(span)
        let after = levels[i..<(i + span)].reduce(0, +) / Double(span)
        if before <= 4, best == nil || after - before > best!.rise { best = (after - before, i, before) }
    }
    guard let found = best, found.rise >= 8 else { return nil }
    // The rise is found to within a second or so. The start is the first sample near it that
    // is clearly up and stays up, which rules out a click just before.
    let second = perSecond
    let from = max(0, found.index - second), to = min(levels.count - second, found.index + second)
    if from < to {
        for i in from..<to where levels[i] > found.before + 3
            && levels[i..<(i + second)].reduce(0, +) / Double(second) > found.before + found.rise / 4 {
            return (Double(i) / Double(perSecond), found.rise)
        }
    }
    return (Double(found.index) / Double(perSecond), found.rise)
}

/// Where someone talks in a stretch of sound: (start, end) in seconds, or nil. Loudness cannot
/// tell a voice from other lasting sound, so the result is a proposal.
public func talkSpan(_ levels: [Double], perSecond: Int = Tune.talkRate) -> (Double, Double)? {
    guard !levels.isEmpty else { return nil }
    let floor = levels.sorted()[levels.count / 5]
    let loud = levels.map { $0 >= floor + 8 }
    let window = max(1, 3 * perSecond)
    let busy = loud.indices.map { i -> Bool in
        let lo = max(0, i - window / 2), hi = min(loud.count - 1, i + window / 2)
        return loud[i] && Double(loud[lo...hi].filter { $0 }.count) >= 0.5 * Double(window)
    }
    var runs: [(Int, Int)] = []
    for (i, on) in busy.enumerated() where on {
        if let last = runs.last, i - last.1 <= 4 * perSecond { runs[runs.count - 1].1 = i } else { runs.append((i, i)) }
    }
    for var (first, last) in runs {
        while first > 0, loud[first - 1] { first -= 1 }
        while last < loud.count - 1, loud[last + 1] { last += 1 }
        if Double(last - first + 1) / Double(perSecond) >= 4 {
            return (max(0, Double(first) / Double(perSecond) - 0.5),
                    min(Double(levels.count) / Double(perSecond), Double(last + 1) / Double(perSecond) + 1))
        }
    }
    return nil
}

// MARK: - Cameras on the pilot

extension Session {
    /// The recording from `source` (or the first camera that has one) running at clock time
    /// `when` with at least `need` seconds still to go.
    public func shot(at when: Double, prefer: Source? = nil, need: Double = 0, sound: Bool = false) -> Shot? {
        guard let pilot else { return nil }
        let order = Source.allCases.sorted { a, _ in a == prefer }
        for source in order {
            for shot in pilot.shots where shot.source == source {
                guard let clip = clip(shot.clip), !sound || clip.hasAudio else { continue }
                let begin = pilot.begin(shot)
                if begin <= when, begin + clip.duration - when >= need { return shot }
            }
        }
        return nil
    }

    /// The cameras with footage for a talking outro starting `at` seconds on `flight`'s clock.
    public func cameras(for flight: Flight, at: Double) -> [Source] {
        guard let epoch = clip(flight.clip)?.epoch else { return [] }
        return Source.allCases.filter { source in
            shot(at: epoch + at, prefer: source, need: Tune.minOutro, sound: true)?.source == source
        }
    }

    /// How many seconds later a picture is shown than where the automatic edit put it.
    public func moved(osdOf flight: Flight) -> Double? { flight.osd.map { $0.autoOffset - $0.offset } }
    public func moved(_ source: Source) -> Double? {
        guard let pilot, let view = pilot.view(source) else { return nil }
        return pilot.shift - pilot.autoShift + view.shift
    }
}

// MARK: - Osmo 360 framing

public let fovRange = 30.0...120.0

/// Where the Osmo 360's picture looks, on the camera's body: yaw 0 is where the front lens looks and
/// grows to the right, pitch grows upwards, and `fov` is how wide the flat picture is, in degrees.
public struct Framing: Hashable, Sendable {
    public var yaw: Double, pitch: Double, fov: Double
    public init(yaw: Double = 0, pitch: Double = 0, fov: Double = 100) { (self.yaw, self.pitch, self.fov) = (yaw, pitch, fov) }
}

func deg(_ r: Double) -> Double { r * 180 / .pi }
func rad(_ d: Double) -> Double { d * .pi / 180 }

/// An angle brought within -180 to 180 degrees.
public func wrapped(_ degrees: Double) -> Double {
    let d = (degrees + 180).truncatingRemainder(dividingBy: 360)
    return (d < 0 ? d + 360 : d) - 180
}

/// The vertical angle of a flat picture `fov` degrees wide with the shape `aspect`.
public func verticalFOV(_ fov: Double, aspect: Double) -> Double { deg(2 * atan(tan(rad(fov) / 2) / aspect)) }

/// Turn a box drawn on the panorama (fractions of it, from the top left; it is twice as wide as it is
/// tall and spans 360 by 180 degrees) into where to look and how wide. With `shape` given the picture
/// keeps that shape and is widened until it holds the whole box; otherwise it takes the shape of the box.
public func boxToFraming(_ box: CGRect, shape: Double? = nil) -> (Framing, Double) {
    let wide = Double(box.width) * 360
    let aspect = shape ?? max(0.5, min(2, tan(rad(min(wide, 170)) / 2) / tan(rad(min(max(Double(box.height) * 180, 1), 170)) / 2)))
    let yaw = wrapped((Double(box.midX) - 0.5) * 360)
    let pitch = max(-90, min(90, (0.5 - Double(box.midY)) * 180))
    let tall = deg(2 * atan(aspect * tan(rad(min(Double(box.height) * 180, 150)) / 2)))
    let fov = min(fovRange.upperBound, max(fovRange.lowerBound, shape == nil ? wide : max(wide, tall)))
    func tenth(_ v: Double) -> Double { (v * 10).rounded() / 10 + 0 }
    return (Framing(yaw: tenth(yaw), pitch: tenth(pitch), fov: tenth(fov)), aspect)
}

/// The box on the panorama that a framing takes in, for drawing it back. It may run off either side,
/// where the panorama goes on round from the other.
public func framingToBox(_ f: Framing, aspect: Double) -> CGRect {
    let w = f.fov / 360, h = verticalFOV(f.fov, aspect: aspect) / 180
    return CGRect(x: 0.5 + f.yaw / 360 - w / 2, y: 0.5 - f.pitch / 180 - h / 2, width: w, height: h)
}

/// Where the view looks at `time`, given key frames as (time, framing) in time order: it moves
/// evenly from each to the next and holds before the first and after the last.
public func framing(at time: Double, in keys: [(Double, Framing)]) -> Framing {
    guard let first = keys.first, let last = keys.last else { return Framing() }
    if time <= first.0 { return first.1 }
    if time >= last.0 { return last.1 }
    for (a, b) in zip(keys, keys.dropFirst()) where time <= b.0 {
        let k = b.0 > a.0 ? (time - a.0) / (b.0 - a.0) : 0
        // The view turns the short way round.
        return Framing(yaw: wrapped(a.1.yaw + wrapped(b.1.yaw - a.1.yaw) * k), pitch: a.1.pitch + (b.1.pitch - a.1.pitch) * k,
                       fov: a.1.fov + (b.1.fov - a.1.fov) * k)
    }
    return last.1
}

extension Session {
    /// A camera's key frames as (clock time before any shift, framing), in time order.
    public func keys(_ source: Source) -> [(Double, Framing)] {
        guard let pilot, let view = pilot.view(source) else { return [] }
        let begins = Dictionary(pilot.shots.map { ($0.clip, $0.begin) }, uniquingKeysWith: { a, _ in a })
        return view.frames.compactMap { f in begins[f.clip].map { ($0 + f.t, Framing(yaw: f.yaw, pitch: f.pitch, fov: f.fov)) } }
            .sorted { $0.0 < $1.0 }
    }
}

// MARK: - Which pictures are shown when

/// A stretch of a flight, on its clock, where one of the other pictures has footage, and the recording it comes from.
struct Run: Hashable, Sendable {
    var from: Double
    var to: Double
    var clip: String
}

/// A part of a piece of a flight that shows the same pictures throughout, on the flight's clock, with the recording
/// each of the other pictures comes from there.
struct Part: Hashable, Sendable {
    var from: Double
    var to: Double
    var shown: [Overlay: String]
}

extension Flight {
    /// The parts a piece of the flight, from `a` to `b` on its clock, is drawn in, given where each of the other pictures
    /// that can appear in it has footage. A picture is shown where it has footage and is not hidden. A camera with
    /// footage for less than 3 s of a stretch between the moments any of those pictures is hidden or shown again, or for
    /// less than half of a shorter one, is left out of that stretch: it would only flash by. The video and Custom both go
    /// by these parts, and they change where `hides`, which the Hide button goes by, changes its answer.
    func parts(from a: Double, to b: Double, footage: [Overlay: [Run]]) -> [Part] {
        // Where a picture that can appear is hidden or shown again: where `hides` changes its answer for it.
        let turns = (hidden ?? []).filter { $0.end > $0.start && footage[$0.picture] != nil }.flatMap { [$0.start - sameMoment, $0.end - sameMoment] }
        var parts: [Part] = []
        for (lo, hi) in divided(a, b, at: turns) {
            var here: [Overlay: [Run]] = [:]
            for (picture, runs) in footage where !hides(picture, at: (lo + hi) / 2) {
                let inside = runs.compactMap { run in min(hi, run.to) > max(lo, run.from) ? Run(from: max(lo, run.from), to: min(hi, run.to), clip: run.clip) : nil }
                let seconds = inside.reduce(0) { $0 + $1.to - $1.from }
                if case .camera = picture, seconds < min(Tune.minOverlap, (hi - lo) / 2) { continue }
                here[picture] = inside
            }
            for (from, to) in divided(lo, hi, at: here.values.joined().flatMap { [$0.from, $0.to] }) {
                let middle = (from + to) / 2
                let shown = here.compactMapValues { runs in runs.first { $0.from < middle && middle < $0.to }?.clip }
                if parts.last?.shown == shown { parts[parts.count - 1].to = to } else { parts.append(Part(from: from, to: to, shown: shown)) }
            }
        }
        return parts
    }
}

/// The stretch from `a` to `b` divided at the moments given that fall inside it.
private func divided(_ a: Double, _ b: Double, at moments: [Double]) -> [(Double, Double)] {
    let inside = Set(moments.filter { $0 > a && $0 < b }).sorted()
    return Array(zip([a] + inside, inside + [b]))
}

extension Session {
    /// Where each of the other pictures has footage in a stretch of a flight: switched on, from where each of its
    /// recordings starts to where it stops, less what was trimmed off. Where two recordings of one camera overlap, the
    /// later starts where the earlier stops. Less than 50 ms of one is left out. `seconds` is how long a recording lasts
    /// where the file read for it is not the one scanned, as a camera's small copy may stop sooner.
    func footage(_ flight: Flight, from a: Double, to b: Double, seconds: [String: Double] = [:]) -> [Overlay: [Run]] {
        var footage: [Overlay: [Run]] = [:]
        for bar in overlays(flight, from: a, to: b, seconds: seconds).sorted(by: { $0.kept.0 < $1.kept.0 }) {
            guard let (lo, hi) = bar.shown else { continue }
            let from = max(lo, footage[bar.kind]?.last?.to ?? lo)
            if hi - from > 0.05 { footage[bar.kind, default: []].append(Run(from: from, to: hi, clip: bar.recording)) }
        }
        return footage
    }

    /// The parts a piece of a flight is drawn in, from its recordings as the edit has them.
    func parts(_ flight: Flight, from a: Double, to b: Double) -> [Part] {
        flight.parts(from: a, to: b, footage: footage(flight, from: a, to: b))
    }

    /// The goggle display and the cameras shown in a part of a flight, as the layouts take them.
    func insets(_ shown: [Overlay: String], in flight: Flight) -> (osd: Inset?, cameras: [Inset]) {
        let osd = flight.osd.flatMap { o in shown[.osd].flatMap(clip).map { Inset(role: .osd, aspect: $0.aspect, corner: o.corner, size: o.size) } }
        let cameras = pilot.map { p in
            p.sources.compactMap { s in p.view(s).flatMap { v in shown[.camera(s)] == nil ? nil : Inset(role: .camera(s), aspect: v.aspect, corner: v.corner, size: v.size) } }
        } ?? []
        return (osd, cameras)
    }
}

/// What the video shows, for starting the custom layout from it.
private struct Showing {
    /// Each set of the other pictures the video shows together, and for how long, in the order they first come.
    var sets: [(pictures: Set<Role>, seconds: Double)] = []
    /// How the layouts take each picture, as it first comes, and the shape of the first flight.
    var insets: [Role: Inset] = [:]
    var flight: Double?
    let sources: [Source]

    var everyone: Set<Role> { sets.reduce(into: []) { $0.formUnion($1.pictures) } }

    /// Where `layout` puts the flight and these pictures, on the wide frame.
    func arranged(_ layout: Layout, _ pictures: Set<Role>, custom: [Placed]) -> [Placed] {
        onWide(layout, flight: flight ?? 4.0 / 3, osd: pictures.contains(.osd) ? insets[.osd] : nil,
               cameras: sources.compactMap { pictures.contains(.camera($0)) ? insets[.camera($0)] : nil }, custom: custom)
    }

    /// Where `layout` puts a picture for most of the time it is shown.
    func spot(_ layout: Layout, of role: Role, custom: [Placed]) -> CGRect? {
        var spots: [(rect: CGRect, seconds: Double)] = []
        for set in sets {
            guard let p = arranged(layout, set.pictures, custom: custom).first(where: { $0.role == role }) else { continue }
            if let i = spots.firstIndex(where: { $0.rect == p.rect }) { spots[i].seconds += set.seconds } else { spots.append((p.rect, set.seconds)) }
        }
        return spots.max { $0.seconds < $1.seconds }?.rect
    }
}

// MARK: - Edits the editor makes

extension Session {
    /// The shape the layout gives a camera's picture, or nil when the camera's own setting decides it.
    public func shape(of source: Source) -> Double? {
        guard let pilot else { return nil }
        let shown = pilot.sources.filter { pilot.view($0)?.enabled == true }
        switch layout {
        case .corners: return nil
        case .custom: return custom?.first { $0.role == .camera(source) }.map { $0.rect.width * wideCanvas / $0.rect.height }
        case .pilot: return shown.first == source ? wideCanvas : nil
        case .column:
            let osd = flights.contains { $0.keep && $0.osd?.enabled == true } ? column : 0.0
            let share = min(tallest, (1 - osd) / Double(max(1, shown.count)))
            return column * wideCanvas / share
        }
    }

    /// What the video shows, as the custom layout starts from it.
    private var showing: Showing {
        var out = Showing(sources: pilot?.sources ?? [])
        for flight in flights where flight.keep {
            guard let quad = clip(flight.clip) else { continue }
            out.flight = out.flight ?? quad.aspect
            for (a, b) in flight.pieces where min(b, quad.duration) - a > 0.1 {
                for part in parts(flight, from: a, to: min(b, quad.duration)) {
                    let (osd, cameras) = insets(part.shown, in: flight)
                    for inset in (osd.map { [$0] } ?? []) + cameras where out.insets[inset.role] == nil { out.insets[inset.role] = inset }
                    let pictures = Set(part.shown.keys.map(\.role))
                    if let i = out.sets.firstIndex(where: { $0.pictures == pictures }) {
                        out.sets[i].seconds += part.to - part.from
                    } else {
                        out.sets.append((pictures, part.to - part.from))
                    }
                }
            }
        }
        return out
    }

    /// Switch to the custom layout, starting from how `preset` draws the video for most of its length: each picture
    /// shown then goes where the preset puts it then. A camera that takes over from one of those, put by the preset
    /// where that one was for most of the time it is shown, goes there, behind it. Any other picture the video shows
    /// goes where Corners puts it, in front.
    public mutating func customise(from preset: Layout) {
        let showing = showing, had = custom ?? []
        let most = showing.sets.max { $0.seconds < $1.seconds }?.pictures ?? []
        var stack = showing.arranged(preset, most, custom: had).sorted { $0.order < $1.order }
        for camera in showing.sources.map(Role.camera) where showing.everyone.contains(camera) && !stack.contains(where: { $0.role == camera }) {
            guard let spot = showing.spot(preset, of: camera, custom: had),
                  let i = stack.firstIndex(where: { $0.role.isCamera && $0.rect == spot }) else { continue }
            stack.insert(Placed(role: camera, rect: spot, cover: stack[i].cover, order: 0), at: i)
        }
        stack = stack.enumerated().map { i, p in var p = p; p.order = i; return p }
        custom = stack + showing.arranged(.custom, showing.everyone, custom: stack).filter { p in !stack.contains { $0.role == p.role } }
        layout = .custom
    }

    /// Put one picture somewhere else in the custom layout.
    public mutating func place(_ picture: Placed) {
        custom = (custom ?? []).filter { $0.role != picture.role } + [picture]
    }

    /// Put one picture in front of the others in the custom layout. Each picture the video shows that has no place of
    /// its own yet, and so is drawn in front of the rest, first keeps where it is drawn, so that it can go behind this one.
    public mutating func bringToFront(_ picture: Placed) {
        let showing = showing, had = custom ?? []
        custom = had + showing.arranged(.custom, showing.everyone, custom: had).filter { p in !had.contains { $0.role == p.role } }
        var front = picture
        front.order = (custom?.map(\.order).max() ?? 0) + 1
        place(front)
    }

    /// Show a picture `later` seconds later than now (earlier if negative). The goggle display
    /// moves for one flight; a camera moves everywhere, with the other camera if `together`.
    public mutating func nudge(osdOf flight: String, later: Double) {
        guard let i = flights.firstIndex(where: { $0.clip == flight }), flights[i].osd != nil else { return }
        flights[i].osd!.offset = ((flights[i].osd!.offset - later) * 1000).rounded() / 1000
    }
    public mutating func nudge(_ source: Source, later: Double, together: Bool) {
        guard pilot?.views[source.rawValue] != nil else { return }
        if together {
            pilot!.shift = ((pilot!.shift + later) * 1000).rounded() / 1000
        } else {
            pilot!.views[source.rawValue]!.shift = ((pilot!.views[source.rawValue]!.shift + later) * 1000).rounded() / 1000
        }
    }

    /// Set where a camera looks at one moment. `whole` makes it the only framing; otherwise it
    /// is added as a key frame, replacing one at the same moment.
    public mutating func setFrame(_ source: Source, _ frame: KeyFrame, whole: Bool, aspect: Double?) {
        guard var view = pilot?.views[source.rawValue] else { return }
        if let aspect { view.aspect = aspect }
        view.frames = whole ? [frame] : view.frames.filter { !($0.clip == frame.clip && abs($0.t - frame.t) < 0.5) } + [frame]
        pilot!.views[source.rawValue] = view
    }

    /// Where a camera looks at `t` seconds into one of its recordings.
    public func framing(_ source: Source, clip: String, at t: Double) -> Framing {
        guard let begin = pilot?.shots.first(where: { $0.clip == clip })?.begin else { return Framing() }
        return FPVKit.framing(at: begin + t, in: keys(source))
    }
}

// MARK: Editing on the timeline

/// The shortest piece worth keeping after a split or a trim.
public let shortestPiece = 0.2

/// The things on the timeline that are made of pieces and can be split, trimmed and have pieces removed:
/// a flight's picture, the pilot talking after it, the flight's sound, and the goggle display or a camera
/// alongside it, where a removed piece is left out of the picture.
public enum Lane: Hashable, Sendable {
    case flight, talk, sound
    case picture(Overlay)
    /// The shortest piece worth keeping.
    var least: Double { self == .talk ? 1 : shortestPiece }
}

extension Session {
    /// The pieces of one lane of a flight, in order, on the flight clip's clock.
    public func pieces(_ lane: Lane, of clip: String) -> [(Double, Double)] {
        guard let flight = flights.first(where: { $0.clip == clip }) else { return [] }
        switch lane {
        case .flight: return flight.pieces
        case .talk: return flight.outro.map { $0.enabled ? $0.pieces : [] } ?? []
        case .sound: return stretches(from: 0, to: self.clip(clip)?.duration ?? flight.end, without: flight.silent ?? [])
        case .picture(let picture):
            let hidden = (flight.hidden ?? []).filter { $0.picture == picture }.map { Cut(start: $0.start, end: $0.end) }
            return stretches(from: 0, to: self.clip(clip)?.duration ?? flight.end, without: hidden)
        }
    }

    /// Keep exactly these pieces of a lane. A flight with none left is unticked, not lost; talking with
    /// none left is turned off; sound with none left is silent throughout, and a picture hidden throughout.
    mutating func setPieces(_ clip: String, _ pieces: [(Double, Double)], lane: Lane = .flight) {
        guard let i = flights.firstIndex(where: { $0.clip == clip }) else { return }
        let between = zip(pieces, pieces.dropFirst()).map { Cut(start: $0.0.1, end: $0.1.0) }
        switch lane {
        case .flight:
            guard let first = pieces.first, let last = pieces.last else { flights[i].keep = false; return }
            (flights[i].start, flights[i].end, flights[i].cuts) = (first.0, last.1, between)
        case .talk:
            guard let first = pieces.first, let last = pieces.last else { flights[i].outro?.enabled = false; return }
            flights[i].outro?.start = first.0
            flights[i].outro?.end = last.1
            flights[i].outro?.cuts = between.isEmpty ? nil : between
            flights[i].outro?.auto = false
        case .sound, .picture:
            let length = self.clip(clip)?.duration ?? flights[i].end
            // A stretch left out up to the end runs a thousandth of a second past it, as the moment a stretch ends and
            // the thousandth before it are in what follows (see `within`), and nothing follows the end.
            let end = length + sameMoment
            var gaps = [Cut(start: 0, end: end)]
            if let first = pieces.first, let last = pieces.last {
                gaps = (first.0 > 0.01 ? [Cut(start: 0, end: first.0)] : []) + between + (last.1 < length - 0.01 ? [Cut(start: last.1, end: end)] : [])
            }
            if case .picture(let picture) = lane {
                let hidden = (flights[i].hidden ?? []).filter { $0.picture != picture } + gaps.map { Hide(picture: picture, start: $0.start, end: $0.end) }
                flights[i].hidden = hidden.isEmpty ? nil : hidden
            } else {
                flights[i].silent = gaps.isEmpty ? nil : gaps
            }
        }
    }

    /// Show a picture again over the stretch of a flight it was left out of around a moment.
    @discardableResult
    public mutating func unhide(_ picture: Overlay, flight clip: String, at time: Double) -> Bool {
        guard let i = flights.firstIndex(where: { $0.clip == clip }), flights[i].hides(picture, at: time) else { return false }
        let kept = (flights[i].hidden ?? []).filter { !($0.picture == picture && within(time, from: $0.start, to: $0.end)) }
        flights[i].hidden = kept.isEmpty ? nil : kept
        return true
    }

    /// The piece a moment is in. Where one piece ends and the next starts, or a hidden or silent stretch starts, the
    /// moment is in what starts there; only the end of the last piece is in it.
    private func piece(_ clip: String, at time: Double, lane: Lane) -> (pieces: [(Double, Double)], index: Int)? {
        let found = pieces(lane, of: clip)
        return found.indices.first { i in
            within(time, from: found[i].0, to: found[i].1) || i == found.count - 1 && abs(time - found[i].1) <= sameMoment
        }.map { (found, $0) }
    }

    /// Cut a piece in two at a moment on the flight's clock. Nothing is removed; each half can then be
    /// trimmed or deleted.
    @discardableResult
    public mutating func split(_ clip: String, at time: Double, in lane: Lane = .flight) -> Bool {
        guard var (pieces, i) = piece(clip, at: time, lane: lane) else { return false }
        let (a, b) = pieces[i]
        guard time - a >= lane.least, b - time >= lane.least else { return false }
        pieces.replaceSubrange(i...i, with: [(a, time), (time, b)])
        setPieces(clip, pieces, lane: lane)
        return true
    }

    /// Drop what comes before (or after) a moment, within the piece it is in.
    @discardableResult
    public mutating func trim(_ clip: String, at time: Double, start: Bool, in lane: Lane = .flight) -> Bool {
        guard var (pieces, i) = piece(clip, at: time, lane: lane) else { return false }
        let (a, b) = pieces[i]
        guard (start ? b - time : time - a) >= lane.least, (start ? time - a : b - time) > 0.01 else { return false }
        pieces[i] = start ? (time, b) : (a, time)
        setPieces(clip, pieces, lane: lane)
        return true
    }

    /// Take out the piece a moment is in.
    @discardableResult
    public mutating func removePiece(_ clip: String, at time: Double, in lane: Lane = .flight) -> Bool {
        guard var (pieces, i) = piece(clip, at: time, lane: lane) else { return false }
        pieces.remove(at: i)
        setPieces(clip, pieces, lane: lane)
        return true
    }
}

// MARK: Dragging an edge on the timeline

extension Session {
    /// How far one edge of a piece may be dragged, on the flight's clock: an edge cannot pass the piece's
    /// other edge, the piece next to it, or the ends of what there is. The piece is named by where it
    /// starts now.
    public func edgeRange(_ clip: String, piece from: Double, start: Bool, in lane: Lane = .flight) -> ClosedRange<Double>? {
        guard let flight = flights.first(where: { $0.clip == clip }) else { return nil }
        let length = self.clip(clip)?.duration ?? flight.end
        let found = pieces(lane, of: clip)
        guard let i = found.firstIndex(where: { abs($0.0 - from) < 0.01 }) else { return nil }
        let (a, b) = found[i]
        if start {
            // Talking comes after the flight's recording has ended.
            let low = i > 0 ? found[i - 1].1 : lane == .talk ? length : 0
            return low <= b - lane.least ? low...(b - lane.least) : nil
        }
        let high = i + 1 < found.count ? found[i + 1].0 : lane == .talk ? a + 600 : length
        return a + lane.least <= high ? (a + lane.least)...high : nil
    }

    /// Put one edge of a piece at `time`, kept within what `edgeRange` allows. Returns the time used.
    @discardableResult
    public mutating func moveEdge(_ clip: String, piece from: Double, start: Bool, to time: Double, in lane: Lane = .flight) -> Double? {
        guard let range = edgeRange(clip, piece: from, start: start, in: lane) else { return nil }
        let at = min(max(time, range.lowerBound), range.upperBound)
        var found = pieces(lane, of: clip)
        guard let i = found.firstIndex(where: { abs($0.0 - from) < 0.01 }) else { return nil }
        found[i] = start ? (at, found[i].1) : (found[i].0, at)
        setPieces(clip, found, lane: lane)
        return at
    }

    /// The other pictures that run alongside a stretch of a flight (from `a` to `b` on its clock): the
    /// goggle display, and each recording of a camera filming the pilot. For drawing their tracks.
    /// `seconds` is how long a recording lasts where that is not as it was scanned.
    public func overlays(_ flight: Flight, from a: Double, to b: Double, seconds: [String: Double] = [:]) -> [OverlayBar] {
        var bars: [OverlayBar] = []
        func bar(_ kind: Overlay, _ recording: String, begin: Double, length: Double, skip: Double?, drop: Double?) {
            let whole = (begin, begin + length)
            let kept = (begin + (skip ?? 0), begin + length - (drop ?? 0))
            guard min(whole.1, b) - max(whole.0, a) > 0.05 else { return }
            let (lo, hi) = (max(a, kept.0), min(b, kept.1))
            bars.append(OverlayBar(kind: kind, recording: recording, whole: whole, kept: kept, shown: hi - lo > 0.05 ? (lo, hi) : nil))
        }
        if let osd = flight.osd, osd.enabled, let goggles = clip(osd.clip) {
            // Flight time t is goggle time t + offset.
            bar(.osd, goggles.id, begin: -osd.offset, length: seconds[goggles.id] ?? goggles.duration, skip: osd.skip, drop: osd.drop)
        }
        if let pilot, let epoch = clip(flight.clip)?.epoch {
            for shot in pilot.shots {
                guard pilot.view(shot.source)?.enabled == true, let camera = clip(shot.clip) else { continue }
                bar(.camera(shot.source), camera.id, begin: pilot.begin(shot) - epoch, length: seconds[camera.id] ?? camera.duration, skip: shot.skip, drop: shot.drop)
            }
        }
        return bars
    }

    /// Which stretches of a piece of a flight the other pictures are shown over, on the flight's clock.
    public func covered(_ flight: Flight, from a: Double, to b: Double) -> (osd: (Double, Double)?, cameras: [Source: [(Double, Double)]]) {
        var osd: (Double, Double)?
        var cameras: [Source: [(Double, Double)]] = [:]
        for bar in overlays(flight, from: a, to: b) {
            guard let shown = bar.shown else { continue }
            if case .camera(let source) = bar.kind { cameras[source, default: []].append(shown) } else { osd = shown }
        }
        return (osd, cameras)
    }

    /// Put the start or the end of one of the other pictures at a moment on a flight's clock: the picture
    /// is left out before its start, or after its end. The recording keeps its place in time; at least
    /// half a second of it stays. Returns the moment used.
    @discardableResult
    public mutating func trimOverlay(_ kind: Overlay, recording: String, flight: String, start: Bool, to time: Double) -> Double? {
        guard let f = flights.firstIndex(where: { $0.clip == flight }), let length = clip(recording)?.duration else { return nil }
        // Work on the recording's own clock: `into` is how far into it the moment is.
        func cut(_ into: Double, _ skip: Double?, _ drop: Double?) -> (Double?, Double?, Double) {
            if start {
                let at = min(max(0, into), length - (drop ?? 0) - 0.5)
                return (at < 0.05 ? nil : at, drop, at)
            }
            let at = max(min(length, into), (skip ?? 0) + 0.5)
            return (skip, length - at < 0.05 ? nil : length - at, at)
        }
        switch kind {
        case .osd:
            guard let osd = flights[f].osd, osd.clip == recording else { return nil }
            let (skip, drop, at) = cut(time + osd.offset, osd.skip, osd.drop)
            flights[f].osd?.skip = skip
            flights[f].osd?.drop = drop
            return at - osd.offset
        case .camera:
            guard let pilot, let epoch = clip(flight)?.epoch, let i = pilot.shots.firstIndex(where: { $0.clip == recording }) else { return nil }
            let begin = pilot.begin(pilot.shots[i]) - epoch
            let (skip, drop, at) = cut(time - begin, pilot.shots[i].skip, pilot.shots[i].drop)
            self.pilot?.shots[i].skip = skip
            self.pilot?.shots[i].drop = drop
            return at + begin
        }
    }
}

extension Session {
    /// The camera recording a stretch of a flight takes its sound from, as the video is put together: the
    /// first camera that is shown and was recording with sound then. `begin` is where that recording
    /// starts on the flight's clock.
    public func soundShot(for flight: Flight, from a: Double, to b: Double) -> (shot: Shot, begin: Double)? {
        guard let pilot, let epoch = clip(flight.clip)?.epoch else { return nil }
        for source in pilot.sources where pilot.view(source)?.enabled == true {
            for shot in pilot.shots.sorted(by: { $0.begin < $1.begin }) where shot.source == source {
                guard let camera = clip(shot.clip), camera.hasAudio else { continue }
                let begin = pilot.begin(shot) - epoch
                if overlap(a, b, begin, begin + camera.duration) > 0.05 { return (shot, begin) }
            }
        }
        return nil
    }
}

/// One of the pictures shown with the flight.
public enum Overlay: Hashable, Sendable { case osd, camera(Source) }

extension Overlay {
    /// The picture as the layouts know it.
    var role: Role {
        switch self {
        case .osd: .osd
        case .camera(let source): .camera(source)
        }
    }
}

extension Role {
    var isCamera: Bool { if case .camera = self { true } else { false } }
}

extension Overlay: Codable {
    /// Saved as its name: "osd", or the camera's.
    public init(from decoder: Decoder) throws {
        let name = try decoder.singleValueContainer().decode(String.self)
        if name == "osd" { self = .osd; return }
        guard let source = Source(rawValue: name) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "No picture is called \(name)."))
        }
        self = .camera(source)
    }

    public func encode(to encoder: Encoder) throws {
        var saved = encoder.singleValueContainer()
        switch self {
        case .osd: try saved.encode("osd")
        case .camera(let source): try saved.encode(source.rawValue)
        }
    }
}

/// One recording on one of the thin tracks, against a stretch of a flight. All times are on the flight's clock.
public struct OverlayBar: Sendable {
    public var kind: Overlay
    public var recording: String
    /// The whole recording, wherever it starts and ends.
    public var whole: (Double, Double)
    /// What is left of it after trimming.
    public var kept: (Double, Double)
    /// The part actually shown within the stretch asked about, if any.
    public var shown: (Double, Double)?
}

// MARK: Moving a flight to another place in the video

extension Session {
    /// Put a flight somewhere else in the running order: just before `other`, or at the end with `nil`.
    /// All of its pieces and the talking after it go with it. Returns whether the order changed.
    @discardableResult
    public mutating func moveFlight(_ clip: String, before other: String?) -> Bool {
        guard clip != other, let from = flights.firstIndex(where: { $0.clip == clip }) else { return false }
        let before = flights.map(\.clip)
        let flight = flights.remove(at: from)
        let to = other.flatMap { o in flights.firstIndex { $0.clip == o } } ?? flights.count
        flights.insert(flight, at: to)
        return flights.map(\.clip) != before
    }
}
