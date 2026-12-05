import AVFoundation
import FPVKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Where the video is now. Kept apart from the rest of the edit so the strip can follow it
/// thirty times a second without the whole screen being drawn again.
@MainActor
final class Playhead: ObservableObject {
    @Published var time = 0.0
    @Published var playing = false
}

/// Small pictures for the strip, made as they are needed. They are read straight from the flight recording:
/// drawing the whole composed picture for each one means decoding every camera again alongside the player,
/// which is more than the phone's decoder will do at once.
@MainActor
final class Thumbs: ObservableObject {
    struct Want { var key: String; var clip: String; var clock: Double }

    @Published var images: [String: CGImage] = [:]
    private var job: Task<Void, Never>?
    private var makers: [String: AVAssetImageGenerator] = [:]

    /// The Osmo 360's framing the pictures of each of its recordings were made with.
    private var framed: [String: [KeyFrame]] = [:]

    func load(_ session: Session, wanted: [Want]) {
        if images.count > 600 { images = [:] }
        job?.cancel()
        // An Osmo 360 picture shows the view chosen for it, so a new view makes it again.
        let frames = session.pilot?.view(.osmo360)?.frames ?? []
        for id in Set(wanted.map(\.clip)) where session.clip(id)?.kind == .osmo360 && framed[id] != frames {
            framed[id] = frames
            images = images.filter { !$0.key.hasPrefix(id + "|") }
        }
        let missing = wanted.filter { images[$0.key] == nil }
        guard !missing.isEmpty else { return }
        job = Task {
            for item in missing {
                if Task.isCancelled { return }
                guard let made = await picture(session, item) else { continue }
                if Task.isCancelled { return }
                images[item.key] = made
            }
        }
    }

    private func picture(_ session: Session, _ item: Want) async -> CGImage? {
        guard let clip = session.clip(item.clip) else { return nil }
        if clip.kind == .osmo360 {
            let look = session.framing(.osmo360, clip: clip.id, at: item.clock)
            let aspect = session.shape(of: .osmo360) ?? session.pilot?.view(.osmo360)?.aspect ?? 4 / 3
            return await sphere(session.proxyURL(clip) ?? session.url(clip), at: item.clock, rig: clip.rig ?? .ideal, color: clip.color)?
                .picture(.flat(look), width: 240, aspect: aspect)
        }
        guard let maker = maker(session, item.clip) else { return nil }
        return try? await maker.image(at: CMTime(seconds: item.clock, preferredTimescale: 600)).image
    }

    private func maker(_ session: Session, _ id: String) -> AVAssetImageGenerator? {
        if let made = makers[id] { return made }
        guard let clip = session.clip(id) else { return nil }
        let maker = AVAssetImageGenerator(asset: asset(session.proxyURL(clip) ?? session.url(clip)))
        maker.appliesPreferredTrackTransform = true
        maker.maximumSize = CGSize(width: 240, height: 240)
        // The nearest whole frame the recording keeps is plenty for a picture this small, and far quicker.
        maker.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        maker.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        makers[id] = maker
        return maker
    }
}

/// How loud each camera recording is through its length, for drawing the sound track. Read once per
/// recording, from the camera's small copy when there is one.
@MainActor
final class Waves: ObservableObject {
    static let rate = 5
    @Published var levels: [String: [Double]] = [:]
    private var asked: Set<String> = []

    /// The same for a sound file the user added, kept under the name given.
    func load(_ url: URL, as key: String) {
        guard asked.insert(key).inserted else { return }
        Task {
            let found = await Task.detached(priority: .utility) { try? await audioLevels(url, perSecond: Waves.rate) }.value
            if let found { levels[key] = found }
        }
    }

    func load(_ session: Session, _ ids: [String]) {
        for id in ids where asked.insert(id).inserted {
            guard let clip = session.clip(id) else { continue }
            let url = session.proxyURL(clip) ?? session.url(clip)
            Task {
                let found = await Task.detached(priority: .utility) { try? await audioLevels(url, perSecond: Waves.rate) }.value
                if let found { levels[id] = found }
            }
        }
    }
}

