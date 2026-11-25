import Foundation
@testable import FPVKit
import Testing

// A tiny protobuf and MP4 writer, to make recordings that hold exactly what a test needs.

private func varint(_ v: UInt64) -> Data {
    var v = v, out = Data()
    while v >= 0x80 { out.append(UInt8(v & 0x7f) | 0x80); v >>= 7 }
    out.append(UInt8(v))
    return out
}
private func message(_ n: Int, _ body: Data) -> Data { varint(UInt64(n << 3 | 2)) + varint(UInt64(body.count)) + body }
private func number(_ n: Int, _ v: Int) -> Data { varint(UInt64(n << 3)) + varint(UInt64(v)) }
private func float(_ n: Int, _ v: Float) -> Data { varint(UInt64(n << 3 | 5)) + withUnsafeBytes(of: v.bitPattern.littleEndian) { Data($0) } }
private func packed(_ n: Int, _ v: [Float]) -> Data { message(n, v.reduce(Data()) { $0 + withUnsafeBytes(of: $1.bitPattern.littleEndian) { Data($0) } }) }

private func lens(fx: Float, q: [Float], packedTurn: Bool = false) -> Data {
    var d = float(1, fx) + float(2, fx + 1) + float(3, 1920.5) + float(4, 1918.9)
    for (n, k) in zip([5, 6, 7, 8, 15], [Float(0.07), -0.02, 0.017, -0.009, 0.0012]) { d += float(n, k) }
    d += float(10, 3840) + float(11, 3840)
    d += packedTurn ? packed(21, q) : message(28, zip(1...4, q).reduce(Data()) { $0 + float($1.0, $1.1) })
    return d
}

private let slaveTurn: [Float] = [0.0012, -0.0003, 0.7098, -0.7044]
private let masterTurn: [Float] = [0.7090, 0.7052, 0.0007, 0.0060]

private func product(color: Data?, sets: Data, mode: Int? = nil) -> Data {
    let clip = message(8, float(1, 1061.58))
    var stream = color.map { message(4, $0) } ?? Data()
    stream += message(6, sets) + (mode.map { message(7, number(1, $0)) } ?? Data())
    return message(1, clip) + message(2, stream) + message(3, Data([8, 1]))
}

private func box(_ type: String, _ body: Data) -> Data {
    withUnsafeBytes(of: UInt32(body.count + 8).bigEndian) { Data($0) } + Data(type.utf8) + body
}
private func be32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).bigEndian) { Data($0) } }

/// A file laid out as the camera writes it: the samples first, the index last.
private func recording(_ sample: Data) throws -> URL {
    let ftyp = box("ftyp", Data("isom".utf8) + be32(0))
    let mdat = box("mdat", Data(repeating: 0, count: 100) + sample)
    let offset = ftyp.count + 8 + 100
    let video = box("trak", box("mdia", box("minf", box("stbl", box("stsd", be32(0) + be32(1) + box("hvc1", Data(count: 8)))))))
    let stbl = box("stsd", be32(0) + be32(1) + box("djmd", Data(count: 8)))
        + box("stsz", be32(0) + be32(0) + be32(2) + be32(sample.count) + be32(9))
        + box("stsc", be32(0) + be32(1) + be32(1) + be32(1) + be32(1))
        + box("stco", be32(0) + be32(1) + be32(offset))
    let meta = box("trak", box("mdia", box("hdlr", Data(count: 12)) + box("minf", box("stbl", stbl))))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("osmo-\(UUID().uuidString).OSV")
    try (ftyp + mdat + box("moov", box("mvhd", Data(count: 20)) + video + meta)).write(to: url)
    return url
}

@Test func readsTheColourAndLensesOfAnOsmoRecording() throws {
    let sets = message(1, lens(fx: 1049.2, q: slaveTurn)) + message(2, lens(fx: 1046.9, q: masterTurn, packedTurn: true))
    let url = try recording(product(color: number(1, 19), sets: sets))
    defer { try? FileManager.default.removeItem(at: url) }
    let meta = try #require(readOsmo(url))
    #expect(meta.color == .dLogM)
    let rig = try #require(meta.rig)
    #expect(rig.lenses.count == 2 && rig.frame == 3840)
    #expect(abs(rig.digitalFocalLength! - 1061.58) < 0.01)
    #expect(abs(rig.lenses[0].fx - 1049.2) < 0.01 && abs(rig.lenses[1].fy - 1047.9) < 0.01)
    #expect(abs(rig.lenses[0].k[4] - 0.0012) < 1e-6)
    // The back lens looks along -Y, the front one along +Y, and both pictures have the ground at the bottom.
    #expect(rig.lenses[0].axis[1] < -0.999 && rig.lenses[1].axis[1] > 0.999)
    #expect(rig.lenses.allSatisfy { $0.down[2] < -0.999 })
}

@Test func anEmptyColourModeIsNormalAndMissingLensSetsFallBack() {
    // Lens protection asks for set 5/6, which the camera left empty, so the usual set is used.
    let sets = message(1, lens(fx: 1000, q: slaveTurn)) + message(2, lens(fx: 1000, q: masterTurn)) + message(5, Data()) + message(6, Data())
    let meta = parseMeta(product(color: Data(), sets: sets, mode: 1))
    #expect(meta?.color == .normal)
    #expect(meta?.rig?.lenses[0].fx == 1000)
    #expect(parseMeta(product(color: number(1, 9), sets: Data()))?.rig == nil)
    #expect(parseMeta(product(color: number(1, 9), sets: Data()))?.color == .hlg)
    #expect(parseMeta(Data([0xff])) == nil)
}

@Test func theIdealRigLooksBothWays() {
    let (back, front) = (Rig.ideal.lenses[0], Rig.ideal.lenses[1])
    #expect(abs(back.axis[1] + 1) < 1e-9 && abs(front.axis[1] - 1) < 1e-9)
    #expect(abs(back.down[2] + 1) < 1e-9 && abs(front.down[2] + 1) < 1e-9)
}

@Test func lensPicturesAreScaledByTheirRecordingMode() {
    var rig = Rig.ideal
    rig.digitalFocalLength = 1061.58
    rig.lenses = rig.lenses.map { var l = $0; (l.fx, l.fy) = (1048, 1048); return l }
    #expect(rig.scale(side: 3840) == 1)
    #expect(abs(rig.scale(side: 3000) - 0.794492) < 1e-6)
    #expect(rig.scale(side: 1024) == 1024.0 / 3840) // the small copy of an 8K recording
    rig.digitalFocalLength = 829.36
    #expect(rig.scale(side: 1024) == 1024.0 / 3776) // and of a 6K one
}
