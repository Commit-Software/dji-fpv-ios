import CoreGraphics
import Foundation

public enum Kind: String, Codable, Sendable { case flight, goggles, action4, osmo360, unknown }

/// A camera that films the pilot, in order of whose clock is trusted.
public enum Source: String, Codable, CaseIterable, Sendable, Identifiable {
    case action4, osmo360
    public var id: String { rawValue }
    public var name: String { self == .action4 ? "Action 4" : "Osmo 360" }
}

public enum Corner: String, Codable, CaseIterable, Sendable, Identifiable {
    case tl, tr, bl, br
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .tl: "Top left"
        case .tr: "Top right"
        case .bl: "Bottom left"
        case .br: "Bottom right"
        }
    }
}

public enum Layout: String, Codable, CaseIterable, Sendable, Identifiable {
    case corners, column, pilot, custom
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .corners: "Corners"
        case .column: "Side column"
        case .pilot: "You in front"
        case .custom: "Custom"
        }
    }
}

/// One recording. It is used where it lies: `root` is the picked folder it is in and `rel` its path inside.
public struct Clip: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(root)/\(rel)" }
    public var root: Int
    public var rel: String
    public var kind: Kind
    public var duration: Double
    public var width: Int
    public var height: Int
    public var fps: Double
    public var created: Date?
    public var hasAudio: Bool
    /// The camera's own small copy of the recording (.LRF), if it is there: quicker to preview.
    public var proxy: String?
    /// For an Osmo 360 recording, what it says about its colour and its lenses.
    public var color: ColorMode?
    public var rig: Rig?

    public var name: String { (rel as NSString).lastPathComponent }
    public var aspect: Double { height > 0 ? Double(width) / Double(height) : 16 / 9 }
    public var source: Source? { kind == .action4 ? .action4 : kind == .osmo360 ? .osmo360 : nil }
    public var epoch: Double? { created?.timeIntervalSince1970 }
}

public struct Osd: Codable, Hashable, Sendable {
    public var clip: String
    /// Seconds to add to a time in the flight to get the same moment on the goggle recording.
    public var offset: Double
    public var autoOffset: Double
    public var score: Double
    public var corner: Corner = .tr
    public var size: Double = 0.4
    public var enabled = true
    /// Seconds of the goggle recording left out at its start and at its end, when it has been trimmed.
    public var skip: Double?
    public var drop: Double?
}

/// The pilot talking after a flight. Times are on the flight clip's clock, past its end.
public struct Outro: Codable, Hashable, Sendable {
    public var start: Double
    public var end: Double
    public var enabled: Bool
    public var source: Source
    public var auto: Bool
    /// Stretches cut out of the talking, when it has been split and a part removed.
    public var cuts: [Cut]?
    public init(start: Double, end: Double, enabled: Bool, source: Source, auto: Bool) {
        (self.start, self.end, self.enabled, self.source, self.auto) = (start, end, enabled, source, auto)
    }

    /// The stretches that are used, on the flight clip's clock.
    public var pieces: [(Double, Double)] { stretches(from: start, to: end, without: cuts ?? []) }
}

/// What is left of a stretch of time once some cuts are taken out, in order. A cut of no length leaves
/// nothing out but still divides the stretch in two there.
func stretches(from start: Double, to end: Double, without cuts: [Cut]) -> [(Double, Double)] {
    var out: [(Double, Double)] = []
    var at = start
    for cut in cuts.sorted(by: { $0.start < $1.start }) where cut.end >= at && cut.start <= end {
        if cut.start > at { out.append((at, cut.start)) }
        at = max(at, cut.end)
    }
    if end > at { out.append((at, end)) }
    return out
}

/// Moments this close count as the same: the line is placed on the player's clock, which counts in 600ths of a second.
let sameMoment = 0.001

/// Whether a moment is in the stretch from `start` to `end`: the moment it starts is in it, and the moment it ends is
/// in what follows. So it takes in from a thousandth of a second before its start to a thousandth before its end.
func within(_ time: Double, from start: Double, to end: Double) -> Bool { time >= start - sameMoment && time < end - sameMoment }

