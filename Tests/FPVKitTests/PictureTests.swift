import AVFoundation
import CoreGraphics
@testable import FPVKit
import Testing

// Which pictures the video shows, and where: hiding one for a while, and placing each by hand.

/// A short grey recording, for putting a video together without real footage. With `sound`, it has a silent sound track;
/// without `picture`, it has only that.
private func recording(_ name: String, in folder: URL, seconds: Int, width: Int, height: Int, sound: Bool = false, picture: Bool = true) async throws {
    let writer = try AVAssetWriter(outputURL: folder.appendingPathComponent(name), fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: width, AVVideoHeightKey: height])
    let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    if picture { writer.add(input) }
    // A second of sound at a time, 8000 samples of 16 bits.
    var format = AudioStreamBasicDescription(mSampleRate: 8000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                             mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    var described: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &described)
    let audio = sound ? AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: described) : nil
    if let audio { writer.add(audio) }
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for second in 0..<seconds {
        if let audio {
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 16000, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                               dataLength: 16000, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: block!, offsetIntoDestination: 0, dataLength: 16000)
            var samples: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: described!, sampleCount: 8000,
                                                                 presentationTimeStamp: CMTime(value: CMTimeValue(second), timescale: 1), packetDescriptions: nil, sampleBufferOut: &samples)
            while !audio.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            audio.append(samples!)
        }
        for i in (second * 5)..<(second * 5 + 5) where picture {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, frames.pixelBufferPool!, &buffer)
            frames.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 5))
        }
    }
    if picture { input.markAsFinished() }
    audio?.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
    await writer.finishWriting()
}

/// A day of flying, twenty seconds unless asked, with the goggle display running the whole time and cameras on the
/// pilot that start with the flight, each recording for as long as given: the Action 4 for the whole flight unless asked.
private func day(seconds: Int = 20, cameras: [(Source, Int)] = [(.action4, 20)], sound: Bool = false) async throws -> Session {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fpv-pictures-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try await recording("F.mov", in: folder, seconds: seconds, width: 64, height: 48)
    try await recording("G.mov", in: folder, seconds: seconds, width: 64, height: 36)
    let quad = Clip(root: 0, rel: "F.mov", kind: .flight, duration: Double(seconds), width: 64, height: 48, fps: 5, created: Date(timeIntervalSince1970: 1000), hasAudio: false, proxy: nil)
    let goggles = Clip(root: 0, rel: "G.mov", kind: .goggles, duration: Double(seconds), width: 64, height: 36, fps: 5, created: nil, hasAudio: false, proxy: nil)
    var clips = [quad, goggles], shots: [Shot] = [], views: [String: CameraView] = [:]
    for (source, length) in cameras {
        let name = source == .action4 ? "A.mov" : "O.mov"
        try await recording(name, in: folder, seconds: length, width: 64, height: 48, sound: sound)
        let camera = Clip(root: 0, rel: name, kind: source == .action4 ? .action4 : .osmo360, duration: Double(length), width: 64, height: 48, fps: 5, created: nil, hasAudio: sound, proxy: nil)
        clips.append(camera)
        shots.append(Shot(clip: camera.id, source: source, begin: 1000))
        views[source.rawValue] = CameraView(corner: source == .action4 ? .bl : .br)
    }
    var flight = Flight(clip: quad.id, start: 0, end: Double(seconds), keep: true)
    flight.osd = Osd(clip: goggles.id, offset: 0, autoOffset: 0, score: 1)
    var session = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: clips, flights: [flight],
                          pilot: Pilot(shift: 0, autoShift: 0, slack: 0, placed: "clock", shots: shots, views: views), layout: .corners)
    session.roots = [folder]
    return session
}

extension Session {
    /// Leave a picture out of the first flight from one moment to another, as the timeline does it.
    fileprivate mutating func hide(_ picture: Overlay, from a: Double, to b: Double) {
        let clip = flights[0].clip
        _ = split(clip, at: a, in: .picture(picture))
        _ = split(clip, at: b, in: .picture(picture))
        _ = removePiece(clip, at: (a + b) / 2, in: .picture(picture))
    }
}

/// The moments of the video, every hundredth of a second, where a picture has a place in the frame but nothing of
/// it to draw there, so its place is left black.
private func blanks(_ built: Built) -> [Double] {
    stride(from: 0.005, to: built.seconds, by: 0.01).filter { at in
        let time = CMTime(seconds: at, preferredTimescale: 60000)
        guard let scene = built.video.instructions.lazy.compactMap({ $0 as? SceneInstruction }).first(where: { $0.timeRange.containsTime(time) }) else { return true }
        return scene.layers.contains { footage(built.composition.track(withTrackID: $0.track), at: time) == nil }
    }
}

/// What a track of the video plays at a moment, if anything.
private func footage(_ track: AVCompositionTrack?, at time: CMTime) -> AVCompositionTrackSegment? {
    // The segment asked for is the nearest one, which may be before or after the moment.
    track?.segment(forTrackTime: time).flatMap { !$0.isEmpty && $0.timeMapping.target.containsTime(time) ? $0 : nil }
}

