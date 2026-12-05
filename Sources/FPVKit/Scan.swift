import AVFoundation
import CoreGraphics
import Foundation

private let videoSuffixes: Set<String> = ["mp4", "mov", "osv"]
private let flightName = try! NSRegularExpression(pattern: #"^DJI_\d{14}_\d{4}_D\.MP4$"#, options: .caseInsensitive)
private let goggleName = try! NSRegularExpression(pattern: #"^DJI_\d{4}\.MOV$"#, options: .caseInsensitive)

/// What a recording is, from what its camera wrote in it. A pure function, so it can be tested.
public func classify(name: String, encoder: String, hasVideo: Bool, hasAudio: Bool) -> Kind {
    let made = encoder.lowercased()
    if !hasVideo { return .unknown }
    if name.lowercased().hasSuffix(".osv") || made.contains("osmo 360") { return .osmo360 }
    if made.contains("action") { return .action4 }
    if made.contains("o4") || made.contains("avata") || made.contains("o3") { return .flight }
    if !hasAudio, goggleName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil { return .goggles }
    if hasAudio { return .action4 }
    return flightName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil ? .flight : .unknown
}

func probe(_ url: URL, root: Int, rel: String, proxy: String?) async -> Clip? {
    let source = asset(url)
    guard let duration = try? await source.load(.duration).seconds, duration.isFinite,
          let tracks = try? await source.load(.tracks) else { return nil }
    let video = tracks.first { $0.mediaType == .video }
    var size = CGSize.zero, fps = 0.0
    if let video, let loaded = try? await video.load(.naturalSize, .nominalFrameRate) {
        (size, fps) = (loaded.0, Double(loaded.1))
    }
    var encoder = ""
    for item in (try? await source.load(.metadata)) ?? [] where item.identifier == .iTunesMetadataEncodingTool {
        encoder = (try? await item.load(.stringValue)) ?? ""
    }
    let created = try? await source.load(.creationDate)?.load(.dateValue)
    let hasAudio = tracks.contains { $0.mediaType == .audio }
    var clip = Clip(root: root, rel: rel, kind: classify(name: url.lastPathComponent, encoder: encoder, hasVideo: video != nil, hasAudio: hasAudio),
                    duration: duration, width: Int(size.width), height: Int(size.height), fps: fps, created: created,
                    hasAudio: hasAudio, proxy: proxy)
    if clip.kind == .osmo360, let meta = readOsmo(url) { (clip.color, clip.rig) = (meta.color, meta.rig) }
    return clip
}

/// The local day a recording was made, as YYYY-MM-DD.
public func day(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f.string(from: date)
}

/// Every recording under the picked folders, in time order. Nothing is copied.
public func scan(_ roots: [URL], progress: @escaping @Sendable (String) -> Void = { _ in }) async -> [Clip] {
    var clips: [Clip] = []
    for (index, root) in roots.enumerated() {
        let base = root.standardizedFileURL.path
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
        var files: [String: URL] = [:] // by path inside the root
        while let url = walker.nextObject() as? URL {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base) else { continue }
            files[String(path.dropFirst(base.count).drop { $0 == "/" })] = url
        }
        for rel in files.keys.sorted() {
            guard let url = files[rel], videoSuffixes.contains(url.pathExtension.lowercased()) else { continue }
            let stem = (rel as NSString).deletingPathExtension
            let proxy = [stem + ".LRF", stem + ".lrf"].first { files[$0] != nil }
            progress("Reading \(url.lastPathComponent)")
            if let clip = await probe(url, root: index, rel: rel, proxy: proxy) { clips.append(clip) }
        }
    }
    return unique(clips.sorted { ($0.created ?? .distantFuture, $0.name) < ($1.created ?? .distantFuture, $1.name) })
}

/// The same recording found twice (copied to the phone under two device names, say) counts once:
/// two files are taken to be one recording when name, kind, length and picture size all agree.
func unique(_ clips: [Clip]) -> [Clip] {
    var seen: Set<String> = []
    return clips.filter { seen.insert(sameRecording($0)).inserted }
}

func sameRecording(_ clip: Clip) -> String {
    "\(clip.name.lowercased())|\(clip.kind.rawValue)|\(Int((clip.duration * 10).rounded()))|\(clip.width)x\(clip.height)"
}

/// The days that have flights among `clips`, newest first, with how many flights each has.
public func flightDays(_ clips: [Clip]) -> [(String, Int)] {
    var counts: [String: Int] = [:]
    for clip in clips where clip.kind == .flight && clip.duration >= Tune.minClip {
        if let made = clip.created { counts[day(made), default: 0] += 1 }
    }
    return counts.sorted { $0.key > $1.key }
}

/// Match each flight to the goggle recording that started at the same moment.
public func pairGoggles(_ clips: [Clip]) -> [String: Clip] {
    var used: Set<String> = [], pairs: [String: Clip] = [:]
    for clip in clips where clip.kind == .flight {
        guard let made = clip.epoch else { continue }
        var best: Clip?, bestDiff = Tune.pairMaxStartDiff
        for g in clips where g.kind == .goggles && !used.contains(g.id) {
            guard let other = g.epoch else { continue }
            let diff = abs(other - made)
            if diff <= bestDiff, abs(g.duration - clip.duration) <= Tune.pairMaxDurationDiff { (best, bestDiff) = (g, diff) }
        }
        if let best {
            used.insert(best.id)
            pairs[clip.id] = best
        }
    }
    return pairs
}

/// The part of a goggle recording that shows the flight's picture, as fractions of it: the
/// goggles record a 16:9 screen with a 4:3 feed in the middle and the OSD read-outs in the bars.
public func pictureCrop(goggles: Clip, flight: Clip) -> CGRect {
    guard goggles.aspect > flight.aspect + 0.01 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
    let w = flight.aspect / goggles.aspect
    return CGRect(x: (1 - w) / 2, y: 0, width: w, height: 1)
}

/// Scan the picked folders and make every automatic decision for one day's flying: which
/// flights to keep, where each starts and ends, where the goggle display and the cameras on the
/// pilot sit in time, and where the pilot may be talking afterwards.
///
/// With `quick`, nothing is analysed: every flight is used whole and the other pictures are placed by
/// their clocks, so the edit opens at once. The full work can be done later from the editor.
public func makeSession(roots: [URL], scanned: [Clip]? = nil, day wanted: String? = nil, quick: Bool = false,
                        log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Session {
    var clips: [Clip]
    if let scanned { clips = scanned } else { clips = await scan(roots, progress: log) }
    let days = flightDays(clips)
    guard let chosen = wanted ?? days.first?.0 else { throw FPVError("No flight recordings were found in what you picked.") }
    // A camera on the pilot may have its clock on another day near midnight, so those are kept a day either side.
    let noon = clips.first { $0.kind == .flight && $0.created.map(day) == chosen }?.created ?? Date()
    clips = clips.filter { clip in
        guard let made = clip.created else { return false }
        return clip.source != nil ? abs(made.timeIntervalSince(noon)) < 18 * 3600 : day(made) == chosen
    }
    var session = Session(id: chosen, name: chosen, created: Date(), clips: clips, flights: [], pilot: nil)
    session.roots = roots
    session.quick = quick ? true : nil
    let pairs = pairGoggles(clips)

    for clip in clips where clip.kind == .flight {
        var flight = Flight(clip: clip.id, start: 0, end: clip.duration, keep: false)
        defer { session.flights.append(flight) }
        if clip.duration < Tune.minClip {
            flight.note = "too short"
            continue
        }
        if quick {
            flight.keep = true
            if let goggles = pairs[clip.id] { flight.osd = Osd(clip: goggles.id, offset: 0, autoOffset: 0, score: 0) }
            continue
        }
        log("Looking for the flying in \(clip.name)")
        let motion = try await motionSamples(session.url(clip))
        guard let span = activeRange(motion, duration: clip.duration), span.1 - span.0 >= Tune.minClip else {
            flight.note = "no flying found"
            continue
        }
        (flight.start, flight.end, flight.keep) = (span.0, span.1, true)
        if let goggles = pairs[clip.id] {
            log("Lining up the goggle display for \(clip.name)")
            let crop = pictureCrop(goggles: goggles, flight: clip)
            var (offset, score) = try await syncOffset(flight: session.url(clip), other: session.url(goggles), start: span.0, end: span.1, crop: crop)
            if score < Tune.syncMinScore { // the goggles sometimes start seconds before the air unit: look further
                (offset, score) = try await syncOffset(flight: session.url(clip), other: session.url(goggles), start: span.0, end: span.1,
                                                       crop: crop, maxLag: Tune.syncWideLag)
            }
            let rounded = (offset * 1000).rounded() / 1000
            flight.osd = Osd(clip: goggles.id, offset: rounded, autoOffset: rounded, score: score)
        }
    }
    try await addPilot(&session, quick: quick, log: log)
    if !quick { try await addOutros(&session, log: log) }
    return session
}

/// Place every recording of the pilot on the flights' timeline.
func addPilot(_ session: inout Session, quick: Bool = false, log: @escaping @Sendable (String) -> Void) async throws {
    let s = session
    let timed = s.flights.compactMap { f in s.clip(f.clip).flatMap { c in c.epoch.map { (f, c, $0) } } }
    let kept = timed.filter { $0.0.keep }.map { ($0.2 + $0.0.start, $0.2 + $0.0.end) }
    let whole = timed.map { ($0.2, $0.2 + $0.1.duration) }
    var shots: [Shot] = []
    for source in Source.allCases {
        let found = s.clips.filter { $0.source == source && $0.epoch != nil }
        guard !found.isEmpty else { continue }
        let hours = clockShiftHours(flights: kept, shots: found.map { ($0.epoch!, $0.epoch! + $0.duration) })
        shots += found.map { Shot(clip: $0.id, source: source, begin: $0.epoch! + Double(hours) * 3600) }
    }
    guard let trusted = shots.first?.source else { return }
    let clipOf = { (shot: Shot) in s.clip(shot.clip)! }
    let end = { (shot: Shot) in shot.begin + clipOf(shot).duration }

    // The cameras are matched to each other by sound, so they stay in step with one another.
    var loudness: [String: [Double]] = [:]
    func levels(_ shot: Shot) async throws -> [Double] {
        if let have = loudness[shot.clip] { return have }
        log("Listening to \(clipOf(shot).name)")
        let found = try await audioLevels(s.proxyURL(clipOf(shot)) ?? s.url(clipOf(shot)), perSecond: Tune.soundRate)
        loudness[shot.clip] = found
        return found
    }
    var corrections: [Double] = [], unmatched: [Int] = []
    for i in shots.indices where shots[i].source != trusted && !quick {
        var best: (score: Double, begin: Double)?
        for ref in shots where ref.source == trusted && clipOf(ref).hasAudio && clipOf(shots[i]).hasAudio {
            guard overlap(ref.begin - Tune.soundReach, end(ref) + Tune.soundReach, shots[i].begin, end(shots[i])) > 0 else { continue }
            let rate = Double(Tune.soundRate)
            let (lag, score) = soundLag(try await levels(ref), try await levels(shots[i]),
                                        around: Int(((shots[i].begin - ref.begin) * -rate).rounded()),
                                        reach: Int(Tune.soundReach * rate), minOverlap: Int(Tune.soundMinOverlap * rate))
            if score >= Tune.soundMinScore, best == nil || score > best!.score { best = (score, ref.begin - Double(lag) / rate) }
        }
        if let best {
            corrections.append(best.begin - shots[i].begin)
            (shots[i].begin, shots[i].sync) = (best.begin, "sound")
        } else {
            unmatched.append(i)
        }
    }
    // A recording that matched nothing gets the correction its camera's others needed.
    if !corrections.isEmpty { for i in unmatched { shots[i].begin += median(corrections) } }

    // Against the flight there is only the clock, checked against how a session is filmed.
    var (shift, slack) = settleShift(flights: whole, shots: shots.map { ($0.begin, end($0)) })
    var placed = shift == 0 ? "clock" : "fit"

    // Best of all: the camera hears the motors start at the moment the quad's picture starts to shake.
    var heard: [Double] = []
    for (flight, quad, epoch) in timed where flight.keep && !quick {
        let motion = try await motionSamples(s.url(quad), fps: Tune.takeoffRate, start: 0, length: min(quad.duration, Tune.takeoffLook))
        guard let at = takeOff(motion) else { continue }
        let when = epoch + at, reach = slack + Tune.motorMargin
        for shot in shots where shot.source == trusted && clipOf(shot).hasAudio {
            let first = max(0, when - reach - (shot.begin + shift))
            let last = min(clipOf(shot).duration, when + reach - (shot.begin + shift))
            guard last - first >= 2 * Tune.motorSpan + 1 else { continue }
            log("Listening for the take-off of \(quad.name)")
            // The full recording is used here: the small copy's sound may not carry the motor whine.
            let sound = try await audioLevels(s.url(clipOf(shot)), perSecond: Tune.takeoffRate, start: first, length: last - first,
                                              filter: .above(Tune.motorHz))
            if let found = motorsStart(sound) { heard.append(when - (first + found.0) - shot.begin) }
        }
    }
    if !heard.isEmpty { (shift, slack, placed) = ((median(heard) * 100).rounded() / 100, 0.5, "takeoff") }

    let taken = Set(s.flights.compactMap { $0.osd?.corner })
    let free = [Corner.bl, .br, .tl, .tr].filter { !taken.contains($0) }
    var views: [String: CameraView] = [:]
    for (i, source) in Source.allCases.filter({ s in shots.contains { $0.source == s } }).enumerated() {
        views[source.rawValue] = CameraView(corner: free[i % free.count])
    }
    session.pilot = Pilot(shift: shift, autoShift: shift, slack: slack, placed: placed, shots: shots, views: views)
}

/// Where the pilot may be talking to a camera after a kept flight, offer that as its outro.
/// It is offered unticked: loudness cannot tell talking from walking over to fetch the quad.
func addOutros(_ session: inout Session, log: @escaping @Sendable (String) -> Void) async throws {
    guard let pilot = session.pilot else { return }
    let starts = session.flights.compactMap { session.clip($0.clip)?.epoch }.sorted()
    for i in session.flights.indices where session.flights[i].keep {
        guard let flight = session.clip(session.flights[i].clip), let epoch = flight.epoch else { continue }
        let ended = epoch + flight.duration
        // Look until the quad is next recording, since then the sound is flying, not talking.
        let until = (starts.filter { $0 > ended - 1 } + [ended + Tune.talkLook]).min()!
        guard let shot = session.shot(at: ended, need: Tune.talkMinFootage, sound: true), let clip = session.clip(shot.clip) else { continue }
        let begin = pilot.begin(shot)
        let length = min(until, begin + clip.duration) - ended
        guard length >= Tune.talkMinFootage else { continue }
        log("Listening for talking after \(flight.name)")
        let sound = try await audioLevels(session.proxyURL(clip) ?? session.url(clip), perSecond: Tune.talkRate, start: ended - begin,
                                          length: length, filter: .band(Tune.talkBand.0, Tune.talkBand.1))
        if let found = talkSpan(sound) {
            session.flights[i].outro = Outro(start: ((flight.duration + found.0) * 100).rounded() / 100,
                                             end: ((flight.duration + found.1) * 100).rounded() / 100,
                                             enabled: false, source: shot.source, auto: true)
        }
    }
}

public struct FPVError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Make the automatic edit again and keep what the user chose: which flights are ticked, the
/// layout, how each picture is shown, and any picture that was lined up by hand.
public func carryOver(old: Session, fresh: Session) -> Session {
    var next = fresh
    (next.id, next.name, next.created, next.layout, next.custom) = (old.id, old.name, old.created, old.layout, old.custom)
    (next.music, next.soundVolume) = (old.music, old.soundVolume)
    for i in next.flights.indices {
        guard let before = old.flights.first(where: { $0.clip == next.flights[i].clip }) else { continue }
        if !next.flights[i].note.isEmpty { continue } // still nothing to use in it
        next.flights[i].keep = before.keep
        (next.flights[i].silent, next.flights[i].hidden) = (before.silent, before.hidden)
        if let was = before.osd, var osd = next.flights[i].osd {
            (osd.corner, osd.size, osd.enabled, osd.skip, osd.drop) = (was.corner, was.size, was.enabled, was.skip, was.drop)
            if was.offset != was.autoOffset { osd.offset = was.offset }
            next.flights[i].osd = osd
        }
    }
    // The order the flights were put in by hand is kept; a flight that is new goes where the clock puts it.
    let place = Dictionary(uniqueKeysWithValues: old.flights.enumerated().map { ($1.clip, $0) })
    if next.flights.contains(where: { place[$0.clip] != nil }), old.flights.map(\.clip) != next.flights.filter({ place[$0.clip] != nil }).map(\.clip) {
        let known = next.flights.filter { place[$0.clip] != nil }.sorted { place[$0.clip]! < place[$1.clip]! }
        next.flights = known + next.flights.filter { place[$0.clip] == nil }
    }
    if let was = old.pilot, var pilot = next.pilot {
        if was.shift != was.autoShift { pilot.shift = was.shift }
        for i in pilot.shots.indices {
            guard let before = was.shots.first(where: { $0.clip == pilot.shots[i].clip }) else { continue }
            (pilot.shots[i].skip, pilot.shots[i].drop) = (before.skip, before.drop)
        }
        for (key, view) in was.views where pilot.views[key] != nil {
            var kept = view
            kept.frames = view.frames.filter { f in pilot.shots.contains { $0.clip == f.clip } }
            pilot.views[key] = kept
        }
        next.pilot = pilot
    }
    return next
}