public struct Cut: Codable, Hashable, Sendable {
    public var start: Double
    public var end: Double
}

/// A stretch where one picture is left out, on the flight clip's clock. One of no length leaves nothing out
/// but divides the picture's track in two there.
public struct Hide: Codable, Hashable, Sendable {
    public var picture: Overlay
    public var start: Double
    public var end: Double
}

public struct Flight: Codable, Identifiable, Hashable, Sendable {
    public var id: String { clip }
    public var clip: String
    public var start: Double
    public var end: Double
    public var keep: Bool
    public var note = ""
    public var osd: Osd?
    public var cuts: [Cut] = []
    public var outro: Outro?
    /// Stretches of the flight, on its clip's clock, where the sound is left out.
    public var silent: [Cut]?
    /// Stretches of the flight, on its clip's clock, where the goggle display or a camera is left out.
    public var hidden: [Hide]?

    /// Where the sound is on, within a stretch of the flight.
    public func audible(from a: Double, to b: Double) -> [(Double, Double)] {
        stretches(from: a, to: b, without: silent ?? []).filter { $0.1 - $0.0 > 0.02 }
    }

    /// Whether a picture is left out at a moment of the flight. It is then shown as if it were not recording.
    public func hides(_ picture: Overlay, at time: Double) -> Bool {
        hidden?.contains { $0.picture == picture && within(time, from: $0.start, to: $0.end) } ?? false
    }

    /// The stretches that are used, in seconds of the flight clip.
    public var pieces: [(Double, Double)] {
        var out: [(Double, Double)] = []
        var at = start
        for cut in cuts.sorted(by: { $0.start < $1.start }) where cut.end > at && cut.start < end {
            if cut.start > at { out.append((at, cut.start)) }
            at = max(at, cut.end)
        }
        if end > at { out.append((at, end)) }
        return out
    }
    public var seconds: Double {
        guard keep else { return 0 }
        return pieces.reduce(0) { $0 + $1.1 - $1.0 } + (outro.map { $0.enabled ? $0.pieces.reduce(0) { $0 + $1.1 - $1.0 } : 0 } ?? 0)
    }
}

/// One recording of the pilot and when it began on the flight's clock (epoch seconds), before any shift.
public struct Shot: Codable, Hashable, Sendable {
    public var clip: String
    public var source: Source
    public var begin: Double
    public var sync = "clock"
    /// Seconds of the recording whose picture is left out at its start and at its end, when it has been trimmed.
    public var skip: Double?
    public var drop: Double?
}

/// Where the Osmo 360's picture looks at one moment of one recording.
public struct KeyFrame: Codable, Hashable, Sendable, Identifiable {
    public var id: String { "\(clip)@\(t)" }
    public var clip: String
    public var t: Double
    public var yaw: Double
    public var pitch: Double
    public var fov: Double
    public init(clip: String, t: Double, yaw: Double, pitch: Double, fov: Double) {
        (self.clip, self.t, self.yaw, self.pitch, self.fov) = (clip, t, yaw, pitch, fov)
    }
}

public struct CameraView: Codable, Hashable, Sendable {
    public var corner: Corner
    public var size = 0.3
    public var enabled = true
    /// Seconds this camera is moved on top of the shift all cameras share.
    public var shift = 0.0
    public var aspect = 4.0 / 3.0
    public var frames: [KeyFrame] = []
}

extension CameraView {
    private enum Keys: String, CodingKey { case corner, size, enabled, lens, shift, aspect, frames }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        corner = try c.decode(Corner.self, forKey: .corner)
        size = try c.decodeIfPresent(Double.self, forKey: .size) ?? 0.3
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        shift = try c.decodeIfPresent(Double.self, forKey: .shift) ?? 0
        aspect = try c.decodeIfPresent(Double.self, forKey: .aspect) ?? 4.0 / 3.0
        frames = try c.decodeIfPresent([KeyFrame].self, forKey: .frames) ?? []
        // Saved when the Osmo 360 showed one lens at a time and looked from it. The back lens (0) looks
        // the other way from the front one, which is where the body's framing now starts.
        if try c.decodeIfPresent(Int.self, forKey: .lens) == 0 {
            frames = frames.map { var f = $0; f.yaw = wrapped(f.yaw + 180); return f }
        }
    }
}

