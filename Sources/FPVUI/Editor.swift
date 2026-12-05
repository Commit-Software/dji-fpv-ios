import AVKit
import FPVKit
#if canImport(Photos)
import Photos
#endif
import SwiftUI

/// One edit, open. The video shown is drawn live from the edit, so every change shows at once
/// and nothing is rendered until the finished video is made.
@MainActor
final class EditorModel: ObservableObject {
    @Published var session: Session { didSet { if session.changed(from: oldValue) { remember(oldValue); changed() } } }
    @Published var built: Built?
    @Published var position = 0.0
    @Published var problem: String?
    @Published var exporting: Double?
    @Published var made: URL?
    @Published var saved = false
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var hint: String?
    let playhead = Playhead()
    let thumbs = Thumbs()
    let waves = Waves()
    /// Copies of the finished video at other sizes, and the one being made now.
    @Published var copies: [Copy] = []
    @Published var copying: (size: CopySize, done: Double)?
    @Published var savedCopies: Set<String> = []
    private var copier: Task<Void, Never>?

    struct Copy: Identifiable {
        var size: CopySize
        var url: URL
        var bytes: Int64
        var id: String { size.rawValue }
    }
    let player = AVPlayer()
    private let store: Store
    private var pending: Task<Void, Never>?
    private var watcher: Any?
    private var making: Task<Void, Never>?
    private var tried = false
    private var undone: [Session] = []
    private var redone: [Session] = []
    private var stamp = Date.distantPast
    private var restoring = false
    private var quick = false
    private var landing: Double?
    /// True while an edge is being dragged: the player shows the picture at the edge, and the timeline stays put.
    private var peeking = false

