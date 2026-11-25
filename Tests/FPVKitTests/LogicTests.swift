import Foundation
import CoreGraphics
@testable import FPVKit
import Testing

@Test func trimsOnlyTheEnds() {
    // 5 values a second: 2 s still, 4 s flying, a 1 s pause, 3 s flying, 2 s still.
    let motion = [Double](repeating: 1, count: 10) + [Double](repeating: 30, count: 20) + [Double](repeating: 1, count: 5)
        + [Double](repeating: 30, count: 15) + [Double](repeating: 1, count: 10)
    let span = activeRange(motion, duration: 12)
    #expect(span?.0 == 1 && span?.1 == 11)
    #expect(activeRange([Double](repeating: 1, count: 50), duration: 10) == nil)
}

@Test func findsTheLagBetweenTwoSounds() {
    let sound = (0..<400).map { i in Double((i * 37) % 23) + (i % 50 == 0 ? 30 : 0) }
    let later = [Double](repeating: 3, count: 70) + sound
    let (lag, score) = soundLag(sound, later, around: 0, reach: 200, minOverlap: 100)
    #expect(lag == 70 && score > 0.99)
}

@Test func movesCamerasOffMidFlightEdges() {
    // A camera whose clock is 100 s fast seems to stop in the middle of the flight.
    let (shift, _) = settleShift(flights: [(1000, 1200)], shots: [(1080, 1330)])
    #expect(shift < -80 && shift > -131)
    #expect(settleShift(flights: [(1000, 1200)], shots: [(980, 1230)]).0 == 0)
}

@Test func hearsTheTakeOff() {
    let quad = [Double](repeating: 1, count: 40) + [Double](repeating: 20, count: 60)
    #expect(takeOff(quad) == 4)
    #expect(takeOff([Double](repeating: 20, count: 100)) == nil) // already flying when the clip starts
    let whine = [Double](repeating: 2, count: 80) + [Double](repeating: 25, count: 80)
    #expect(motorsStart(whine)?.0 == 8)
}

@Test func offersTalkingButNotAKnock() {
    var levels = [Double](repeating: 10, count: 200) // 4 a second
    for i in 40..<44 { levels[i] = 40 } // a knock, one second long
    #expect(talkSpan(levels) == nil)
    for i in 80..<140 { levels[i] = 35 }
    let span = talkSpan(levels)
    #expect(span?.0 == 19.5 && span?.1 == 36)
}

@Test func cutsSplitAFlightIntoPieces() {
    var flight = Flight(clip: "a", start: 2, end: 20, keep: true)
    flight.cuts = [Cut(start: 5, end: 8), Cut(start: 18, end: 30)]
    #expect(flight.pieces.map { [$0.0, $0.1] } == [[2, 5], [8, 18]])
    flight.outro = Outro(start: 25, end: 35, enabled: true, source: .action4, auto: false)
    #expect(flight.seconds == 23)
}

@Test func boxAndFramingAgree() {
    // A quarter of the way round, to the right of straight ahead and a little up.
    let (look, aspect) = boxToFraming(CGRect(x: 0.55, y: 0.3, width: 0.25, height: 0.3))
    #expect(look.yaw == 63 && look.pitch == 9 && look.fov == 90)
    let back = framingToBox(look, aspect: aspect)
    #expect(abs(back.midX - 0.675) < 0.001 && abs(back.width - 0.25) < 0.001 && abs(back.height - 0.3) < 0.002)
    // Behind the camera, where the panorama goes round.
    #expect(boxToFraming(CGRect(x: 0.9, y: 0.4, width: 0.2, height: 0.2)).0.yaw == -180)
    // With the shape fixed, the picture is widened until the whole box is in it.
    #expect(boxToFraming(CGRect(x: 0.4, y: 0.2, width: 0.1, height: 0.5), shape: 4.0 / 3).0.fov > 100)
}