public struct Pilot: Codable, Hashable, Sendable {
    /// Seconds added to every camera recording's begin to place it on the flight's clock.
    public var shift: Double
    public var autoShift: Double
    public var slack: Double
    /// How the shift was found: "clock", "fit" (an estimate) or "takeoff" (heard).
    public var placed: String
    public var shots: [Shot]
    public var views: [String: CameraView]

    public var sources: [Source] { Source.allCases.filter { s in shots.contains { $0.source == s } } }
    public func view(_ source: Source) -> CameraView? { views[source.rawValue] }
    /// When `shot` began on the flight's clock, with every shift applied.
    public func begin(_ shot: Shot) -> Double { shot.begin + shift + (view(shot.source)?.shift ?? 0) }
}

public struct Session: Codable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var created: Date
    public var clips: [Clip]
    public var flights: [Flight]
    public var pilot: Pilot?
    public var layout: Layout = .corners
    /// Where each picture goes in the custom layout, on a wide frame.
    public var custom: [Placed]?
    /// True while the edit is as it was opened, before the automatic trim and line-up has been run:
    /// every flight whole, the other pictures placed by their clocks alone.
    public var quick: Bool?
    /// A sound file of the user's own, played under the video.
    public var music: Music?
    /// How loud the recordings' own sound is, from 0 to 1. Not set means full.
    public var soundVolume: Double?
    /// The picked folders, in the order `Clip.root` counts them. Set when the session is opened.
    public var roots: [URL] = []

    enum CodingKeys: String, CodingKey { case id, name, created, clips, flights, pilot, layout, custom, quick, music, soundVolume }

    public func clip(_ id: String) -> Clip? { clips.first { $0.id == id } }
    public func url(_ clip: Clip) -> URL { roots[clip.root].appendingPathComponent(clip.rel) }
    public func proxyURL(_ clip: Clip) -> URL? { clip.proxy.map { roots[clip.root].appendingPathComponent($0) } }
    public var seconds: Double { flights.reduce(0) { $0 + $1.seconds } }
    public var widescreen: Bool { layout != .corners }
}

public func clock(_ seconds: Double) -> String {
    let s = Int(max(0, seconds).rounded())
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// A sound file added to the video: music, or anything else to hear under it. The file is kept in the
/// app's own Music folder, so the edit still has it when the place it came from is gone.
public struct Music: Codable, Hashable, Sendable {
    /// The file's name in the Music folder.
    public var file: String
    /// What to call it on screen.
    public var name: String
    /// How long the file is.
    public var duration: Double
    /// Where in the finished video it starts.
    public var at: Double = 0
    /// How far into the file it starts.
    public var skip: Double = 0
    /// How long it plays for; not set means to the end of the video.
    public var length: Double?
    public var volume: Double = 0.6
    /// Start again from the beginning when the file runs out before the video does.
    public var loop: Bool = true

    public init(file: String, name: String, duration: Double) {
        (self.file, self.name, self.duration) = (file, name, duration)
    }

    /// The stretches of the finished video it plays over, with where in the file each starts.
    public func plays(over total: Double) -> [(at: Double, from: Double, length: Double)] {
        let end = min(total, length.map { at + $0 } ?? total)
        var out: [(at: Double, from: Double, length: Double)] = []
        var (cursor, from) = (max(0, at), min(max(0, skip), duration))
        while end - cursor > 0.05, duration - from > 0.05 {
            let run = min(duration - from, end - cursor)
            out.append((cursor, from, run))
            cursor += run
            guard loop else { break }
            from = 0
        }
        return out
    }
}

/// Where the app keeps things the engine needs to find again. Set once when the app starts.
public enum Places {
    /// The folder holding sound files added to videos.
    nonisolated(unsafe) public static var music: URL?
}

extension Session {
    /// The added sound file, if there is one and it is still there.
    public var musicURL: URL? {
        guard let music, let folder = Places.music else { return nil }
        let url = folder.appendingPathComponent(music.file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