/// The timeline under the video. The flight runs along the top track as small pictures; under it, one
/// thin track each for the goggle display and the cameras shows where they have a picture. Drag the
/// timeline to move through the video, pinch to zoom, tap a piece to go to it, and drag the yellow ends
/// of the outlined piece to trim it.
struct TimeStrip: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: Playhead
    @ObservedObject var thumbs: Thumbs
    @ObservedObject var waves: Waves
    @State private var perSecond = 30.0
    @State private var pinchFrom: Double?
    @State private var mode: Mode?
    @State private var moved = false
    @State private var trim: Trim?
    @State private var slide: Slide?
    @State private var selected: Track?
    @State private var move: Move?
    @State private var barTrim: BarTrim?
    /// While an end is dragged near the side of the screen the timeline rolls along under the finger:
    /// how far it has rolled, where the finger is, and the loop doing the rolling.
    @State private var rolled = 0.0
    @State private var finger = CGPoint.zero
    @State private var pulled = 0.0
    @State private var roller: Task<Void, Never>?

    /// What a finger on the timeline is doing. A finger that comes down on one of the thin tracks is
    /// `holding`: if it stays still for a moment it takes hold of that track to slide it in time,
    /// and if it moves first it moves the timeline as anywhere else.
    private enum Mode {
        case scrub(from: Double), trim(Mark, start: Bool)
        case holding(Hold, from: Double), sliding(Track, flight: String), moving(String)
        /// An end of a recording on a thin track being dragged: it starts at `from` and may go between `low` and `high`.
        case trimBar(BarTrim, from: Double, low: Double, high: Double)
    }
    /// What a finger is resting on before it has taken hold: one of the thin tracks, or a flight.
    private enum Hold { case track(Track, flight: String), piece(String) }
    /// A flight being carried to another place in the video: which, the flight it would land in front of
    /// (none for the end), and where that is on the timeline.
    private struct Move: Equatable { var flight: String; var before: String?; var at: Double }
    /// An end of the goggle display's or a camera's recording being dragged, on its flight's clock.
    private struct BarTrim: Equatable { var kind: Overlay; var recording: String; var flight: String; var start: Bool; var time: Double }
    /// A thin track being slid in time: which, for which flight, and by how many seconds (later is positive).
    private struct Slide: Equatable { var track: Track; var flight: String; var later: Double }
    /// An edge being dragged: which piece, which end, and where on the flight's clock it is now.
    private struct Trim: Equatable { var mark: Mark; var start: Bool; var time: Double }
    /// One of the thin tracks under the flight.
    private enum Track: Hashable {
        case goggles, camera(Source), sound, music
        var name: String { if case .camera(let source) = self { return source.name }; return self == .sound ? "Sound" : self == .music ? "Your sound" : "Goggles" }
        var color: Color {
            switch self {
            case .goggles: Color(red: 0.25, green: 0.78, blue: 0.42)
            case .camera: Color(red: 1.0, green: 0.6, blue: 0.2)
            case .sound: Color(red: 0.62, green: 0.45, blue: 0.95)
            case .music: Color(red: 0.95, green: 0.35, blue: 0.6)
            }
        }
        init(_ kind: Overlay) { if case .camera(let source) = kind { self = .camera(source) } else { self = .goggles } }
        /// The picture it shows, for the goggle display's track and the cameras'.
        var picture: Overlay? {
            switch self {
            case .goggles: .osd
            case .camera(let source): .camera(source)
            case .sound, .music: nil
            }
        }
    }

    private let ruler = 18.0
    private let tall = 52.0
    private let thin = 26.0
    private let gap = 5.0
    private let grab = 24.0
    private var aspect: Double { model.session.widescreen ? 16 / 9 : 4 / 3 }
    /// Seconds one small picture covers.
    private var step: Double { tall * aspect / perSecond }

    private var tracks: [Track] {
        let session = model.session
        return (session.flights.contains { $0.keep && $0.osd?.enabled == true } ? [Track.goggles] : [])
            + (session.pilot?.sources.filter { session.pilot?.view($0)?.enabled == true }.map(Track.camera) ?? [])
            + (session.pilot?.shots.contains { session.clip($0.clip)?.hasAudio == true } == true ? [Track.sound] : [])
            + (session.music != nil ? [Track.music] : [])
    }
    private var height: Double { ruler + tall + (tracks.isEmpty ? 0 : gap + Double(tracks.count) * (thin + gap)) }

    var body: some View {
        VStack(spacing: 6) {
            controls
            GeometryReader { geo in
                Canvas { context, size in draw(&context, size) }
                    .overlay { Rectangle().fill(.white).frame(width: 2).shadow(radius: 1).allowsHitTesting(false) }
                    .contentShape(Rectangle())
                    .gesture(drag(width: geo.size.width))
                    .simultaneousGesture(pinch)
                    .task(id: Window(built: model.built.map { ObjectIdentifier($0.composition) }, step: step,
                                     bucket: Int(playhead.time * perSecond / max(1, geo.size.width / 2)), width: geo.size.width,
                                     edge: trim.map { Int($0.time / max(0.5, step)) })) {
                        guard let built = model.built else { return }
                        let reach = geo.size.width * 1.5 / perSecond
                        var wanted: [Tile] = []
                        for mark in built.marks where !mark.outro && mark.at < playhead.time + reach && mark.at + mark.length > playhead.time - reach {
                            let (a, b) = span(mark)
                            wanted += tiles(mark, from: max(a, mark.start + playhead.time - reach - mark.at), to: min(b, mark.start + playhead.time + reach - mark.at))
                        }
                        var wants = wanted.map { Thumbs.Want(key: $0.key, clip: $0.flight, clock: $0.clock) }
                        var heard: [String] = []
                        let session = model.session
                        for mark in built.marks where !mark.outro && mark.at < playhead.time + reach && mark.at + mark.length > playhead.time - reach {
                            guard let flight = session.flights.first(where: { $0.clip == mark.flight }) else { continue }
                            let (a, b) = (mark.start + max(0, playhead.time - reach - mark.at), mark.start + min(mark.length, playhead.time + reach - mark.at))
                            for bar in session.overlays(flight, from: a, to: b) {
                                guard let shown = bar.shown else { continue }
                                wants += barTiles(bar, from: shown.0, to: shown.1).map { Thumbs.Want(key: $0.key, clip: bar.recording, clock: $0.clock) }
                            }
                            if let sound = session.soundShot(for: flight, from: a, to: b) { heard.append(sound.shot.clip) }
                        }
                        thumbs.load(session, wanted: wants)
                        waves.load(session, heard)
                        if let music = session.music, let url = session.musicURL { waves.load(url, as: "music:" + music.file) }
                    }
            }
            .frame(height: height)
            #if DEBUG
            // For looking at a trim in progress in the simulator, where nothing can drag: FPV_TRIMVIEW=1 holds
            // the end of the first piece 8 seconds in from where it is.
            .task(id: model.built.map { ObjectIdentifier($0.composition) }) {
                if ProcessInfo.processInfo.environment["FPV_TRIMVIEW"] != nil, let mark = model.built?.marks.first {
                    trim = Trim(mark: mark, start: false, time: mark.start + mark.length - 8)
                }
                // FPV_MOVEVIEW=1 shows the first flight being carried to the end, with a camera track selected.
                if ProcessInfo.processInfo.environment["FPV_MOVEVIEW"] != nil, let built = model.built, let mark = built.marks.first {
                    move = Move(flight: mark.flight, before: built.marks.last.flatMap { $0.flight == mark.flight ? nil : $0.flight }, at: built.marks.last?.at ?? built.seconds)
                    selected = tracks.last
                }
                // FPV_BARVIEW=1 selects the goggle track, as after a tap on it.
                if ProcessInfo.processInfo.environment["FPV_BARVIEW"] != nil { selected = tracks.first }
                // FPV_SLIDEVIEW=1 holds the goggle track 1.5 seconds later, as if a finger had slid it.
                if ProcessInfo.processInfo.environment["FPV_SLIDEVIEW"] != nil, let mark = model.built?.marks.first {
                    slide = Slide(track: .goggles, flight: mark.flight, later: 1.5)
                }
            }
            #endif
            tools
        }
        .padding(.vertical, 6)
        .background(Color.black)
        .foregroundStyle(.white)
    }

    private struct Window: Hashable { var built: ObjectIdentifier?; var step: Double; var bucket: Int; var width: Double; var edge: Int? }

    // MARK: Drawing

    private struct Tile { var key: String; var flight: String; var clock: Double; var grid: Double }

    /// The stretch of its flight's clock a piece covers, with an edge that is being dragged where the finger has it.
    private func span(_ mark: Mark) -> (Double, Double) {
        guard let trim, trim.mark == mark else { return (mark.start, mark.start + mark.length) }
        return trim.start ? (trim.time, mark.start + mark.length) : (mark.start, trim.time)
    }

    /// The small pictures for a stretch of a flight. Each sits on a fixed grid of the flight's own clock, so
    /// cutting or trimming does not move it and its picture is kept.
    private func tiles(_ mark: Mark, from: Double, to: Double) -> [Tile] {
        guard to > from else { return [] }
        return (Int(from / step)...Int(to / step)).map { k in
            let clock = min(max(Double(k) * step, from), max(from, to - 0.05))
            return Tile(key: "\(mark.flight)|\(mark.outro)|\(Int((clock * 2).rounded()))", flight: mark.flight, clock: clock, grid: Double(k) * step)
        }
    }

    /// The small pictures for a stretch of a recording on one of the thin tracks, between two moments of the
    /// flight's clock. They sit on a fixed grid of the recording's own clock, so sliding it keeps them.
    private func barTiles(_ bar: OverlayBar, from: Double, to: Double) -> [(key: String, clock: Double, grid: Double)] {
        guard to > from else { return [] }
        let shape = min(2, max(1, model.session.clip(bar.recording)?.aspect ?? 16 / 9))
        let each = thin * shape / perSecond
        return (Int(max(0, from - bar.whole.0) / each)...Int(max(0, to - bar.whole.0) / each)).map { k in
            let clock = Double(k) * each
            return ("\(bar.recording)|\(Int((clock * 2).rounded()))", clock, clock)
        }
    }

    /// Draw a picture to fill a box, cropped to it, keeping its shape.
    private func fill(_ context: GraphicsContext, _ image: CGImage, in box: CGRect) {
        var inside = context
        inside.clip(to: Path(box))
        let (shape, wanted) = (Double(image.width) / Double(max(1, image.height)), box.width / box.height)
        let size = shape > wanted ? CGSize(width: box.height * shape, height: box.height) : CGSize(width: box.width, height: box.width / shape)
        inside.draw(Image(decorative: image, scale: 1), in: CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height))
    }

    private func draw(_ context: inout GraphicsContext, _ size: CGSize) {
        guard let built = model.built else { return }
        let session = model.session
        let now = playhead.time
        let x = { (time: Double) in size.width / 2 + (time - now) * perSecond }
        let (from, to) = (now - size.width / 2 / perSecond, now + size.width / 2 / perSecond)

        // Times along the top.
        let every = [1.0, 2, 5, 10, 15, 30, 60, 120, 300].first { $0 * perSecond >= 70 } ?? 600
        var tick = max(0, (from / every).rounded(.down) * every)
        while tick <= min(to, built.seconds) {
            context.draw(Text(clock(tick)).font(.caption2).foregroundStyle(.gray), at: CGPoint(x: x(tick), y: ruler / 2))
            context.fill(Path(ellipseIn: CGRect(x: x(tick + every / 2) - 1, y: ruler / 2 - 1, width: 2, height: 2)), with: .color(.gray))
            tick += every
        }

        let rows = tracks
        let rowY = { (row: Int) in ruler + tall + gap + Double(row) * (thin + gap) }
        // The thin tracks' lanes, so an empty one still reads as a track.
        for row in rows.indices {
            let lane = CGRect(x: max(0, x(0)), y: rowY(row), width: min(size.width, x(built.seconds)) - max(0, x(0)), height: thin)
            if lane.width > 0 { context.fill(Path(roundedRect: lane, cornerRadius: 4), with: .color(Color(white: 0.13))) }
        }

        let current = trim?.mark ?? built.mark(at: now)
        // The piece being trimmed is drawn last, over its neighbours, so it can be seen growing.
        let order = built.marks.filter { $0 != trim?.mark } + (trim.map { [$0.mark] } ?? [])
        for mark in order where mark.at < to + 600 && mark.at + mark.length > from - 600 {
            let (a, b) = span(mark)
            // Where a moment on the flight's clock sits across the screen, for this piece.
            let place = { (time: Double) in x(mark.at) + (time - mark.start) * perSecond }
            let box = CGRect(x: place(a) + 1, y: ruler, width: max(2, (b - a) * perSecond - 2), height: tall)
            guard box.maxX > 0, box.minX < size.width else { continue }
            let shape = Path(roundedRect: box, cornerRadius: 5)
            context.fill(shape, with: .color(mark.outro ? Color(red: 0.45, green: 0.3, blue: 0.1) : Color(white: 0.2)))
            var inside = context
            inside.clip(to: shape)
            if mark.outro {
                inside.draw(Text("Talking").font(.caption2.bold()).foregroundStyle(.white), at: CGPoint(x: Double(max(box.minX, 0)) + 6, y: ruler + 10), anchor: .leading)
            } else {
                let seen = (a + max(0, -Double(box.minX) / perSecond), b - max(0, Double(box.maxX - size.width) / perSecond))
                for tile in tiles(mark, from: seen.0, to: seen.1) {
                    guard let image = thumbs.images[tile.key] else { continue }
                    inside.draw(Image(decorative: image, scale: 1), in: CGRect(x: place(tile.grid), y: ruler, width: step * perSecond + 0.5, height: tall))
                }
            }

            // Under it: the goggle display's and each camera's recording alongside this piece.
            if let flight = session.flights.first(where: { $0.clip == mark.flight }) {
                if mark.outro {
                    if let source = flight.outro?.source, let row = rows.firstIndex(of: .camera(source)) {
                        let bar = CGRect(x: place(a) + 1, y: rowY(row), width: max(2, (b - a) * perSecond - 2), height: thin)
                        context.fill(Path(roundedRect: bar, cornerRadius: 4), with: .color(Track.camera(source).color.opacity(mark == current ? 0.95 : 0.6)))
                    }
                    if let row = rows.firstIndex(of: .sound) {
                        // The talking always has its own sound.
                        let bar = CGRect(x: place(a) + 1, y: rowY(row), width: max(2, (b - a) * perSecond - 2), height: thin)
                        context.fill(Path(roundedRect: bar, cornerRadius: 4), with: .color(Track.sound.color.opacity(0.6)))
                    }
                } else {
                    for bar in session.overlays(flight, from: a, to: b) {
                        let track = Track(bar.kind)
                        guard let row = rows.firstIndex(of: track) else { continue }
                        // A track that is being slid is drawn where the finger has it. The goggle display is
                        // lined up flight by flight; a camera is one recording across all of them.
                        let held = slide.map { $0.track == track && (track != .goggles || $0.flight == mark.flight) } ?? false
                        let later = held ? (slide?.later ?? 0) : 0
                        let chosen = selected == track
                        // The whole recording, faint: it keeps its own length wherever it is moved. The goggle
                        // display's belongs to this flight, so all of it is drawn; a camera's runs on past the
                        // piece into other flights, so only its part here is.
                        var whole = (bar.whole.0 + later, bar.whole.1 + later)
                        if track != .goggles { whole = (max(a, whole.0), min(b, whole.1)) }
                        if whole.1 > whole.0 {
                            let ghost = CGRect(x: place(whole.0) + 1, y: rowY(row) + 2, width: max(2, (whole.1 - whole.0) * perSecond - 2), height: thin - 4)
                            context.fill(Path(roundedRect: ghost, cornerRadius: 3), with: .color(track.color.opacity(0.3)))
                        }
                        // The part of it that is shown, solid: what trimming and the piece's ends leave.
                        var shown = bar.shown.map { (max(a, $0.0 + later), min(b, $0.1 + later)) }
                        if let barTrim, barTrim.recording == bar.recording, barTrim.flight == mark.flight {
                            shown = barTrim.start ? (max(a, barTrim.time), min(b, bar.kept.1)) : (max(a, bar.kept.0), min(b, barTrim.time))
                        }
                        guard let shown, shown.1 > shown.0 else { continue }
                        let solid = CGRect(x: place(shown.0) + 1, y: rowY(row), width: max(2, (shown.1 - shown.0) * perSecond - 2), height: thin)
                        let shape = Path(roundedRect: solid, cornerRadius: 4)
                        context.fill(shape, with: .color(track.color.opacity(held || chosen || mark == current ? 0.95 : 0.6)))
                        // Small pictures from the recording itself, with a strip of the track's colour under them.
                        var pictures = context
                        pictures.clip(to: shape)
                        let each = thin * min(2, max(1, session.clip(bar.recording)?.aspect ?? 16 / 9))
                        for tile in barTiles(bar, from: shown.0 - later, to: shown.1 - later) {
                            guard let image = thumbs.images[tile.key] else { continue }
                            fill(pictures, image, in: CGRect(x: place(bar.whole.0 + later + tile.grid), y: rowY(row), width: each + 0.5, height: thin))
                        }
                        pictures.fill(Path(CGRect(x: solid.minX, y: solid.maxY - 3, width: solid.width, height: 3)), with: .color(track.color))
                        // Where it is hidden: dimmed and struck through. Where it was split: a dark line.
                        for hide in flight.hidden ?? [] where hide.picture == bar.kind {
                            if hide.end <= hide.start {
                                if hide.start > shown.0, hide.start < shown.1 {
                                    pictures.fill(Path(CGRect(x: place(hide.start) - 1, y: solid.minY, width: 2, height: thin)), with: .color(.black.opacity(0.8)))
                                }
                                continue
                            }
                            let (lo, hi) = (max(shown.0, hide.start), min(shown.1, hide.end))
                            guard hi > lo else { continue }
                            let dim = CGRect(x: place(lo), y: solid.minY, width: (hi - lo) * perSecond, height: thin)
                            var struck = pictures
                            struck.clip(to: Path(dim))
                            struck.fill(Path(dim), with: .color(.black.opacity(0.62)))
                            // Only the lines on screen are drawn; they keep their places as the strip moves.
                            let seen = (max(dim.minX, 0), min(dim.maxX, size.width))
                            var lines = Path()
                            let before = max(0, ((seen.0 - dim.minX) / 7).rounded(.down)) * 7
                            var at = dim.minX - thin + before
                            while at < seen.1 { lines.move(to: CGPoint(x: at, y: dim.maxY)); lines.addLine(to: CGPoint(x: at + thin, y: dim.minY)); at += 7 }
                            struck.stroke(lines, with: .color(track.color.opacity(0.75)), lineWidth: 1.5)
                            if seen.1 - seen.0 > 56 {
                                struck.draw(Text("Hidden").font(.system(size: 9, weight: .bold)).foregroundStyle(.white),
                                            at: CGPoint(x: (seen.0 + seen.1) / 2, y: dim.midY))
                            }
                        }
                        context.stroke(shape, with: .color(held || chosen ? .white : track.color), lineWidth: held ? 2 : chosen ? 1.5 : 1)
                        // A selected track has a handle at each end of what is shown, to trim it.
                        if chosen, mark == current, slide == nil {
                            for (edge, isStart) in [(solid.minX, true), (solid.maxX, false)] {
                                let pulling = barTrim.map { $0.recording == bar.recording && $0.start == isStart } ?? false
                                let handle = CGRect(x: isStart ? edge : edge - 9, y: rowY(row) - 2, width: 9, height: thin + 4)
                                context.fill(Path(roundedRect: handle, cornerRadius: 3), with: .color(pulling ? .yellow : .white))
                                context.fill(Path(roundedRect: CGRect(x: handle.midX - 1, y: handle.midY - 4, width: 2, height: 8), cornerRadius: 1), with: .color(.black.opacity(0.6)))
                            }
                        }
                    }
                    // The sound: faint where it has been cut out, solid where it plays, with how loud it is.
                    if let row = rows.firstIndex(of: .sound), let sound = session.soundShot(for: flight, from: a, to: b) {
                        let chosen = selected == .sound
                        let all = CGRect(x: place(a) + 1, y: rowY(row) + 2, width: max(2, (b - a) * perSecond - 2), height: thin - 4)
                        context.fill(Path(roundedRect: all, cornerRadius: 3), with: .color(Track.sound.color.opacity(0.22)))
                        let loud = waves.levels[sound.shot.clip]
                        for (lo, hi) in flight.audible(from: a, to: b) {
                            let solid = CGRect(x: place(lo) + 1, y: rowY(row), width: max(2, (hi - lo) * perSecond - 2), height: thin)
                            let shape = Path(roundedRect: solid, cornerRadius: 4)
                            context.fill(shape, with: .color(Track.sound.color.opacity(chosen || mark == current ? 0.5 : 0.35)))
                            if let loud {
                                var wave = Path()
                                var px = max(solid.minX, 0)
                                while px < min(solid.maxX, size.width) {
                                    let moment = mark.start + (px - x(mark.at)) / perSecond - sound.begin
                                    let index = Int(moment * Double(Waves.rate))
                                    if index >= 0, index < loud.count {
                                        let tall = max(2, min(1, loud[index] / 45) * (thin - 4))
                                        wave.addRect(CGRect(x: px, y: solid.midY - tall / 2, width: 2, height: tall))
                                    }
                                    px += 3
                                }
                                context.fill(wave, with: .color(.white.opacity(0.9)))
                            }
                            context.stroke(shape, with: .color(chosen ? .white : Track.sound.color), lineWidth: chosen ? 1.5 : 1)
                        }
                    }
                }
            }

            if let move, move.flight == mark.flight {
                // A flight that is being carried is dimmed where it was.
                context.fill(Path(roundedRect: box, cornerRadius: 5), with: .color(.black.opacity(0.55)))
            }
            if mark == current, move == nil {
                // The outline, and a handle at each end to drag.
                context.stroke(Path(roundedRect: box.insetBy(dx: 1, dy: 1), cornerRadius: 5), with: .color(.yellow), lineWidth: 2)
                for (edge, isStart) in [(box.minX, true), (box.maxX, false)] {
                    let held = trim.map { $0.start == isStart } ?? false
                    let handle = CGRect(x: isStart ? edge : edge - 13, y: ruler, width: 13, height: tall)
                    context.fill(Path(roundedRect: handle, cornerRadius: 5), with: .color(held ? .white : .yellow))
                    context.fill(Path(roundedRect: CGRect(x: handle.midX - 1.5, y: handle.midY - 9, width: 3, height: 18), cornerRadius: 1.5), with: .color(.black.opacity(0.65)))
                }
                // An end that is off the side of the screen gets a tab there: tap it to go to that end.
                if trim == nil {
                    for (off, isStart) in [(box.minX < 0, true), (box.maxX > size.width, false)] where off {
                        let tab = CGRect(x: isStart ? 0 : size.width - 20, y: ruler + 8, width: 20, height: tall - 16)
                        context.fill(Path(roundedRect: tab, cornerRadius: 6), with: .color(.yellow))
                        context.draw(Text(Image(systemName: isStart ? "chevron.left.to.line" : "chevron.right.to.line")).font(.system(size: 11, weight: .bold)).foregroundStyle(.black),
                                     at: CGPoint(x: tab.midX, y: tab.midY))
                    }
                }
                if let trim {
                    // How long the piece is now, over the edge being dragged.
                    let edge = trim.start ? box.minX : box.maxX
                    let label = Text(clock(b - a)).font(.caption2.bold().monospacedDigit()).foregroundStyle(.black)
                    let at = CGPoint(x: min(max(edge, 26), size.width - 26), y: ruler / 2)
                    context.fill(Path(roundedRect: CGRect(x: at.x - 24, y: 0, width: 48, height: ruler), cornerRadius: 5), with: .color(.yellow))
                    context.draw(label, at: at)
                }
            }
        }

        // The user's own sound, on its own track: it belongs to the finished video, not to any one flight.
        if let music = session.music, let row = rows.firstIndex(of: .music) {
            let later = slide.map { $0.track == .music ? $0.later : 0 } ?? 0
            let chosen = selected == .music
            let loud = waves.levels["music:" + music.file]
            var shifted = music
            shifted.at = max(0, music.at + later)
            for part in shifted.plays(over: built.seconds) {
                let solid = CGRect(x: x(part.at) + 1, y: rowY(row), width: max(2, part.length * perSecond - 2), height: thin)
                guard solid.maxX > 0, solid.minX < size.width else { continue }
                let shape = Path(roundedRect: solid, cornerRadius: 4)
                context.fill(shape, with: .color(Track.music.color.opacity(chosen ? 0.55 : 0.4)))
                if let loud {
                    var wave = Path()
                    var px = max(solid.minX, 0)
                    while px < min(solid.maxX, size.width) {
                        let index = Int((part.from + (px - solid.minX) / perSecond) * Double(Waves.rate))
                        if index >= 0, index < loud.count {
                            let tall = max(2, min(1, loud[index] / 45) * (thin - 4))
                            wave.addRect(CGRect(x: px, y: solid.midY - tall / 2, width: 2, height: tall))
                        }
                        px += 3
                    }
                    context.fill(wave, with: .color(.white.opacity(0.9)))
                }
                context.stroke(shape, with: .color(later != 0 || chosen ? .white : Track.music.color), lineWidth: chosen ? 1.5 : 1)
            }
        }

        // Where a flight that is being carried would land.
        if let move {
            let at = x(move.at)
            context.fill(Path(roundedRect: CGRect(x: at - 2.5, y: ruler - 2, width: 5, height: tall + 4), cornerRadius: 2.5), with: .color(.white))
            let label = context.resolve(Text("Move here").font(.caption2.bold()).foregroundStyle(.black))
            let wide = label.measure(in: size).width + 12
            let pill = CGRect(x: min(max(at - wide / 2, 2), size.width - wide - 2), y: 0, width: wide, height: ruler - 1)
            context.fill(Path(roundedRect: pill, cornerRadius: 5), with: .color(.white))
            context.draw(label, at: CGPoint(x: pill.midX, y: pill.midY))
        }

        // How far a track has been slid, over it.
        if let slide, let row = rows.firstIndex(of: slide.track) {
            let words = abs(slide.later) < 0.05 ? "Slide to line up" : String(format: "%.1f s %@", abs(slide.later), slide.later < 0 ? "earlier" : "later")
            let label = context.resolve(Text(words).font(.caption2.bold().monospacedDigit()).foregroundStyle(.black))
            let wide = label.measure(in: size).width + 12
            let box = CGRect(x: size.width / 2 - wide / 2, y: rowY(row) - 1, width: wide, height: thin + 2)
            context.fill(Path(roundedRect: box, cornerRadius: 5), with: .color(.white))
            context.draw(label, at: CGPoint(x: box.midX, y: box.midY))
        }

        // The tracks' names stay at the left edge while the timeline moves under them.
        for (row, track) in rows.enumerated() {
            let chosen = selected == track
            let name = context.resolve(Text(track.name).font(.system(size: 10, weight: .semibold)).foregroundStyle(chosen ? .black : .white))
            let wide = name.measure(in: size).width
            context.fill(Path(roundedRect: CGRect(x: 4, y: rowY(row) + 1, width: wide + 10, height: thin - 2), cornerRadius: 4), with: .color(chosen ? .white : .black.opacity(0.6)))
            context.draw(name, at: CGPoint(x: 9, y: rowY(row) + thin / 2), anchor: .leading)
        }
    }

    // MARK: Moving and trimming

    /// What a finger that came down at `point` takes hold of: an end of the outlined piece, one of the
    /// thin tracks (if it then stays still a moment), or the timeline itself.
    private func pick(_ point: CGPoint, width: Double) -> Mode {
        let now = playhead.time
        guard let built = model.built else { return .scrub(from: now) }
        if let mark = built.mark(at: now), point.y >= ruler - 4, point.y <= ruler + tall + 4 {
            let left = width / 2 + (mark.at - now) * perSecond, right = left + mark.length * perSecond
            let (toLeft, toRight) = (abs(point.x - left), abs(point.x - right))
            if min(toLeft, toRight) <= grab { return .trim(mark, start: toLeft <= toRight) }
        }
        let first = ruler + tall + gap / 2
        if point.y >= first, !tracks.isEmpty {
            let row = min(tracks.count - 1, Int((point.y - first) / (thin + gap)))
            // The sound belongs to its camera and cannot be slid on its own: a drag there moves the timeline.
            if tracks[row] == .sound { return .scrub(from: now) }
            // The user's own sound slides along the whole video, whichever flight is under the finger.
            if tracks[row] == .music { return selected == .music ? .sliding(.music, flight: "") : .holding(.track(.music, flight: ""), from: now) }
            if let under = built.mark(at: now + (point.x - width / 2) / perSecond), !under.outro {
                // An end of the selected track's recording, on the piece under the line, is taken hold of to trim it.
                if selected == tracks[row], let mark = built.mark(at: now), !mark.outro,
                   let flight = model.session.flights.first(where: { $0.clip == mark.flight }),
                   let bar = model.session.overlays(flight, from: mark.start, to: mark.start + mark.length).first(where: { Track($0.kind) == tracks[row] }),
                   let shown = bar.shown {
                    let at = { (time: Double) in width / 2 + (mark.at - now + time - mark.start) * perSecond }
                    let (toStart, toEnd) = (abs(point.x - at(shown.0)), abs(point.x - at(shown.1)))
                    if min(toStart, toEnd) <= 20 {
                        let start = toStart <= toEnd
                        let grip = BarTrim(kind: bar.kind, recording: bar.recording, flight: mark.flight, start: start, time: start ? shown.0 : shown.1)
                        return start ? .trimBar(grip, from: shown.0, low: bar.whole.0, high: bar.kept.1 - 0.5)
                                     : .trimBar(grip, from: shown.1, low: bar.kept.0 + 0.5, high: bar.whole.1)
                    }
                }
                // A track that was tapped to select it moves at once; otherwise it must be held first.
                return selected == tracks[row] ? .sliding(tracks[row], flight: under.flight) : .holding(.track(tracks[row], flight: under.flight), from: now)
            }
        } else if point.y >= ruler, point.y <= ruler + tall, let under = built.mark(at: now + (point.x - width / 2) / perSecond) {
            return .holding(.piece(under.flight), from: now)
        }
        return .scrub(from: now)
    }

    /// Each flight's stretch of the finished video, in order, with the places a carried flight could land:
    /// in front of each flight, or at the very end.
    private func landing(for flight: String, at time: Double) -> Move? {
        guard let built = model.built else { return nil }
        var starts: [(flight: String, at: Double)] = []
        for mark in built.marks where starts.last?.flight != mark.flight { starts.append((mark.flight, mark.at)) }
        let places = starts.map { (before: Optional($0.flight), at: $0.at) } + [(before: nil, at: built.seconds)]
        guard let nearest = places.min(by: { abs($0.at - time) < abs($1.at - time) }) else { return nil }
        return Move(flight: flight, before: nearest.before, at: nearest.at)
    }

    /// Where the edge being dragged is now, on the flight's clock: where the finger has pulled it, plus how
    /// far the timeline has rolled under the finger, kept within what the edge may do.
    private func edge(_ mark: Mark, start: Bool) -> Double? {
        guard let range = model.session.edgeRange(mark.flight, piece: mark.start, start: start, in: mark.outro ? .talk : .flight) else { return nil }
        let wanted = (start ? mark.start : mark.start + mark.length) + pulled / perSecond + rolled
        return min(max(wanted, range.lowerBound), range.upperBound)
    }

    private func follow(_ mark: Mark, start: Bool) {
        guard let time = edge(mark, start: start) else { return }
        trim = Trim(mark: mark, start: start, time: time)
        // Show the picture at the edge while it is inside what the video holds now.
        if time >= mark.start, time <= mark.start + mark.length { model.peek(at: mark.at + time - mark.start) }
    }

    /// Roll the timeline while the finger holds an end near the side of the screen, so a long piece can be
    /// trimmed in one go without letting go.
    private func roll(width: Double, then update: @escaping () -> Void) {
        guard roller == nil else { return }
        roller = Task {
            while !Task.isCancelled, mode != nil {
                let way = finger.x < 44 ? -1.0 : finger.x > width - 44 ? 1.0 : 0
                if way != 0, let length = model.built?.seconds {
                    let next = min(max(0, playhead.time + way * 280 / perSecond / 30), length)
                    rolled += next - playhead.time
                    playhead.time = next
                    update()
                }
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
    }

    private func buzz() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    private func drag(width: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if mode == nil {
                    model.player.pause()
                    (mode, moved, rolled, pulled) = (pick(value.startLocation, width: width), false, 0, 0)
                    if case .sliding(let track, let flight) = mode { slide = Slide(track: track, flight: flight, later: 0) }
                    if case .holding(let hold, _) = mode {
                        // Still there in a moment, and not moved: it has taken hold of the track or the flight.
                        Task {
                            try? await Task.sleep(nanoseconds: 280_000_000)
                            guard case .holding = mode, !moved else { return }
                            switch hold {
                            case .track(let track, let flight):
                                mode = .sliding(track, flight: flight)
                                slide = Slide(track: track, flight: flight, later: 0)
                            case .piece(let flight):
                                mode = .moving(flight)
                                model.peek(at: playhead.time) // the timeline holds still while the flight is carried
                                move = landing(for: flight, at: playhead.time + (finger.x - width / 2) / perSecond)
                            }
                            buzz()
                        }
                    }
                }
                (finger, pulled) = (value.location, value.translation.width)
                if abs(pulled) > 3 { moved = true }
                switch mode {
                case .scrub(let from):
                    if moved { model.scrub(to: from - pulled / perSecond, exact: false) }
                case .holding(_, let from):
                    if moved { mode = .scrub(from: from) }
                case .trimBar(var grip, let from, let low, let high):
                    guard moved, low <= high else { break }
                    grip.time = min(max(from + pulled / perSecond, low), high)
                    barTrim = grip
                case .moving(let flight):
                    let carry = { move = landing(for: flight, at: playhead.time + (finger.x - width / 2) / perSecond) }
                    carry()
                    if finger.x < 44 || finger.x > width - 44 { roll(width: width, then: carry) }
                case .sliding(let track, let flight):
                    slide = Slide(track: track, flight: flight, later: pulled / perSecond)
                case .trim(let mark, let start):
                    guard moved else { break }
                    follow(mark, start: start)
                    if finger.x < 44 || finger.x > width - 44 { roll(width: width) { follow(mark, start: start) } }
                case nil: break
                }
            }
            .onEnded { value in
                roller?.cancel(); roller = nil
                switch mode {
                case .scrub(let from) where moved:
                    model.scrub(to: from - value.translation.width / perSecond, exact: true)
                case .scrub, .holding:
                    tapped(value.location, width: width)
                case .sliding(let track, let flight):
                    if let slide, abs(slide.later) >= 0.03 {
                        model.edit { session in
                            if track == .music { let at = max(0, (session.music?.at ?? 0) + slide.later); session.music?.at = at }
                            else if case .camera(let source) = track { session.nudge(source, later: slide.later, together: false) }
                            else { session.nudge(osdOf: flight, later: slide.later) }
                        }
                    }
                case .trimBar:
                    if let barTrim {
                        model.edit { _ = $0.trimOverlay(barTrim.kind, recording: barTrim.recording, flight: barTrim.flight, start: barTrim.start, to: barTrim.time) }
                    }
                case .moving(let flight):
                    model.peek(at: nil)
                    if let move { model.edit { $0.moveFlight(flight, before: move.before) } }
                case .trim(let mark, let start):
                    if let trim { model.moveEdge(mark, start: start, to: trim.time) } else { model.peek(at: nil) }
                case nil: break
                }
                (mode, moved, trim, slide, move, barTrim, rolled, pulled) = (nil, false, nil, nil, nil, nil, 0, 0)
            }
    }

    /// A tap: on a tab at the side, go to that end of the outlined piece; anywhere else, go to that moment.
    private func tapped(_ point: CGPoint, width: Double) {
        let now = playhead.time
        // A tap on one of the thin tracks selects it, so it can be dragged; a tap on it again lets it go.
        let first = ruler + tall + gap / 2
        if point.y >= first, !tracks.isEmpty {
            let track = tracks[min(tracks.count - 1, Int((point.y - first) / (thin + gap)))]
            selected = selected == track ? nil : track
            return
        }
        selected = nil
        if let mark = model.built?.mark(at: now), point.y >= ruler, point.y <= ruler + tall {
            let left = width / 2 + (mark.at - now) * perSecond, right = left + mark.length * perSecond
            if left < 0, point.x <= 30 { model.scrub(to: mark.at, exact: true); return }
            if right > width, point.x >= width - 30 { model.scrub(to: mark.at + mark.length - 0.05, exact: true); return }
        }
        model.scrub(to: now + (point.x - width / 2) / perSecond, exact: true)
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if pinchFrom == nil { pinchFrom = perSecond }
                perSecond = min(160, max(3, (pinchFrom ?? 30) * value.magnification))
            }
            .onEnded { _ in pinchFrom = nil }
    }

    // MARK: Buttons

    private var controls: some View {
        HStack {
            Text("\(clock(playhead.time)) / \(clock(model.built?.seconds ?? 0))").font(.footnote.monospacedDigit()).foregroundStyle(.gray)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { model.togglePlay() } label: { Image(systemName: playhead.playing ? "pause.fill" : "play.fill").font(.title2).frame(width: 44, height: 30) }
                .disabled(model.built == nil)
            HStack(spacing: 18) {
                Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(!model.canUndo)
                Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }.disabled(!model.canRedo)
            }
            .font(.title3)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 14)
    }

    private var tools: some View {
        VStack(spacing: 4) {
            HStack(spacing: 0) {
                tool("Split", "scissors") { act(.split) }
                tool("Trim start", "arrow.right.to.line") { act(.trimStart) }
                tool("Trim end", "arrow.left.to.line") { act(.trimEnd) }
                if let picture = selected?.picture {
                    let hidden = model.here.flatMap { here in model.session.flights.first { $0.clip == here.flight }?.hides(picture, at: here.time) } ?? false
                    tool(hidden ? "Show" : "Hide", hidden ? "eye" : "eye.slash") { model.hide(picture) }
                } else {
                    tool("Delete", "trash") { act(.delete) }
                }
            }
            .disabled(model.built == nil)
            Text(model.hint ?? (selected.map { $0 == .music ? "Drag your sound to move it. Trim start and Trim end cut it at the line." : $0 == .sound ? "The buttons now cut the sound at the line. Tap the Sound track again when done." : "Drag the \($0.name) track to move it, or its white ends to trim it. Split and Hide leave out a part." } ?? "Drag the yellow ends to trim. Hold a flight to move it. Tap a coloured track to select it."))
                .font(.caption2).foregroundStyle(model.hint == nil ? .gray : .yellow).lineLimit(1).minimumScaleFactor(0.7).padding(.horizontal, 10)
        }
    }

    /// The buttons work on whichever track is selected: the sound, the goggle display or a camera; with
    /// none selected, on the flight (or the talking) under the line.
    private func act(_ kind: EditorModel.CutKind) {
        switch selected {
        case nil: model.cut(kind)
        case .sound: model.cut(kind, in: .sound)
        case .music:
            guard var music = model.session.music else { return }
            let line = playhead.time
            switch kind {
            case .trimStart:
                // Start it at the line, from the moment of the file that was playing there.
                guard line > music.at + 0.2 else { model.say("Move the line further into your sound first."); return }
                let cut = line - music.at
                (music.skip, music.at) = ((music.skip + cut).truncatingRemainder(dividingBy: max(1, music.duration)), line)
                if let length = music.length { music.length = max(0.5, length - cut) }
            case .trimEnd:
                guard line > music.at + 0.5 else { model.say("Move the line further into your sound first."); return }
                music.length = line - music.at
            case .delete:
                model.removeMusic(); selected = nil; return
            case .split:
                model.say("Your sound cannot be split. Trim it at the line, or slide it."); return
            }
            model.edit { $0.music = music }
        case .goggles, .camera:
            if kind == .split, let picture = selected?.picture { model.cut(.split, in: .picture(picture)); return }
            guard kind == .trimStart || kind == .trimEnd, let track = selected, let built = model.built,
                  let mark = built.mark(at: playhead.time), !mark.outro,
                  let flight = model.session.flights.first(where: { $0.clip == mark.flight }),
                  let bar = model.session.overlays(flight, from: mark.start, to: mark.start + mark.length).first(where: { Track($0.kind) == track }) else {
                model.say("It has no picture at this moment.")
                return
            }
            let time = mark.start + min(max(0, playhead.time - mark.at), mark.length)
            model.edit { _ = $0.trimOverlay(bar.kind, recording: bar.recording, flight: mark.flight, start: kind == .trimStart, to: time) }
        }
    }

    private func tool(_ name: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) { Image(systemName: icon).font(.body); Text(name).font(.caption2) }.frame(maxWidth: .infinity, minHeight: 38)
        }
    }
}
