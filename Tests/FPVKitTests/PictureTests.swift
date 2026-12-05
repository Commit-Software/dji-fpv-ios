import AVFoundation
import CoreGraphics
@testable import FPVKit
import Testing

// Which pictures the video shows, and where: hiding one for a while, and placing each by hand.

/// A short grey recording, for putting a video together without real footage.
private func recording(_ name: String, in folder: URL, seconds: Int, width: Int, height: Int) async throws {
    let writer = try AVAssetWriter(outputURL: folder.appendingPathComponent(name), fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: width, AVVideoHeightKey: height])
    let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for i in 0..<(seconds * 5) {
        while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, frames.pixelBufferPool!, &buffer)
        frames.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 5))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
    await writer.finishWriting()
}

/// A day of twenty seconds of flying with the goggle display and a camera on the pilot running the whole time.
private func day() async throws -> Session {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fpv-pictures-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try await recording("F.mov", in: folder, seconds: 20, width: 64, height: 48)
    try await recording("G.mov", in: folder, seconds: 20, width: 64, height: 36)
    try await recording("A.mov", in: folder, seconds: 20, width: 64, height: 48)
    let quad = Clip(root: 0, rel: "F.mov", kind: .flight, duration: 20, width: 64, height: 48, fps: 5, created: Date(timeIntervalSince1970: 1000), hasAudio: false, proxy: nil)
    let goggles = Clip(root: 0, rel: "G.mov", kind: .goggles, duration: 20, width: 64, height: 36, fps: 5, created: nil, hasAudio: false, proxy: nil)
    let camera = Clip(root: 0, rel: "A.mov", kind: .action4, duration: 20, width: 64, height: 48, fps: 5, created: nil, hasAudio: false, proxy: nil)
    var flight = Flight(clip: quad.id, start: 0, end: 20, keep: true)
    flight.osd = Osd(clip: goggles.id, offset: 0, autoOffset: 0, score: 1)
    var session = Session(id: "t", name: "t", created: Date(timeIntervalSince1970: 0), clips: [quad, goggles, camera], flights: [flight],
                          pilot: Pilot(shift: 0, autoShift: 0, slack: 0, placed: "clock", shots: [Shot(clip: camera.id, source: .action4, begin: 1000)],
                                       views: [Source.action4.rawValue: CameraView(corner: .bl)]), layout: .corners)
    session.roots = [folder]
    return session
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