    init(session: Session, store: Store) {
        (self.session, self.store) = (session, store)
        #if os(iOS)
        // An editor should be heard whatever the ring switch says, and keep the sound through every change.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        watcher = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, time.seconds.isFinite, !self.peeking else { return }
                let playing = self.player.rate > 0
                if self.playhead.time != time.seconds { self.playhead.time = time.seconds }
                if self.playhead.playing != playing { self.playhead.playing = playing }
                // The rest of the screen only needs to know roughly.
                if abs(self.position - time.seconds) >= 0.25 { self.position = time.seconds }
            }
        }
        rebuild(after: 0)
        readOsmoMeta()
    }

    /// An edit saved before the Osmo 360's own colour and lens measurements were read gets them now.
    private func readOsmoMeta() {
        let missing = session.clips.filter { $0.kind == .osmo360 && $0.color == nil && $0.rig == nil }.map { ($0.id, session.url($0)) }
        guard !missing.isEmpty else { return }
        Task {
            let found = await Task.detached { missing.compactMap { id, url in readOsmo(url).map { (id, $0) } } }.value
            var next = session
            for (id, meta) in found {
                guard let i = next.clips.firstIndex(where: { $0.id == id }) else { continue }
                (next.clips[i].color, next.clips[i].rig) = (meta.color, meta.rig)
            }
            guard next.changed(from: session) else { return }
            restoring = true // not a change of the user's to undo
            session = next
            restoring = false
        }
    }

    private func changed() {
        store.save(session)
        made = nil
        rebuild(after: quick ? 0.02 : 0.35)
        quick = false
    }

    // MARK: Undo

    /// Keep the edit as it was before a change. Changes that follow each other closely, as when a slider
    /// is dragged, count as one.
    private func remember(_ old: Session) {
        guard !restoring else { return }
        if Date().timeIntervalSince(stamp) > 0.8 {
            undone.append(old)
            if undone.count > 60 { undone.removeFirst() }
        }
        stamp = Date()
        redone = []
        (canUndo, canRedo) = (!undone.isEmpty, false)
    }

    private func restore(back: Bool) {
        guard let last = back ? undone.popLast() : redone.popLast() else { return }
        if back { redone.append(session) } else { undone.append(session) }
        (restoring, quick) = (true, true)
        session = last
        restoring = false
        stamp = .distantPast
        (canUndo, canRedo) = (!undone.isEmpty, !redone.isEmpty)
    }

    func undo() { restore(back: true) }
    func redo() { restore(back: false) }

    // MARK: The strip

    enum CutKind { case split, trimStart, trimEnd, delete }

    /// Cut the piece under the line: of the flight or the talking, or of another `lane` of the flight, its sound
    /// or one of the other pictures, leaving the flight's picture as it is.
    func cut(_ kind: CutKind, in lane: Lane? = nil) {
        guard let built, let mark = built.mark(at: playhead.time) else { return }
        if lane != nil, mark.outro { say(lane == .sound ? "The talking keeps its own sound. Cut the talking itself." : "The talking shows only you. Cut the talking itself."); return }
        let lane = lane ?? (mark.outro ? .talk : .flight)
        player.pause()
        let time = mark.start + min(max(0, playhead.time - mark.at), mark.length)
        var next = session
        let done: Bool
        switch kind {
        case .split: done = next.split(mark.flight, at: time, in: lane)
        case .trimStart: done = next.trim(mark.flight, at: time, start: true, in: lane)
        case .trimEnd: done = next.trim(mark.flight, at: time, start: false, in: lane)
        case .delete: done = next.removePiece(mark.flight, at: time, in: lane)
        }
        guard done else {
            say(lane == .sound && kind != .split ? "There is no sound to cut here." : "Move the line further into the piece first.")
            return
        }
        if kind == .delete, lane == .flight || lane == .talk { landing = mark.at }
        (stamp, quick) = (.distantPast, true)
        session = next
        if kind == .delete {
            say(lane == .sound ? "Sound removed here. Undo brings it back." : lane == .flight || lane == .talk ? "Deleted. Undo brings it back." : "Hidden here. Show brings it back.")
        }
    }

    /// Leave a picture out of the piece of its track under the line, or show it again where it was left out.
    func hide(_ picture: Overlay) {
        if let here, !here.outro, session.flights.first(where: { $0.clip == here.flight })?.hides(picture, at: here.time) == true {
            player.pause()
            edit { _ = $0.unhide(picture, flight: here.flight, at: here.time) }
        } else {
            cut(.delete, in: .picture(picture))
        }
    }

    func say(_ text: String) {
        hint = text
        Task { try? await Task.sleep(nanoseconds: 2_500_000_000); if hint == text { hint = nil } }
    }

    func togglePlay() {
        if player.rate > 0 { player.pause(); return }
        if let built, playhead.time >= built.seconds - 0.1 { player.seek(to: .zero) }
        player.play()
        // Note how the player took it, a moment later, so a play that does nothing can be looked into.
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let item = player.currentItem
            Store.log("\(Date()) play: rate \(player.rate), at \(String(format: "%.1f", player.currentTime().seconds)) of \(String(format: "%.1f", item?.duration.seconds ?? -1)), "
                + "state \(player.timeControlStatus.rawValue) waiting \(player.reasonForWaitingToPlay?.rawValue ?? "-"), item \(item?.status.rawValue ?? -1) "
                + "\(String(describing: item?.error ?? player.error))")
        }
    }

    /// Show the picture at a moment without moving the timeline, while an edge is dragged. `nil` goes back
    /// to where the line is.
    func peek(at time: Double?) {
        peeking = time != nil
        let slack = CMTime(seconds: 0.1, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: time ?? playhead.time, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack)
    }

    /// Add a sound file of the user's own to the video. It is copied into the app, so it stays with the edit.
    func addMusic(from picked: URL) async {
        guard let folder = Places.music else { return }
        let open = picked.startAccessingSecurityScopedResource()
        defer { if open { picked.stopAccessingSecurityScopedResource() } }
        var name = picked.lastPathComponent
        var copy = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: copy.path) {
            name = "\(picked.deletingPathExtension().lastPathComponent) \(n).\(picked.pathExtension)"
            (copy, n) = (folder.appendingPathComponent(name), n + 1)
        }
        do {
            try FileManager.default.copyItem(at: picked, to: copy)
            let asset = AVURLAsset(url: copy)
            let seconds = try await asset.load(.duration).seconds
            guard try await !asset.loadTracks(withMediaType: .audio).isEmpty, seconds.isFinite, seconds > 0.5 else {
                try? FileManager.default.removeItem(at: copy)
                problem = "That file has no sound in it that can be used."
                return
            }
            let old = session.music?.file
            edit { $0.music = Music(file: name, name: picked.deletingPathExtension().lastPathComponent, duration: seconds) }
            if let old, old != name { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old)) }
        } catch {
            try? FileManager.default.removeItem(at: copy)
            problem = "The sound file could not be added: \(error.localizedDescription)"
        }
    }

    func removeMusic() {
        let old = session.music?.file
        edit { $0.music = nil }
        if let old, let folder = Places.music { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old)) }
    }

    /// Make one change from the timeline: it shows at once and is one step to undo.
    func edit(_ change: (inout Session) -> Void) {
        var next = session
        change(&next)
        (stamp, quick) = (.distantPast, true)
        session = next
    }

    /// Draw the video again with a picture of the custom layout where a finger has it, before the change is made,
    /// without putting the video together again.
    func dragging(_ picture: Placed) {
        guard let built, let item = player.currentItem else { return }
        item.videoComposition = built.moving(picture)
        player.seek(to: CMTime(seconds: playhead.time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Keep a picture of the custom layout where a drag left it. A place that is new puts the video together again; one
    /// it already had changes nothing, so the video is drawn as the edit has it again instead of as during the drag.
    func place(_ picture: Placed) {
        let before = session
        edit { $0.place(picture) }
        guard !session.changed(from: before), let built, let item = player.currentItem else { return }
        item.videoComposition = built.video
        player.seek(to: CMTime(seconds: playhead.time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Put an end of a piece where it was dragged to.
    func moveEdge(_ mark: Mark, start: Bool, to time: Double) {
        peeking = false
        var next = session
        guard next.moveEdge(mark.flight, piece: mark.start, start: start, to: time, in: mark.outro ? .talk : .flight) != nil else { peek(at: nil); return }
        // Keep the line on the same picture: after trimming the start, on the new first one.
        if start, !mark.outro { landing = max(mark.at, playhead.time - (time - mark.start)) }
        (stamp, quick) = (.distantPast, true)
        session = next
    }

    /// Move through the video from the strip. While the finger is down a near frame is enough.
    func scrub(to time: Double, exact: Bool) {
        let at = min(max(0, time), max(0, (built?.seconds ?? 0) - 0.02))
        playhead.time = at
        let slack = exact ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack)
    }



    /// The flight on screen now, and the time on its clock, so the same moment can be found again after a change.
    var here: (flight: String, time: Double, outro: Bool)? {
        built?.mark(at: playhead.time).map { ($0.flight, $0.start + max(0, playhead.time - $0.at), $0.outro) }
    }

    private func rebuild(after delay: Double) {
        pending?.cancel()
        let (session, was, playing, before) = (session, here, player.rate > 0, playhead.time)
        pending = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            if Task.isCancelled { return }
            do {
                let next = try await build(session, quality: .preview)
                if Task.isCancelled { return }
                let item = AVPlayerItem(asset: next.composition)
                item.videoComposition = next.video
                item.audioMix = next.mix
                built = next
                problem = nil
                player.replaceCurrentItem(with: item)
                note(next, item)
                // Stay on the same moment; if it is gone, on the place it was.
                var at = min(landing ?? before, max(0, next.seconds - 0.05))
                if landing == nil, let was, let same = next.position(of: was.flight, at: was.time) { at = min(same, max(0, next.seconds - 0.05)) }
                landing = nil
                playhead.time = at
                await player.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                if playing { player.play() }
                #if DEBUG
                // For trying the strip's cuts in the simulator, where nothing can tap: FPV_TRY=split@30,delete@10,trimEnd@50,undo
                if let steps = ProcessInfo.processInfo.environment["FPV_TRY"], !tried {
                    tried = true
                    Task {
                        for step in steps.split(separator: ",") {
                            try? await Task.sleep(nanoseconds: 2_500_000_000)
                            let parts = step.split(separator: "@")
                            if let at = parts.last.flatMap({ Double($0) }), parts.count == 2, parts.first?.hasPrefix("drag") != true, parts.first?.hasPrefix("slide") != true, parts.first?.hasPrefix("trimG") != true, parts.first?.hasPrefix("music") != true { scrub(to: at, exact: true) }
                            switch parts.first.map(String.init) {
                            case "split": cut(.split)
                            case "trimStart": cut(.trimStart)
                            case "trimEnd": cut(.trimEnd)
                            case "delete": cut(.delete)
                            case "moveFlightToEnd": if let mark = built?.mark(at: playhead.time) { edit { $0.moveFlight(mark.flight, before: nil) } }
                            case "trimGogglesStart", "trimGogglesEnd":
                                if let mark = built?.mark(at: playhead.time), let by = parts.last.flatMap({ Double($0) }), let flight = self.session.flights.first(where: { $0.clip == mark.flight }),
                                   let bar = self.session.overlays(flight, from: mark.start, to: mark.start + mark.length).first(where: { $0.kind == .osd }), let shown = bar.shown {
                                    let start = parts.first == "trimGogglesStart"
                                    edit { _ = $0.trimOverlay(.osd, recording: bar.recording, flight: mark.flight, start: start, to: (start ? shown.0 : shown.1) + by) }
                                }
                            case "talk":
                                if let mark = built?.mark(at: playhead.time), let length = self.session.clip(mark.flight)?.duration {
                                    edit { s in if let i = s.flights.firstIndex(where: { $0.clip == mark.flight }) { s.flights[i].outro = Outro(start: length, end: length + 12, enabled: true, source: .action4, auto: false) } }
                                }
                            case "music":
                                // A sound file to try with, from the folder named in FPV_MUSIC.
                                if let path = ProcessInfo.processInfo.environment["FPV_MUSIC"] { await addMusic(from: URL(fileURLWithPath: path)) }
                            case "musicLater": if let by = parts.last.flatMap({ Double($0) }) { edit { s in let at = max(0, (s.music?.at ?? 0) + by); s.music?.at = at } }
                            case "soundSplit": cut(.split, in: .sound)
                            case "soundDelete": cut(.delete, in: .sound)
                            case "gogglesSplit": cut(.split, in: .picture(.osd))
                            case "gogglesHide": hide(.osd)
                            case "custom": edit { $0.customise(from: $0.layout) }
                            case "slideGoggles": if let mark = built?.mark(at: playhead.time), let by = parts.last.flatMap({ Double($0) }) { edit { $0.nudge(osdOf: mark.flight, later: by) } }
                            case "slideCamera": if let by = parts.last.flatMap({ Double($0) }) { edit { $0.nudge(.action4, later: by, together: false) } }
                            case "dragEnd": if let mark = built?.mark(at: playhead.time), let by = parts.last.flatMap({ Double($0) }) { moveEdge(mark, start: false, to: mark.start + mark.length + by) }
                            case "dragStart": if let mark = built?.mark(at: playhead.time), let by = parts.last.flatMap({ Double($0) }) { moveEdge(mark, start: true, to: mark.start + by) }
                            case "undo": undo()
                            case "redo": redo()
                            default: break
                            }
                            NSLog("FPV music %@ %@ mix %@ tracks %d", String(step), self.session.music.map { "\($0.name) at \($0.at) of \($0.duration)" } ?? "none", String(describing: self.built?.mix != nil), self.built?.composition.tracks(withMediaType: .audio).count ?? -1)
                            NSLog("FPV lanes %@ talk %@ sound %@", String(step), self.session.flights.map { f in self.session.pieces(.talk, of: f.clip).map { String(format: "%.0f-%.0f", $0.0, $0.1) }.joined(separator: " ") }.joined(separator: "|"), self.session.flights.map { f in self.session.pieces(.sound, of: f.clip).map { String(format: "%.0f-%.0f", $0.0, $0.1) }.joined(separator: " ") }.joined(separator: "|"))
                            NSLog("FPV bar %@ skip %@ drop %@", String(step), self.session.flights.map { String(format: "%.1f", $0.osd?.skip ?? 0) }.joined(separator: ","), self.session.flights.map { String(format: "%.1f", $0.osd?.drop ?? 0) }.joined(separator: ","))
                            NSLog("FPV moved %@ osd %@ camera %@", String(step), self.session.flights.compactMap { f in self.session.moved(osdOf: f).map { String(format: "%.1f", $0) } }.joined(separator: ","), self.session.moved(.action4).map { String(format: "%.1f", $0) } ?? "-")
                            NSLog("FPV try %@ -> %@", String(step), self.session.flights.map { f in "\(f.keep) " + f.pieces.map { String(format: "%.1f-%.1f", $0.0, $0.1) }.joined(separator: " ") }.joined(separator: " | "))
                        }
                    }
                }
                // For trying the export in the simulator, where nothing can press the button.
                if ProcessInfo.processInfo.environment["FPV_EDITAGAIN"] != nil, !tried {
                    tried = true
                    Task { await editAgain() }
                } else if ProcessInfo.processInfo.environment["FPV_EXPORT"] != nil, made == nil, exporting == nil, !tried {
                    tried = true
                    makeVideo()
                }
                #endif
            } catch {
                if Task.isCancelled { return }
                built = nil
                player.replaceCurrentItem(with: nil)
                problem = error.localizedDescription
            }
        }
    }

    /// A line in Documents/fpv-log.txt each time the video is put together again, so a fault that only shows on
    /// the phone (such as the sound going) can be looked into afterwards.
    private func note(_ built: Built, _ item: AVPlayerItem) {
        let sound = built.composition.tracks(withMediaType: .audio)
        var line = "\(Date()) built \(String(format: "%.1f", built.seconds))s, \(built.marks.count) pieces, sound tracks \(sound.count)"
            + sound.map { String(format: " (%.1fs in %d parts)", $0.timeRange.duration.seconds, $0.segments.filter { !$0.isEmpty }.count) }.joined()
            + ", player volume \(player.volume) muted \(player.isMuted)"
        #if os(iOS)
        let audio = AVAudioSession.sharedInstance()
        line += ", session \(audio.category.rawValue) out \(audio.currentRoute.outputs.map(\.portType.rawValue)) level \(audio.outputVolume)"
        #endif
        if let error = item.error ?? player.error { line += ", error \(error)" }
        Store.log(line)
    }

    func show(_ flight: Flight, at time: Double? = nil) {
        guard let at = built?.position(of: flight.clip, at: time ?? flight.start) else { return }
        player.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func makeVideo() {
        let session = session
        (exporting, made, problem, saved) = (0, nil, nil, false)
        (copies, savedCopies) = ([], [])
        player.pause()
        keepAwake(true)
        making = Task {
            defer { exporting = nil; keepAwake(false) }
            do {
                let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(session.name).mp4")
                let final = try await build(session, quality: .final)
                try await export(final, to: out) { done in Task { @MainActor in if self.exporting != nil { self.exporting = done } } }
                made = out
                NSLog("FPV made %@", out.path)
            } catch is CancellationError {
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    func stopMaking() { making?.cancel() }

    /// Put the finished video in the phone's photo library.
    /// Save the finished video again at another size or as another kind of file.
    func makeCopy(_ size: CopySize) {
        guard let made, copying == nil else { return }
        let out = made.deletingPathExtension().appendingPathExtension("\(size.tag).mp4")
        (copying, problem) = ((size, 0), nil)
        keepAwake(true)
        copier = Task {
            defer { copying = nil; keepAwake(false) }
            do {
                try await convert(made, to: out, as: size) { done in Task { @MainActor in if self.copying != nil { self.copying?.done = done } } }
                let bytes = Int64((try? out.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                copies.removeAll { $0.size == size }
                copies.append(Copy(size: size, url: out, bytes: bytes))
            } catch is CancellationError {
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    func stopCopy() { copier?.cancel() }

    /// Put the finished video, or a copy of it at another size, in the phone's photo library.
    func saveToPhotos(_ copy: Copy? = nil) {
        #if canImport(Photos) && os(iOS)
        guard let made = copy?.url ?? made else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in self.problem = "Allow saving to Photos in Settings, then try again." }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: made)
            } completionHandler: { ok, error in
                Task { @MainActor in
                    if ok { if let copy { self.savedCopies.insert(copy.id) } else { self.saved = true } } else { self.problem = error?.localizedDescription ?? "The video could not be saved to Photos." }
                }
            }
        }
        #endif
    }

    func editAgain() async {
        let old = session
        guard let fresh = await store.work("Making the automatic edit again", { log in
            try await makeSession(roots: old.roots, day: old.clips.compactMap { c in c.kind == .flight ? c.created.map(day) : nil }.first, log: log)
        }) else { return }
        session = carryOver(old: old, fresh: fresh)
        Store.log("editAgain: " + session.flights.map { f in "\(f.keep ? "keep" : "drop") \(String(format: "%.0f-%.0f", f.start, f.end))\(f.osd != nil ? "+osd" : "")" }.joined(separator: " ") + " | pilot \(session.pilot?.placed ?? "none") shift \(session.pilot.map { String(format: "%.0f", $0.shift) } ?? "-")")
    }

    private func keepAwake(_ on: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = on
        #endif
    }
}

extension Session {
    /// Whether anything that is saved differs (the folders it reads from are not part of that).
    func changed(from other: Session) -> Bool {
        flights != other.flights || pilot != other.pilot || layout != other.layout || custom != other.custom || name != other.name || clips != other.clips
            || music != other.music || soundVolume != other.soundVolume
    }
}

struct LabeledSlider: View {
    let name: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let text: (Double) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack { Text(name); Spacer(); Text(text(value)).monospacedDigit().foregroundStyle(.secondary) }
            Slider(value: $value, in: range, step: step)
        }
    }
}

/// The buttons that move one picture in time against the flight.
struct NudgeRow: View {
    let name: String
    let note: String?
    let moved: Double?
    let nudge: (Double) -> Void
    let reset: () -> Void

    private var state: String {
        guard let moved, abs(moved) >= 0.05 else { return "as placed automatically" }
        return String(format: "%.1f s %@ than automatic", abs(moved), moved < 0 ? "earlier" : "later")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline)
                Text([state, note].compactMap { $0 }.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                ForEach([(-1.0, "−1 s"), (-0.1, "−0.1 s"), (0.1, "+0.1 s"), (1.0, "+1 s")], id: \.0) { amount, label in
                    Button(label) { nudge(amount) }.buttonStyle(.bordered).frame(maxWidth: .infinity)
                }
            }
            HStack {
                Text("− if it shows things late, + if early").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                if let moved, abs(moved) >= 0.05 { Button("Automatic", action: reset).font(.footnote).buttonStyle(.borderless) }
            }
        }
        .padding(.vertical, 2)
    }
}