@Test func viewMovesBetweenKeyFrames() {
    let keys = [(10.0, Framing(yaw: 0, pitch: 0, fov: 60)), (20.0, Framing(yaw: 40, pitch: -10, fov: 100))]
    #expect(framing(at: 0, in: keys).yaw == 0)
    #expect(framing(at: 15, in: keys) == Framing(yaw: 20, pitch: -5, fov: 80))
    #expect(framing(at: 99, in: keys).fov == 100)
    #expect(framing(at: 5, in: []) == Framing())
    // From just left of straight behind to just right of it, the view turns the short way.
    let round = [(10.0, Framing(yaw: 170, pitch: 0, fov: 60)), (20.0, Framing(yaw: -170, pitch: 0, fov: 60))]
    #expect(abs(abs(framing(at: 15, in: round).yaw) - 180) < 1e-9)
}

@Test func oldOsmoFramingsLookFromTheFrontLens() throws {
    func view(_ lens: String) throws -> CameraView {
        try JSONDecoder().decode(CameraView.self, from: Data(#"{"corner":"br","size":0.3,"enabled":true,\#(lens)"shift":0,"aspect":1.5,"frames":[{"clip":"a","t":1,"yaw":30,"pitch":-10,"fov":80}]}"#.utf8))
    }
    // Saved looking out of the back lens: the same direction is now turned half way round.
    let back = try view(#""lens":0,"#)
    #expect(back.frames[0].yaw == -150 && back.frames[0].pitch == -10)
    #expect(try view(#""lens":1,"#).frames[0].yaw == 30)
    #expect(try view("").frames[0].yaw == 30)
    // Once saved again it is not turned a second time.
    #expect(try JSONDecoder().decode(CameraView.self, from: JSONEncoder().encode(back)) == back)
    // Recordings scanned before the camera's own colour and lenses were read have neither.
    let clip = try JSONDecoder().decode(Clip.self, from: Data(#"{"root":0,"rel":"a.OSV","kind":"osmo360","duration":10,"width":3840,"height":3840,"fps":30,"hasAudio":true}"#.utf8))
    #expect(clip.color == nil && clip.rig == nil)
}

@Test func layoutsFillTheFrameAsDrawn() {
    let osd = Inset(role: .osd, aspect: 16.0 / 9, corner: .tr, size: 0.4)
    let cameras = [Inset(role: .camera(.action4), aspect: 4.0 / 3, corner: .bl, size: 0.3), Inset(role: .camera(.osmo360), aspect: 4.0 / 3, corner: .br, size: 0.3)]
    let (shape, column) = arrange(.column, flight: 4.0 / 3, osd: osd, cameras: cameras)
    #expect(shape == 16.0 / 9)
    #expect(column[0].rect == CGRect(x: 0, y: 0, width: 0.75, height: 1)) // a 4:3 flight exactly fills the left
    #expect(column.dropFirst().map(\.rect.height) == [0.25, 0.375, 0.375])
    let (_, front) = arrange(.pilot, flight: 4.0 / 3, osd: osd, cameras: cameras)
    #expect(front.map(\.role) == [.camera(.action4), .flight, .osd]) // the second camera is left out
    #expect(arrange(.corners, flight: 4.0 / 3, osd: osd, cameras: cameras).0 == 4.0 / 3)
}

@Test func namesTellWhatARecordingIs() {
    #expect(classify(name: "DJI_20261115120818_0005_D.MP4", encoder: "DJI O4", hasVideo: true, hasAudio: false) == .flight)
    #expect(classify(name: "DJI_0005.MOV", encoder: "DEFAULT ENCODING", hasVideo: true, hasAudio: false) == .goggles)
    #expect(classify(name: "DJI_20261115111016_0002_D.MP4", encoder: "DJI OsmoAction4", hasVideo: true, hasAudio: true) == .action4)
    #expect(classify(name: "CAM_20261115150843_0002_D.OSV", encoder: "Osmo 360", hasVideo: true, hasAudio: true) == .osmo360)
}

@Test func aRecordingCopiedTwiceCountsOnce() {
    func clip(_ rel: String, _ kind: Kind, _ seconds: Double) -> Clip {
        Clip(root: 0, rel: rel, kind: kind, duration: seconds, width: 4, height: 3, fps: 30, created: nil, hasAudio: true, proxy: nil)
    }
    let clips = [clip("Ventoy/F.MP4", .flight, 100), clip("Ventoy/A.MP4", .action4, 300), clip("Action4/A.MP4", .action4, 300), clip("Ventoy/B.MP4", .action4, 200)]
    #expect(unique(clips).map(\.rel) == ["Ventoy/F.MP4", "Ventoy/A.MP4", "Ventoy/B.MP4"])
    var session = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: clips, flights: [Flight(clip: clips[0].id, start: 0, end: 100, keep: true)],
                          pilot: Pilot(shift: 0, autoShift: 0, slack: 1, placed: "clock",
                                       shots: [Shot(clip: clips[2].id, source: .action4, begin: 0), Shot(clip: clips[1].id, source: .action4, begin: 0), Shot(clip: clips[3].id, source: .action4, begin: 400)],
                                       views: [:]), layout: .corners)
    do { let fixed = session.dedupe(); #expect(fixed) }
    #expect(session.clips.count == 3 && session.pilot?.shots.map(\.clip) == [clips[1].id, clips[3].id])
    do { let again = session.dedupe(); #expect(!again) }
}

@Test func readsTheDayFromAName() {
    #expect(fileDay(name: "DJI_20261115093012_0003_D.MP4", modified: nil) == "2026-11-15")
    #expect(fileDay(name: "CAM_20261231235959_0012_D.OSV", modified: nil) == "2026-12-31")
    #expect(fileDay(name: "DJI_0007.MOV", modified: nil) == nil)
    #expect(fileDay(name: "DJI_0007.MOV", modified: Date(timeIntervalSince1970: 0)) == day(Date(timeIntervalSince1970: 0)))
    #expect(folderName("NO NAME/1:2") == "NO NAME-1-2")
}

@Test func copiesOnlyWhatIsMissing() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("fpv-copy-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    let (card, library) = (base.appendingPathComponent("card/DCIM/100MEDIA"), base.appendingPathComponent("library"))
    try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
    for (name, bytes) in [("DJI_20261115093012_0001_D.MP4", 3000), ("DJI_20261115093012_0001_D.LRF", 500), ("DJI_20261116100000_0002_D.MP4", 2000), ("notes.txt", 10)] {
        try Data(repeating: 7, count: bytes).write(to: card.appendingPathComponent(name))
    }
    let root = base.appendingPathComponent("card")
    var days = await inventory(root, library: library, device: "Quad")
    #expect(days.map(\.day) == ["2026-11-16", "2026-11-15"])
    #expect(days[1].files.count == 2 && days[1].missingBytes == 3500)
    #expect(try await copy(days[1].files, spare: 0) == 2)
    days = await inventory(root, library: library, device: "Quad")
    #expect(days[1].missing.isEmpty && days[0].missing.count == 1)
    #expect(try await copy(days.flatMap(\.files), spare: 0) == 1)
    #expect(libraryDays(library).map(\.files) == [1, 1])
    #expect(libraryRoots(library, day: "2026-11-15").map(\.lastPathComponent) == ["2026-11-15", "2026-11-16"])
    // A day's folder can be given a name: nothing is copied again and the day is still found.
    let renamed = try renameDayFolder(library.appendingPathComponent("2026-11-15"), label: "Back yard")
    #expect(renamed.lastPathComponent == "2026-11-15 Back yard" && label(ofFolder: renamed) == "Back yard")
    days = await inventory(root, library: library, device: "Quad")
    #expect(days.allSatisfy { $0.missing.isEmpty })
    #expect(libraryDays(library).map(\.name) == ["2026-11-16", "2026-11-15 Back yard"])
    #expect(libraryRoots(library, day: "2026-11-15").map(\.lastPathComponent) == ["2026-11-15 Back yard", "2026-11-16"])
    #expect(try renameDayFolder(renamed, label: "").lastPathComponent == "2026-11-15")
    // A device's folder can be renamed too, and an edit made before finds its recordings again.
    let clip = Clip(root: 0, rel: "Quad/DJI_20261115093012_0001_D.MP4", kind: .flight, duration: 10, width: 4, height: 3, fps: 30, created: nil, hasAudio: false, proxy: "Quad/DJI_20261115093012_0001_D.LRF")
    var session = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [clip], flights: [Flight(clip: clip.id, start: 0, end: 10, keep: true)], pilot: nil, layout: .corners)
    session.roots = [library.appendingPathComponent("2026-11-15")]
    do { let moved = session.relocate(); #expect(!moved) }
    #expect(renameDeviceFolders(library, from: "Quad", to: "Drone") == 2)
    do { let moved = session.relocate(); #expect(moved) }
    #expect(session.flights[0].clip == "0/Drone/DJI_20261115093012_0001_D.MP4" && session.clips[0].proxy == "Drone/DJI_20261115093012_0001_D.LRF")
    #expect(FileManager.default.fileExists(atPath: session.url(session.clips[0]).path))
    days = await inventory(root, library: library, device: "Quad")
    #expect(days.allSatisfy { $0.missing.isEmpty })
    // A second copy under another device name is found, and removing it leaves one of each.
    let twin = library.appendingPathComponent("2026-11-15/Other")
    try FileManager.default.createDirectory(at: twin, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: library.appendingPathComponent("2026-11-15/Drone/DJI_20261115093012_0001_D.MP4"), to: twin.appendingPathComponent("DJI_20261115093012_0001_D.MP4"))
    #expect(extraCopies(library).map(\.url.lastPathComponent) == ["DJI_20261115093012_0001_D.MP4"])
    #expect(removeStored(extraCopies(library).map(\.url), library: library) == 3000)
    #expect(extraCopies(library).isEmpty && stored(in: library.appendingPathComponent("2026-11-15")).map(\.name) == ["Drone"])
    // The card is as it was.
    #expect(try FileManager.default.contentsOfDirectory(atPath: card.path).count == 4)
}

@Test func splitsTrimsAndDeletesPieces() {
    var s = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [], flights: [Flight(clip: "a", start: 2, end: 30, keep: true)], pilot: nil, layout: .corners)
    func pieces() -> [[Double]] { s.flights[0].pieces.map { [$0.0, $0.1] } }
    do { let ok = s.split("a", at: 10); #expect(ok) }
    #expect(pieces() == [[2, 10], [10, 30]])
    do { let ok = s.split("a", at: 10.1); #expect(!ok) } // too close to the edge of a piece
    do { let ok = s.split("a", at: 20); #expect(ok) }
    do { let ok = s.removePiece("a", at: 15); #expect(ok) }
    #expect(pieces() == [[2, 10], [20, 30]])
    do { let ok = s.trim("a", at: 5, start: true); #expect(ok) }
    do { let ok = s.trim("a", at: 25, start: false); #expect(ok) }
    #expect(pieces() == [[5, 10], [20, 25]])
    do { let ok = s.trim("a", at: 15, start: true); #expect(!ok) } // in the gap: nothing there
    do { let ok = s.removePiece("a", at: 7); #expect(ok) }
    #expect(pieces() == [[20, 25]])
    do { let ok = s.removePiece("a", at: 22); #expect(ok) }
    #expect(!s.flights[0].keep)
}

@Test func draggingAnEdgeStaysInBounds() {
    let quad = Clip(root: 0, rel: "Q/F.MP4", kind: .flight, duration: 100, width: 4, height: 3, fps: 30, created: Date(timeIntervalSince1970: 1000), hasAudio: false, proxy: nil)
    let goggles = Clip(root: 0, rel: "G/DJI_0001.MOV", kind: .goggles, duration: 90, width: 16, height: 9, fps: 30, created: nil, hasAudio: false, proxy: nil)
    let camera = Clip(root: 0, rel: "A/A.MP4", kind: .action4, duration: 60, width: 4, height: 3, fps: 30, created: nil, hasAudio: true, proxy: nil)
    var flight = Flight(clip: quad.id, start: 10, end: 80, keep: true)
    flight.cuts = [Cut(start: 30, end: 40)]
    flight.osd = Osd(clip: goggles.id, offset: 5, autoOffset: 5, score: 1)
    var s = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [quad, goggles, camera], flights: [flight],
                    pilot: Pilot(shift: 0, autoShift: 0, slack: 1, placed: "clock", shots: [Shot(clip: camera.id, source: .action4, begin: 1020)],
                                 views: [Source.action4.rawValue: CameraView(corner: .bl)]), layout: .corners)
    func pieces() -> [[Double]] { s.flights[0].pieces.map { [$0.0, $0.1] } }
    // The start of the first piece can go back to the start of the recording, and no further.
    do { let at = s.moveEdge(quad.id, piece: 10, start: true, to: -5); #expect(at == 0) }
    // Its end can grow only as far as the next piece.
    do { let at = s.moveEdge(quad.id, piece: 0, start: false, to: 55); #expect(at == 40) }
    #expect(pieces() == [[0, 40], [40, 80]])
    // The end of the last piece stops at the end of the recording; a piece never shrinks to nothing.
    do { let at = s.moveEdge(quad.id, piece: 40, start: false, to: 500); #expect(at == 100) }
    do { let at = s.moveEdge(quad.id, piece: 40, start: true, to: 500); #expect(at == 100 - shortestPiece) }
    // The goggle display covers flight time -5 to 85; the camera 20 to 80.
    let over = s.covered(s.flights[0], from: 0, to: 100)
    #expect(over.osd?.0 == 0 && over.osd?.1 == 85)
    #expect(over.cameras[.action4]?.first?.0 == 20 && over.cameras[.action4]?.first?.1 == 80)
    // Trimming the goggle display leaves the recording where it is and only shows less of it.
    do { let at = s.trimOverlay(.osd, recording: goggles.id, flight: quad.id, start: true, to: 10); #expect(at == 10) }
    do { let at = s.trimOverlay(.osd, recording: goggles.id, flight: quad.id, start: false, to: 60); #expect(at == 60) }
    let bar = s.overlays(s.flights[0], from: 0, to: 100).first { $0.kind == .osd }
    #expect(bar?.whole.0 == -5 && bar?.whole.1 == 85 && bar?.shown?.0 == 10 && bar?.shown?.1 == 60)
    #expect(s.flights[0].osd?.skip == 15 && s.flights[0].osd?.drop == 25)
    // A camera's start can be pulled in, and pushing an end past the recording stops at its end.
    do { let at = s.trimOverlay(.camera(.action4), recording: camera.id, flight: quad.id, start: true, to: 30); #expect(at == 30) }
    do { let at = s.trimOverlay(.camera(.action4), recording: camera.id, flight: quad.id, start: false, to: 500); #expect(at == 80) }
    #expect(s.pilot?.shots[0].skip == 10 && s.pilot?.shots[0].drop == nil)
    // Dragging the start back out past the recording's own start undoes the trim.
    do { let at = s.trimOverlay(.camera(.action4), recording: camera.id, flight: quad.id, start: true, to: -50); #expect(at == 20) }
    #expect(s.pilot?.shots[0].skip == nil)
}

@Test func flightsCanBeReordered() {
    var s = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [],
                    flights: ["a", "b", "c"].map { Flight(clip: $0, start: 0, end: 10, keep: true) }, pilot: nil, layout: .corners)
    do { let moved = s.moveFlight("c", before: "a"); #expect(moved) }
    #expect(s.flights.map(\.clip) == ["c", "a", "b"])
    do { let moved = s.moveFlight("c", before: nil); #expect(moved) }
    #expect(s.flights.map(\.clip) == ["a", "b", "c"])
    do { let same = s.moveFlight("b", before: "c"); #expect(!same) } // already just before it
    // Making the automatic edit again keeps an order set by hand.
    _ = s.moveFlight("b", before: "a")
    let fresh = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [],
                        flights: ["a", "b", "c", "d"].map { Flight(clip: $0, start: 1, end: 9, keep: true) }, pilot: nil, layout: .corners)
    #expect(carryOver(old: s, fresh: fresh).flights.map(\.clip) == ["b", "a", "c", "d"])
}

@Test func talkingAndSoundCanBeCut() {
    let quad = Clip(root: 0, rel: "Q/F.MP4", kind: .flight, duration: 100, width: 4, height: 3, fps: 30, created: nil, hasAudio: false, proxy: nil)
    var flight = Flight(clip: quad.id, start: 0, end: 100, keep: true)
    flight.outro = Outro(start: 110, end: 140, enabled: true, source: .action4, auto: true)
    var s = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [quad], flights: [flight], pilot: nil, layout: .corners)
    func lane(_ l: Lane) -> [[Double]] { s.pieces(l, of: quad.id).map { [$0.0, $0.1] } }
    // The talking splits, and a part of it can be taken out or have an end pulled in.
    do { let ok = s.split(quad.id, at: 120, in: .talk); #expect(ok) }
    do { let ok = s.split(quad.id, at: 130, in: .talk); #expect(ok) }
    do { let ok = s.removePiece(quad.id, at: 125, in: .talk); #expect(ok) }
    #expect(lane(.talk) == [[110, 120], [130, 140]])
    do { let at = s.moveEdge(quad.id, piece: 130, start: true, to: 100, in: .talk); #expect(at == 120) } // stops at the piece before
    #expect(s.flights[0].seconds == 100 + 10 + 20)
    do { let ok = s.removePiece(quad.id, at: 111, in: .talk); #expect(ok) }
    do { let ok = s.removePiece(quad.id, at: 125, in: .talk); #expect(ok) }
    #expect(s.flights[0].outro?.enabled == false)
    // The sound is whole to begin with; cutting a part out leaves the picture alone.
    #expect(lane(.sound) == [[0, 100]])
    do { let ok = s.split(quad.id, at: 20, in: .sound); #expect(ok) }
    do { let ok = s.split(quad.id, at: 30, in: .sound); #expect(ok) }
    do { let ok = s.removePiece(quad.id, at: 25, in: .sound); #expect(ok) }
    do { let ok = s.trim(quad.id, at: 90, start: false, in: .sound); #expect(ok) }
    #expect(lane(.sound) == [[0, 20], [30, 90]] && lane(.flight) == [[0, 100]])
    #expect(s.flights[0].audible(from: 10, to: 95).map { [$0.0, $0.1] } == [[10, 20], [30, 90]])
    // Pulling the start of the second stretch of sound back out restores it, as far as the first.
    do { let at = s.moveEdge(quad.id, piece: 30, start: true, to: 0, in: .sound); #expect(at == 20) }
    #expect(lane(.sound) == [[0, 20], [20, 90]])
}

@Test func anAddedSoundFilePlaysAndLoops() {
    var music = Music(file: "song.m4a", name: "Song", duration: 40)
    // Shorter than the video: it goes round again, and stops with the video.
    #expect(music.plays(over: 100).map { [$0.at, $0.from, $0.length] } == [[0, 0, 40], [40, 0, 40], [80, 0, 20]])
    // Started later, part way into the file, for a set time.
    (music.at, music.skip, music.length) = (10, 30, 25)
    #expect(music.plays(over: 100).map { [$0.at, $0.from, $0.length] } == [[10, 30, 10], [20, 0, 15]])
    music.loop = false
    #expect(music.plays(over: 100).map { [$0.at, $0.from, $0.length] } == [[10, 30, 10]])
}