/// Which recording the video's sound comes from, every tenth of a second; nil where there is none.
private func heard(_ built: Built) -> [String?] {
    let tracks = built.composition.tracks(withMediaType: .audio)
    return stride(from: 0.05, to: built.seconds, by: 0.1).map { at in
        let time = CMTime(seconds: at, preferredTimescale: 60000)
        return tracks.lazy.compactMap { footage($0, at: time) }.first?.sourceURL?.lastPathComponent
    }
}

@Test func aPictureCanBeHiddenForAWhile() {
    let quad = Clip(root: 0, rel: "Q/F.MP4", kind: .flight, duration: 100, width: 4, height: 3, fps: 30, created: nil, hasAudio: false, proxy: nil)
    var s = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [quad], flights: [Flight(clip: quad.id, start: 10, end: 90, keep: true)], pilot: nil, layout: .corners)
    func lane(_ l: Lane) -> [[Double]] { s.pieces(l, of: quad.id).map { [$0.0, $0.1] } }
    let goggles = Lane.picture(.osd)
    // Split at two moments, then take out the part between: the goggle display is hidden there and nowhere else.
    do { let ok = s.split(quad.id, at: 30, in: goggles); #expect(ok) }
    do { let ok = s.split(quad.id, at: 50, in: goggles); #expect(ok) }
    #expect(!s.flights[0].hides(.osd, at: 40))
    do { let ok = s.removePiece(quad.id, at: 40, in: goggles); #expect(ok) }
    #expect(lane(goggles) == [[0, 30], [50, 100]])
    #expect(s.flights[0].hides(.osd, at: 40))
    #expect(!s.flights[0].hides(.osd, at: 29) && !s.flights[0].hides(.osd, at: 51))
    // The other pictures, the flight and its sound are left as they were.
    #expect(!s.flights[0].hides(.camera(.action4), at: 40))
    #expect(lane(.flight) == [[10, 90]] && lane(.sound) == [[0, 100]])
    #expect(s.flights[0].seconds == 80)
    // Trimming a piece hides a little more; showing it again around a moment brings back that stretch whole.
    do { let ok = s.trim(quad.id, at: 55, start: true, in: goggles); #expect(ok) }
    #expect(lane(goggles) == [[0, 30], [55, 100]])
    do { let ok = s.unhide(.osd, flight: quad.id, at: 52); #expect(ok) }
    #expect(lane(goggles) == [[0, 100]] && s.flights[0].hidden == nil)
    do { let again = s.unhide(.osd, flight: quad.id, at: 52); #expect(!again) } // nothing hidden there now
    // A camera can be hidden on its own, here for the whole flight.
    do { let ok = s.removePiece(quad.id, at: 5, in: .picture(.camera(.osmo360))); #expect(ok) }
    #expect(s.flights[0].hides(.camera(.osmo360), at: 99) && !s.flights[0].hides(.osd, at: 99))
}

@Test func aHiddenPictureIsLeftOutOfTheVideoThere() async throws {
    var session = try await day()
    let clip = session.flights[0].clip
    _ = session.split(clip, at: 8, in: .picture(.osd))
    _ = session.split(clip, at: 12, in: .picture(.osd))
    _ = session.removePiece(clip, at: 10, in: .picture(.osd))
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    for quality in [Quality.preview, .final] {
        let built = try await build(session, quality: quality)
        // The video keeps its length; inside the hidden stretch the goggle display is not drawn, and outside it is.
        #expect(abs(built.seconds - 20) < 0.01)
        #expect(Set(built.placed(at: 10).map(\.role)) == [.flight, .camera(.action4)])
        #expect(Set(built.placed(at: 5).map(\.role)) == [.flight, .osd, .camera(.action4)])
        #expect(Set(built.placed(at: 15).map(\.role)) == [.flight, .osd, .camera(.action4)])
    }
    // Where it is hidden, the layout gives the frame to the pictures that are left, as where it was not recording.
    session.layout = .pilot
    _ = session.removePiece(clip, at: 1, in: .picture(.camera(.action4)))
    let built = try await build(session, quality: .final)
    #expect(built.placed(at: 10).map(\.role) == [.flight])
    #expect(built.placed(at: 10).first?.rect.height == 1)
}

@Test func hiddenStretchesAreSavedWithTheFlight() throws {
    // A flight saved before pictures could be hidden.
    let old = try JSONDecoder().decode(Flight.self, from: Data(#"{"clip":"a","start":0,"end":10,"keep":true,"note":"","cuts":[]}"#.utf8))
    #expect(old.hidden == nil)
    var flight = old
    flight.hidden = [Hide(picture: .camera(.osmo360), start: 2, end: 4), Hide(picture: .osd, start: 6, end: 6)]
    let saved = try JSONEncoder().encode(flight)
    #expect(try JSONDecoder().decode(Flight.self, from: saved) == flight)
    #expect(String(decoding: saved, as: UTF8.self).contains(#""picture":"osmo360""#))
}

private func close(_ a: CGRect?, _ b: CGRect) -> Bool {
    guard let a else { return false }
    return [a.minX - b.minX, a.minY - b.minY, a.width - b.width, a.height - b.height].allSatisfy { abs($0) < 0.0001 }
}

@Test func theCustomLayoutStartsAsThePresetThatWasShowing() {
    let quad = Clip(root: 0, rel: "Q/F.MP4", kind: .flight, duration: 100, width: 4, height: 3, fps: 30, created: Date(timeIntervalSince1970: 1000), hasAudio: false, proxy: nil)
    let goggles = Clip(root: 0, rel: "G/G.MOV", kind: .goggles, duration: 100, width: 16, height: 9, fps: 30, created: nil, hasAudio: false, proxy: nil)
    let camera = Clip(root: 0, rel: "A/A.MP4", kind: .action4, duration: 100, width: 4, height: 3, fps: 30, created: nil, hasAudio: false, proxy: nil)
    var flight = Flight(clip: quad.id, start: 0, end: 100, keep: true)
    flight.osd = Osd(clip: goggles.id, offset: 0, autoOffset: 0, score: 1)
    var s = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [quad, goggles, camera], flights: [flight],
                    pilot: Pilot(shift: 0, autoShift: 0, slack: 0, placed: "clock", shots: [Shot(clip: camera.id, source: .action4, begin: 1000)],
                                 views: [Source.action4.rawValue: CameraView(corner: .bl)]), layout: .column)
    let osd = Inset(role: .osd, aspect: 16.0 / 9, corner: .tr, size: 0.4), cameras = [Inset(role: .camera(.action4), aspect: 4.0 / 3, corner: .bl, size: 0.3)]
    func custom() -> [Placed] { arrange(.custom, flight: 4.0 / 3, osd: osd, cameras: cameras, custom: s.custom ?? []).1 }
    // From the side column: every picture exactly where the column had it.
    s.customise(from: .column)
    #expect(s.layout == .custom && s.widescreen)
    #expect(custom() == arrange(.column, flight: 4.0 / 3, osd: osd, cameras: cameras).1)
    // From the corners, drawn on a 4:3 flight: the flight in the middle of the wide frame, full height, and the
    // goggle display still over its top right corner, keeping its shape.
    s.customise(from: .corners)
    let placed = custom()
    let quadRect = placed.first { $0.role == .flight }?.rect, osdRect = placed.first { $0.role == .osd }?.rect
    #expect(close(quadRect, CGRect(x: 0.125, y: 0, width: 0.75, height: 1)))
    #expect(abs((osdRect?.maxX ?? 0) - 0.875) < 0.0001 && osdRect?.minY == 0)
    #expect(abs((osdRect.map { $0.width * wideCanvas / $0.height } ?? 0) - 16.0 / 9) < 0.0001)
    // A picture that was never placed goes where Corners puts it, in front; one that is not there is not drawn.
    let added = arrange(.custom, flight: 4.0 / 3, osd: osd, cameras: cameras + [Inset(role: .camera(.osmo360), aspect: 1, corner: .br, size: 0.2)], custom: s.custom ?? []).1
    #expect(added.last?.role == .camera(.osmo360))
    #expect(arrange(.custom, flight: 4.0 / 3, osd: nil, cameras: [], custom: s.custom ?? []).1.map(\.role) == [.flight])
}

@Test func theVideoUsesThePlacesPutByHand() async throws {
    var session = try await day()
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.customise(from: .corners)
    var goggles = try #require(session.custom?.first { $0.role == .osd })
    goggles.rect = CGRect(x: 0.05, y: 0.6, width: 0.3, height: 0.3)
    session.place(goggles)
    session.bringToFront(try #require(session.custom?.first { $0.role == .flight }))
    let flight = session.flights[0].clip
    _ = session.split(flight, at: 8, in: .picture(.camera(.action4)))
    _ = session.split(flight, at: 12, in: .picture(.camera(.action4)))
    _ = session.removePiece(flight, at: 10, in: .picture(.camera(.action4)))
    let built = try await build(session, quality: .final)
    #expect(built.video.renderSize == CGSize(width: 1920, height: 1080))
    let saved = Dictionary(uniqueKeysWithValues: (session.custom ?? []).map { ($0.role, $0) })
    #expect(built.placed(at: 5).count == 3)
    for p in built.placed(at: 5) { #expect(p == saved[p.role]) }
    #expect(built.placed(at: 5).last?.role == .flight) // brought to the front, so drawn last
    // Where the camera is hidden the others stay where they were put.
    #expect(built.placed(at: 10).map(\.role) == [.osd, .flight])
    for p in built.placed(at: 10) { #expect(p == saved[p.role]) }
    // While a picture is dragged, the video is drawn with it where the finger has it.
    goggles.rect = CGRect(x: 0.6, y: 0.1, width: 0.3, height: 0.3)
    let dragged = built.moving(goggles).instructions.compactMap { $0 as? SceneInstruction }
    #expect(dragged.allSatisfy { $0.layers.first { $0.role == .osd }.map { $0.rect == goggles.rect } ?? true })
}

@Test func customPlacesAreSavedWithTheEdit() throws {
    // An edit saved before there was a custom layout.
    let old = try JSONDecoder().decode(Session.self, from: Data(#"{"id":"t","name":"t","created":0,"clips":[],"flights":[],"layout":"column"}"#.utf8))
    #expect(old.custom == nil && old.layout == .column)
    var session = old
    session.layout = .custom
    session.place(Placed(role: .camera(.action4), rect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), cover: true, order: 2))
    session.place(Placed(role: .flight, rect: CGRect(x: 0, y: 0, width: 1, height: 1), cover: false, order: 1))
    let saved = try JSONEncoder().encode(session)
    let back = try JSONDecoder().decode(Session.self, from: saved)
    #expect(back.layout == .custom && back.custom == session.custom)
    #expect(String(decoding: saved, as: UTF8.self).contains(#""role":"action4""#))
}

@Test func aPictureSettlesOnTheFrameAndKeepsItsShape() {
    let reach = CGSize(width: 0.02, height: 0.02)
    // Near the left edge, it goes onto it; near the middle, its middle goes onto the middle; past the side, it comes back in.
    #expect(close(settle(CGRect(x: 0.012, y: 0.3, width: 0.2, height: 0.2), reach: reach), CGRect(x: 0, y: 0.3, width: 0.2, height: 0.2)))
    #expect(close(settle(CGRect(x: 0.39, y: 0.415, width: 0.2, height: 0.2), reach: reach), CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)))
    #expect(close(settle(CGRect(x: 0.9, y: -0.1, width: 0.2, height: 0.2), reach: .zero), CGRect(x: 0.8, y: 0, width: 0.2, height: 0.2)))
    // Dragging a corner keeps the shape and the opposite corner, and stops at the frame.
    let rect = CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.1)
    #expect(close(resized(rect, corner: .br, to: CGPoint(x: 0.8, y: 0.62), reach: .zero), CGRect(x: 0.5, y: 0.5, width: 0.3, height: 0.15)))
    #expect(close(resized(rect, corner: .tl, to: CGPoint(x: 0.45, y: 0.45), reach: .zero), CGRect(x: 0.4, y: 0.45, width: 0.3, height: 0.15)))
    #expect(close(resized(rect, corner: .br, to: CGPoint(x: 1.5, y: 0.6), reach: .zero), CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.25)))
    #expect(close(resized(rect, corner: .br, to: CGPoint(x: 0.99, y: 0.6), reach: reach), CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.25)))
    #expect(close(resized(rect, corner: .br, to: CGPoint(x: 0.4, y: 0.4), reach: .zero), CGRect(x: 0.5, y: 0.5, width: 0.08, height: 0.04)))
}

@Test func whereACameraStopsTheOthersTakeItsPlace() async throws {
    // You in front: the Action 4 films the whole flight and the Osmo 360 stops at 14 s; the Action 4 is hidden from 10 to 20.
    var session = try await day(seconds: 30, cameras: [(.action4, 30), (.osmo360, 14)])
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.layout = .pilot
    session.hide(.camera(.action4), from: 10, to: 20)
    for quality in [Quality.preview, .final] {
        let built = try await build(session, quality: quality)
        #expect(built.placed(at: 5).first?.role == .camera(.action4))
        #expect(built.placed(at: 12).first?.role == .camera(.osmo360))
        // Once the Osmo 360 stops, no camera is left, so the flight has the frame's height.
        #expect(built.placed(at: 16).map(\.role) == [.flight, .osd])
        #expect(built.placed(at: 16).first?.rect.height == 1) // the flight
        #expect(built.placed(at: 25).first?.role == .camera(.action4))
        #expect(blanks(built).isEmpty)
    }
}

@Test func hiddenStretchesThatEndCloseTogetherKeepEveryPicture() async throws {
    var session = try await day()
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.hide(.osd, from: 8, to: 15)
    session.hide(.camera(.action4), from: 8.04, to: 16)
    for quality in [Quality.preview, .final] {
        let built = try await build(session, quality: quality)
        // For the 40 ms between the two, the flight and the Action 4 are drawn, each with its footage.
        #expect(Set(built.placed(at: 8.02).map(\.role)) == [.flight, .camera(.action4)])
        #expect(Set(built.placed(at: 8.06).map(\.role)) == [.flight])
        #expect(blanks(built).isEmpty)
    }
    // A flight that starts in those 40 ms still shows the Action 4 until it is hidden.
    _ = session.trim(session.flights[0].clip, at: 8.02, start: true)
    let built = try await build(session, quality: .final)
    #expect(Set(built.placed(at: 0.01).map(\.role)) == [.flight, .camera(.action4)])
    #expect(Set(built.placed(at: 0.03).map(\.role)) == [.flight])
    #expect(blanks(built).isEmpty)
}

@Test func hidingAPictureDoesNotChangeWhatIsHeard() async throws {
    // The Action 4 records with sound until 12 s and the Osmo 360 throughout; the Action 4's is the sound used.
    var session = try await day(seconds: 30, cameras: [(.action4, 12), (.osmo360, 30)], sound: true)
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    let before = heard(try await build(session, quality: .final))
    #expect(before[50] == "A.mov")
    session.hide(.osd, from: 10, to: 20)
    #expect(heard(try await build(session, quality: .final)) == before)
    session.hide(.camera(.action4), from: 4, to: 8)
    #expect(heard(try await build(session, quality: .final)) == before)
}

@Test func customStartsWithAPlaceForEachPictureTheVideoShows() async throws {
    var session = try await day()
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.layout = .pilot
    // The only camera is hidden for the whole flight, so You in front gives the flight the frame's height, and so does Custom.
    var never = session
    never.hide(.camera(.action4), from: 0, to: 20)
    let preset = try await build(never, quality: .final)
    never.customise(from: .pilot)
    #expect(never.custom?.contains { $0.role == .camera(.action4) } == false)
    #expect(try await build(never, quality: .final).placed(at: 10) == preset.placed(at: 10))
    // Hidden for a while only, the camera keeps the place You in front gives it, wherever the line is; where it is
    // hidden its place is empty and the others stay where they are.
    session.hide(.camera(.action4), from: 8, to: 12)
    let shown = try await build(session, quality: .final).placed(at: 5)
    session.customise(from: .pilot)
    let custom = try await build(session, quality: .final)
    #expect(custom.placed(at: 5) == shown)
    #expect(custom.placed(at: 10) == shown.filter { $0.role != .camera(.action4) })
}

@Test func aPictureBroughtToTheFrontIsDrawnInFront() async throws {
    var session = try await day()
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    // Custom starts with the camera switched off, so it has no place of its own when it is switched on again.
    session.pilot?.views[Source.action4.rawValue]?.enabled = false
    session.customise(from: .corners)
    session.pilot?.views[Source.action4.rawValue]?.enabled = true
    #expect(try await build(session, quality: .final).placed(at: 5).last?.role == .camera(.action4))
    session.bringToFront(try #require(session.custom?.first { $0.role == .flight }))
    let placed = try await build(session, quality: .final).placed(at: 5)
    #expect(placed.count == 3 && placed.last?.role == .flight)
    // Bringing another forward later puts that one in front in turn.
    session.bringToFront(try #require(session.custom?.first { $0.role == .osd }))
    #expect(try await build(session, quality: .final).placed(at: 5).map(\.role) == [.camera(.action4), .flight, .osd])
}

@Test func aHiddenStretchRunsFromItsStartUpToItsEnd() {
    let quad = Clip(root: 0, rel: "Q/F.MP4", kind: .flight, duration: 20, width: 4, height: 3, fps: 30, created: nil, hasAudio: false, proxy: nil)
    let fresh = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [quad], flights: [Flight(clip: quad.id, start: 0, end: 20, keep: true)], pilot: nil, layout: .corners)
    let goggles = Lane.picture(.osd)
    var s = fresh
    s.hide(.osd, from: 8, to: 15)
    func lane(_ s: Session) -> [[Double]] { s.pieces(goggles, of: quad.id).map { [$0.0, $0.1] } }
    // The moment it starts is hidden, as the video shows it; the moment it ends is shown.
    #expect(s.flights[0].hides(.osd, at: 8) && s.flights[0].hides(.osd, at: 14.9))
    #expect(!s.flights[0].hides(.osd, at: 15) && !s.flights[0].hides(.osd, at: 7.9))
    // Show with the line at its start brings back that stretch, and nothing else changes.
    do { var t = s; let ok = t.unhide(.osd, flight: quad.id, at: 8); #expect(ok && lane(t) == [[0, 20]]) }
    // Hide with the line at its end hides what comes after, not what is before.
    do { var t = s; let ok = t.removePiece(quad.id, at: 15, in: goggles); #expect(ok && lane(t) == [[0, 8]]) }
    // Split at the line, then Hide: the part from the line on is hidden.
    do {
        var t = fresh
        _ = t.split(quad.id, at: 10, in: goggles)
        let ok = t.removePiece(quad.id, at: 10, in: goggles)
        #expect(ok && lane(t) == [[0, 10]])
    }
}

/// Whether AVFoundation takes the video as it is: its drawing covers every moment of it, once.
@available(macOS 15, *)
private func valid(_ built: Built) -> Bool {
    let length = built.composition.duration
    return built.video.isValid(for: built.composition.tracks, assetDuration: length, timeRange: CMTimeRange(start: .zero, duration: length), validationDelegate: nil)
}

/// The pictures drawn at a moment, back to front, numbered from the back.
private func drawn(_ built: Built, at position: Double) -> [Placed] {
    built.placed(at: position).enumerated().map { i, p in var p = p; p.order = i; return p }
}

@Test func aCameraWhoseRecordingsOverlapGoesInOnce() async throws {
    // Two recordings of the Action 4, with sound: from 0 to 15 s and from 14 to 30 s.
    var session = try await day(seconds: 30, cameras: [(.action4, 15)], sound: true)
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    try await recording("A2.mov", in: session.roots[0], seconds: 16, width: 64, height: 48, sound: true)
    let second = Clip(root: 0, rel: "A2.mov", kind: .action4, duration: 16, width: 64, height: 48, fps: 5, created: nil, hasAudio: true, proxy: nil)
    session.clips.append(second)
    session.pilot?.shots.append(Shot(clip: second.id, source: .action4, begin: 1014))
    var hidden = session
    hidden.hide(.camera(.action4), from: 14, to: 15)
    for edit in [session, hidden] {
        for quality in [Quality.preview, .final] {
            let built = try await build(edit, quality: quality)
            #expect(abs(built.composition.duration.seconds - 30) < 0.01)
            if #available(macOS 15, *) { #expect(valid(built)) }
            #expect(built.placed(at: 10).contains { $0.role == .camera(.action4) })
            #expect(built.placed(at: 20).contains { $0.role == .camera(.action4) })
            #expect(blanks(built).isEmpty)
        }
    }
    #expect(try await !build(hidden, quality: .final).placed(at: 14.5).contains { $0.role == .camera(.action4) })
    // And it can be written out.
    let out = session.roots[0].appendingPathComponent("out.mp4")
    try await export(try await build(hidden, quality: .final), to: out) { _ in }
    #expect(abs(try await AVURLAsset(url: out).load(.duration).seconds - 30) < 0.1)
}

@Test func aPictureHiddenThroughoutIsNotRead() async throws {
    var session = try await day()
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.hide(.osd, from: 0, to: 20)
    // The goggle recording can no longer be read; it is not needed.
    try Data("not a recording".utf8).write(to: session.roots[0].appendingPathComponent("G.mov"))
    for quality in [Quality.preview, .final] {
        let built = try await build(session, quality: quality)
        #expect(Set(built.placed(at: 10).map(\.role)) == [.flight, .camera(.action4)])
    }
}

@Test func aCameraIsShownForMostOfAStretchWhereAnotherIsHidden() async throws {
    // A 30 s flight: the Osmo 360 records for its first 2 s, too short to be shown in all of it.
    var session = try await day(seconds: 30, cameras: [(.action4, 30), (.osmo360, 2)])
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    #expect(try await !build(session, quality: .final).placed(at: 1).contains { $0.role == .camera(.osmo360) })
    // With the Action 4 hidden for the first 3 s, the Osmo 360 has 2 s of those 3, and is shown there.
    session.hide(.camera(.action4), from: 0, to: 3)
    for quality in [Quality.preview, .final] {
        let built = try await build(session, quality: quality)
        #expect(Set(built.placed(at: 1).map(\.role)) == [.flight, .osd, .camera(.osmo360)])
        #expect(Set(built.placed(at: 2.5).map(\.role)) == [.flight, .osd])
        #expect(Set(built.placed(at: 5).map(\.role)) == [.flight, .osd, .camera(.action4)])
        #expect(blanks(built).isEmpty)
    }
}

@Test func theVideoAndTheHideButtonAgreeOnWhereAPictureIsHidden() async throws {
    // The goggle display is hidden from 8 to 15 s, and the Action 4's picture is trimmed to stop just before 15 s.
    var session = try await day()
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.hide(.osd, from: 8, to: 15)
    session.pilot?.shots[0].drop = 20 - 14.9985
    let flight = session.flights[0]
    for quality in [Quality.preview, .final] {
        let built = try await build(session, quality: quality)
        for at in [7.997, 7.9985, 7.9995, 8.0005, 10, 14.998, 14.9986, 14.9988, 14.9992, 14.9995, 15.0005, 17] {
            #expect(built.placed(at: at).contains { $0.role == .osd } == !flight.hides(.osd, at: at), "at \(at)")
        }
    }
}

/// Where each picture is drawn at a moment of the video.
private func places(_ session: Session, at position: Double) async throws -> [Role: CGRect] {
    Dictionary(uniqueKeysWithValues: try await build(session, quality: .final).placed(at: position).map { ($0.role, $0.rect) })
}

@Test func customStartsAsThePresetDrawsEveryPictureTheVideoShowsAtOnce() async throws {
    // One camera takes over from the other: the Action 4 films the first 15 s and the Osmo 360 the rest.
    var handoff = try await day(seconds: 30, cameras: [(.action4, 15), (.osmo360, 15)])
    defer { try? FileManager.default.removeItem(at: handoff.roots[0]) }
    handoff.pilot?.shots[1].begin = 1015
    // The same pictures with both cameras filming throughout: how each preset draws all of them at once.
    var both = try await day(seconds: 30, cameras: [(.action4, 30), (.osmo360, 30)])
    defer { try? FileManager.default.removeItem(at: both.roots[0]) }
    // Side column: each camera has its own place in the column, wherever it films.
    both.layout = .column
    let column = try await places(both, at: 10)
    var custom = handoff
    custom.customise(from: .column)
    #expect(try await places(custom, at: 5) == column.filter { $0.key != .camera(.osmo360) })
    #expect(try await places(custom, at: 20) == column.filter { $0.key != .camera(.action4) })
    // You in front: the Action 4 fills the frame, as when both film. The Osmo 360, which You in front then leaves out,
    // goes where Corners puts it, in front. Corners draws on the flight's 4:3 shape, in the middle of the wide frame.
    both.layout = .pilot
    let pilot = try await places(both, at: 10)
    #expect(pilot[.camera(.action4)] == CGRect(x: 0, y: 0, width: 1, height: 1) && pilot[.camera(.osmo360)] == nil)
    both.layout = .corners
    let corner = try #require(try await places(both, at: 10)[.camera(.osmo360)])
    custom = handoff
    custom.customise(from: .pilot)
    #expect(try await places(custom, at: 5) == pilot)
    let front = try await build(custom, quality: .final).placed(at: 20).last
    #expect(front?.role == .camera(.osmo360))
    #expect(close(front?.rect, CGRect(x: 0.125 + corner.minX * 0.75, y: corner.minY, width: corner.width * 0.75, height: corner.height)))
    // A camera filming 2 s of a 30 s flight is too short to be shown anywhere, so it gets no place, and Custom looks as
    // You in front does throughout: the flight has the frame's height.
    var brief = try await day(seconds: 30, cameras: [(.action4, 2)])
    defer { try? FileManager.default.removeItem(at: brief.roots[0]) }
    brief.layout = .pilot
    let preset = try await build(brief, quality: .final)
    brief.customise(from: .pilot)
    #expect(brief.custom?.contains { $0.role == .camera(.action4) } == false)
    let seeded = try await build(brief, quality: .final)
    for at in [1.0, 15] { #expect(drawn(seeded, at: at) == drawn(preset, at: at), "at \(at)") }
}

@Test func aPictureBroughtToTheFrontIsInFrontAtEveryMoment() async throws {
    var session = try await day()
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    let clip = session.flights[0].clip
    // Custom starts with the goggle display switched off, so it has no place of its own when it is switched on again.
    session.flights[0].osd?.enabled = false
    session.customise(from: .corners)
    session.flights[0].osd?.enabled = true
    // Moved to start 40 ms before a stretch where it is hidden, to the end.
    session.nudge(osdOf: clip, later: 7.96)
    session.hide(.osd, from: 8, to: 20)
    session.bringToFront(try #require(session.custom?.first { $0.role == .flight }))
    let built = try await build(session, quality: .final)
    #expect(built.placed(at: 7.98).contains { $0.role == .osd })
    let behind = stride(from: 0.005, to: built.seconds, by: 0.01).filter { built.placed(at: $0).last?.role != .flight }
    #expect(behind.isEmpty)
}

@Test func aShorterSmallCopyLeavesTheNextRecordingItsFootage() async throws {
    // Two recordings of the Action 4: from 0 to 15 s and from 14 to 30 s. The small copy of the first stops at 13 s.
    var session = try await day(seconds: 30, cameras: [(.action4, 15)], sound: true)
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    try await recording("A2.mov", in: session.roots[0], seconds: 16, width: 64, height: 48, sound: true)
    try await recording("A.LRF", in: session.roots[0], seconds: 13, width: 64, height: 48, sound: true)
    let first = try #require(session.clips.firstIndex { $0.rel == "A.mov" })
    session.clips[first].proxy = "A.LRF"
    let second = Clip(root: 0, rel: "A2.mov", kind: .action4, duration: 16, width: 64, height: 48, fps: 5, created: nil, hasAudio: true, proxy: nil)
    session.clips.append(second)
    session.pilot?.shots.append(Shot(clip: second.id, source: .action4, begin: 1014))
    // The preview shows the second recording from where it starts, as the small copy of the first has stopped by then.
    let built = try await build(session, quality: .preview)
    #expect(!built.placed(at: 13.5).contains { $0.role == .camera(.action4) })
    #expect(built.placed(at: 14.5).contains { $0.role == .camera(.action4) })
    #expect(blanks(built).isEmpty)
    if #available(macOS 15, *) { #expect(valid(built)) }
}

@Test func aHideOfAPictureThatCannotAppearChangesNothing() async throws {
    // A 30 s flight: the Osmo 360 records for its first 2 s, too short to be shown in all of it, and the Action 4
    // records at another time.
    var session = try await day(seconds: 30, cameras: [(.action4, 30), (.osmo360, 2)])
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.pilot?.shots[0].begin = 2000
    // With the goggle display hidden for the first 3 s, the Osmo 360 has 2 s of those 3, and is shown there.
    session.flights[0].hidden = [Hide(picture: .osd, start: 0, end: 3)]
    #expect(try await build(session, quality: .final).placed(at: 1).contains { $0.role == .camera(.osmo360) })
    // Switched off, the goggle display cannot appear, so the hide it kept changes nothing.
    session.flights[0].osd?.enabled = false
    #expect(try await build(session, quality: .final).placed(at: 1).map(\.role) == [.flight])
    // Nor does a hide of the Action 4, which has no recording in the flight.
    session.flights[0].hidden = [Hide(picture: .camera(.action4), start: 0, end: 3)]
    #expect(try await build(session, quality: .final).placed(at: 1).map(\.role) == [.flight])
}

@Test func theVideoAndTheHideButtonAgreeAtTheEndOfAPiece() async throws {
    // The flight is cut from 10.0005 to 12 s, and the goggle display is hidden from 10.0008 s on.
    var session = try await day()
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.flights[0].cuts = [Cut(start: 10.0005, end: 12)]
    session.flights[0].hidden = [Hide(picture: .osd, start: 10.0008, end: 20)]
    let flight = session.flights[0]
    for quality in [Quality.preview, .final] {
        let built = try await build(session, quality: quality)
        // Up to the cut, the video's clock and the flight's are the same.
        for at in [9.99, 9.9996, 9.9999, 10.0, 10.0004] {
            #expect(built.placed(at: at).contains { $0.role == .osd } == !flight.hides(.osd, at: at), "at \(at)")
        }
        #expect(blanks(built).isEmpty)
    }
}

@Test func anUnreadableRecordingTheVideoDoesNotNeedIsLeftOut() async throws {
    // The Osmo 360 films the whole 20 s flight, with sound, and a second recording of it from 5 to 10 s is missing.
    var session = try await day(cameras: [(.osmo360, 20)], sound: true)
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    let missing = Clip(root: 0, rel: "O2.mov", kind: .osmo360, duration: 5, width: 64, height: 48, fps: 5, created: nil, hasAudio: true, proxy: nil)
    session.clips.append(missing)
    session.pilot?.shots.append(Shot(clip: missing.id, source: .osmo360, begin: 1005))
    for quality in [Quality.preview, .final] {
        let built = try await build(session, quality: quality)
        #expect(built.placed(at: 7).contains { $0.role == .camera(.osmo360) })
        #expect(blanks(built).isEmpty)
    }
}

@Test func aHideOfACameraWhoseSmallCopyStopsBeforeTheFlightChangesNothingInThePreview() async throws {
    // The Action 4's 15 s recording ends 1 s into the 20 s flight, but its small copy stops 1 s before the flight starts.
    // The Osmo 360 films from 2 to 3 s and from 10 to 12 s: 3 s in all, enough to be shown in the whole flight.
    var session = try await day(cameras: [(.action4, 15), (.osmo360, 1)])
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    try await recording("A.LRF", in: session.roots[0], seconds: 13, width: 64, height: 48)
    let action = try #require(session.clips.firstIndex { $0.rel == "A.mov" })
    session.clips[action].proxy = "A.LRF"
    session.pilot?.shots[0].begin = 986
    session.pilot?.shots[1].begin = 1002
    try await recording("O2.mov", in: session.roots[0], seconds: 2, width: 64, height: 48)
    let second = Clip(root: 0, rel: "O2.mov", kind: .osmo360, duration: 2, width: 64, height: 48, fps: 5, created: nil, hasAudio: false, proxy: nil)
    session.clips.append(second)
    session.pilot?.shots.append(Shot(clip: second.id, source: .osmo360, begin: 1010))
    // The preview has no Action 4 picture in the flight, so a hide of it from 5 s on changes nothing there.
    session.flights[0].hidden = [Hide(picture: .camera(.action4), start: 5, end: 25)]
    let built = try await build(session, quality: .preview)
    #expect(built.placed(at: 2.5).contains { $0.role == .camera(.osmo360) })
    #expect(built.placed(at: 11).contains { $0.role == .camera(.osmo360) })
    #expect(blanks(built).isEmpty)
}

@Test func aGoggleRecordingWithNoPictureIsAPictureThatCannotAppear() async throws {
    // A 30 s flight: the Osmo 360 records for its first 2 s, and the Action 4 records at another time. The goggle
    // display is hidden for the first 3 s, but its recording has been replaced by one with sound only.
    var session = try await day(seconds: 30, cameras: [(.action4, 30), (.osmo360, 2)])
    defer { try? FileManager.default.removeItem(at: session.roots[0]) }
    session.pilot?.shots[0].begin = 2000
    session.flights[0].hidden = [Hide(picture: .osd, start: 0, end: 3)]
    try FileManager.default.removeItem(at: session.roots[0].appendingPathComponent("G.mov"))
    try await recording("G.mov", in: session.roots[0], seconds: 30, width: 64, height: 36, sound: true, picture: false)
    // So the hide it kept changes nothing: the Osmo 360 is too short to be shown.
    for quality in [Quality.preview, .final] {
        #expect(try await build(session, quality: quality).placed(at: 1).map(\.role) == [.flight])
    }
}
