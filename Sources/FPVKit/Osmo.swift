import Foundation

// What the Osmo 360 writes about itself in its recordings: how it recorded colour, and how its two
// lenses are made and pointed. It is in a "djmd" metadata track, one protobuf message per frame;
// the first holds everything used here. The layout follows OpenOSV (Apache-2.0), docs/FORMAT.md
// and proto/dvtm_osmo360.proto.

/// How the camera recorded colour.
public enum ColorMode: Codable, Hashable, Sendable {
    case normal, hlg, dLogM, other(Int)

    init(_ value: Int) {
        switch value {
        case 0: self = .normal
        case 9: self = .hlg
        case 19: self = .dLogM
        default: self = .other(value)
        }
    }
}

/// One lens as the camera measured it, in pixels of its calibration frame. The lens model is
/// Kannala-Brandt with five terms, and `q` (w, x, y, z) turns a direction on the camera's body
/// into the same direction seen from the lens.
public struct LensCalibration: Codable, Hashable, Sendable {
    public var fx, fy, cx, cy: Double
    public var k: [Double]
    public var q: [Double]
}

/// Both lenses: the one on the back of the camera (its first video track, the left of the small
/// copy) and then the one on the front. On the body X is right, Y is where the front lens looks
/// and Z is up.
public struct Rig: Codable, Hashable, Sendable {
    public var lenses: [LensCalibration]
    /// How many pixels across the calibration frame is.
    public var frame: Double
    /// The focal length the full recording is drawn at, which tells a small copy's scale.
    public var digitalFocalLength: Double?

    /// Two perfect 190-degree lenses back to back, for a recording that says nothing.
    public static let ideal: Rig = {
        let h = 0.5.squareRoot(), f = 1920 / rad(95)
        func lens(_ q: [Double]) -> LensCalibration { LensCalibration(fx: f, fy: f, cx: 1920, cy: 1920, k: [0, 0, 0, 0, 0], q: q) }
        return Rig(lenses: [lens([0, 0, h, -h]), lens([h, h, 0, 0])], frame: 3840)
    }()
}

/// What an Osmo 360 recording says about itself. Either may be missing.
public struct OsmoMeta: Sendable {
    public var color: ColorMode?
    public var rig: Rig?
}

/// Read the first metadata sample of an Osmo 360 recording (.OSV or .LRF). Nil when there is none.
public func readOsmo(_ url: URL) -> OsmoMeta? {
    guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? file.close() }
    func read(_ at: UInt64, _ count: Int) -> Data? {
        guard (try? file.seek(toOffset: at)) != nil, let data = try? file.read(upToCount: count), data.count == count else { return nil }
        return data
    }
    // The index of the movie is usually at the end, after gigabytes of pictures, so it is found box by box.
    let end = (try? file.seekToEnd()) ?? 0
    var at: UInt64 = 0
    while at + 8 <= end, let head = read(at, 16) ?? read(at, 8) {
        var size = UInt64(head.u32(0)), skip: UInt64 = 8
        if size == 1, head.count >= 16 { (size, skip) = (head.u64(8), 16) } else if size == 0 { size = end - at }
        guard size >= skip else { return nil }
        if head.type(4) == "moov" {
            guard size < 256 << 20, let moov = read(at + skip, Int(size - skip)),
                  let (offset, count) = firstSample(moov, of: "djmd"), let sample = read(offset, count) else { return nil }
            return parseMeta(sample)
        }
        at += size
    }
    return nil
}

/// Where the first sample of the first track whose samples are `format` is, from the movie's index.
private func firstSample(_ moov: Data, of format: String) -> (UInt64, Int)? {
    for trak in boxes(moov) where trak.0 == "trak" {
        guard let stbl = child(trak.1, "mdia", "minf", "stbl"), let stsd = child(stbl, "stsd"), stsd.count >= 16,
              stsd.type(12) == format, let stsz = child(stbl, "stsz"), stsz.count >= 12 else { continue }
        let fixed = Int(stsz.u32(4))
        guard let size = fixed > 0 ? fixed : stsz.count >= 16 ? Int(stsz.u32(12)) : nil, size > 0 else { continue }
        if let stco = child(stbl, "stco"), stco.count >= 12, stco.u32(4) > 0 { return (UInt64(stco.u32(8)), size) }
        if let co64 = child(stbl, "co64"), co64.count >= 16, co64.u32(4) > 0 { return (co64.u64(8), size) }
    }
    return nil
}

/// The boxes directly inside `data`, as (type, contents).
private func boxes(_ data: Data) -> [(String, Data)] {
    var out: [(String, Data)] = []
    var at = 0
    while at + 8 <= data.count {
        var size = Int(data.u32(at)), skip = 8
        if size == 1, at + 16 <= data.count { (size, skip) = (Int(clamping: data.u64(at + 8)), 16) } else if size == 0 { size = data.count - at }
        guard size >= skip, at + size <= data.count else { break }
        out.append((data.type(at + 4), data.subdata(in: (data.startIndex + at + skip)..<(data.startIndex + at + size))))
        at += size
    }
    return out
}

private func child(_ data: Data, _ path: String...) -> Data? {
    path.reduce(Optional(data)) { inside, type in inside.flatMap { boxes($0).first { $0.0 == type }?.1 } }
}

private extension Data {
    func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(self[startIndex + at + $1]) } }
    func u64(_ at: Int) -> UInt64 { UInt64(u32(at)) << 32 | UInt64(u32(at + 4)) }
    func type(_ at: Int) -> String { String(decoding: self[(startIndex + at)..<(startIndex + at + 4)], as: UTF8.self) }
}

// MARK: - The metadata message

/// The fields of one protobuf message by number. Only what is needed is read from it.
private struct Proto {
    enum Value { case varint(UInt64), fixed32(UInt32), fixed64(UInt64), bytes(Data) }
    var fields: [Int: [Value]] = [:]

    init?(_ data: Data) {
        var at = data.startIndex
        func varint() -> UInt64? {
            var value: UInt64 = 0, shift: UInt64 = 0
            while at < data.endIndex, shift < 64 {
                let byte = data[at]
                at += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            return nil
        }
        func take(_ n: Int) -> Data? {
            guard n >= 0, data.endIndex - at >= n else { return nil }
            defer { at += n }
            return data[at..<(at + n)]
        }
        while at < data.endIndex {
            guard let key = varint(), key >> 3 > 0 else { return nil }
            let value: Value
            switch key & 7 {
            case 0: guard let v = varint() else { return nil }; value = .varint(v)
            case 1: guard let b = take(8) else { return nil }; value = .fixed64(b.reversed().reduce(0) { $0 << 8 | UInt64($1) })
            case 2: guard let n = varint(), let b = take(Int(clamping: n)) else { return nil }; value = .bytes(Data(b))
            case 5: guard let b = take(4) else { return nil }; value = .fixed32(b.reversed().reduce(0) { $0 << 8 | UInt32($1) })
            default: return nil
            }
            fields[Int(key >> 3), default: []].append(value)
        }
    }

    func message(_ n: Int) -> Proto? {
        guard case .bytes(let b)? = fields[n]?.first else { return nil }
        return Proto(b)
    }
    func int(_ n: Int) -> Int? {
        guard case .varint(let v)? = fields[n]?.first else { return nil }
        return Int(truncatingIfNeeded: v)
    }
    func float(_ n: Int) -> Double? {
        guard case .fixed32(let v)? = fields[n]?.first else { return nil }
        return Double(Float(bitPattern: v))
    }
    /// A repeated float, written packed or one by one.
    func floats(_ n: Int) -> [Double] {
        (fields[n] ?? []).flatMap { value -> [Double] in
            switch value {
            case .fixed32(let v): return [Double(Float(bitPattern: v))]
            case .bytes(let b) where b.count % 4 == 0:
                return stride(from: 0, to: b.count, by: 4).map { i in
                    Double(Float(bitPattern: b[(b.startIndex + i)..<(b.startIndex + i + 4)].reversed().reduce(0) { $0 << 8 | UInt32($1) }))
                }
            default: return []
            }
        }
    }
}

/// The colour and the lenses from one `ProductMeta` message (1 ClipMeta, 2 StreamMeta).
func parseMeta(_ data: Data) -> OsmoMeta? {
    guard let product = Proto(data) else { return nil }
    let stream = product.message(2)
    // proto3 leaves out a value of 0, so a colour mode with nothing in it is Normal.
    let color = stream?.message(4).map { ColorMode($0.int(1) ?? 0) }
    var rig: Rig?
    if let stream, let sets = stream.message(6) {
        // The lens protection setting picks the set the camera measured for it, if it measured one.
        let preferred = [0: 1, 1: 5, 2: 9][stream.message(7)?.int(1) ?? 0] ?? 1
        for first in [preferred, 1, 11] {
            if let slave = sets.message(first).flatMap(lens), let master = sets.message(first + 1).flatMap(lens) {
                let frame = sets.message(first)?.float(10) ?? 3840
                rig = Rig(lenses: [slave, master], frame: frame > 0 ? frame : 3840,
                          digitalFocalLength: product.message(1)?.message(8)?.float(1))
                break
            }
        }
    }
    return color == nil && rig == nil ? nil : OsmoMeta(color: color, rig: rig)
}

/// One `DewarpParams`, or nil for a set the camera left empty.
private func lens(_ p: Proto) -> LensCalibration? {
    guard let fx = p.float(1), let fy = p.float(2), fx > 0, fy > 0 else { return nil }
    let turn = p.message(28).map { q in (1...4).map { q.float($0) ?? 0 } } ?? p.floats(21)
    let length = turn.count == 4 ? turn.reduce(0) { $0 + $1 * $1 }.squareRoot() : 0
    guard length > 0.5 else { return nil }
    return LensCalibration(fx: fx, fy: fy, cx: p.float(3) ?? 0, cy: p.float(4) ?? 0,
                           k: [5, 6, 7, 8, 15].map { p.float($0) ?? 0 }, q: turn.map { $0 / length })
}

// MARK: - Geometry

extension LensCalibration {
    /// The rotation from the body to the lens, as rows: the lens's right, down and forward on the body.
    var rows: [[Double]] {
        let (w, x, y, z) = (q[0], q[1], q[2], q[3])
        return [[1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)],
                [2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)],
                [2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)]]
    }
    /// Where the lens looks, and which way is down in its picture, on the body.
    public var axis: [Double] { rows[2] }
    public var down: [Double] { rows[1] }
}

extension Rig {
    /// How many pixels of a recorded lens picture `side` pixels across one calibration pixel is. The
    /// pictures are the middle of the calibration frame, scaled; the rules are OpenOSV's
    /// (src/osv/geom/StreamScaling.cpp), measured on real recordings.
    func scale(side: Double) -> Double {
        let fx = lenses.reduce(0) { $0 + ($1.fx + $1.fy) / 2 } / Double(lenses.count)
        let ratio = digitalFocalLength.map { $0 / fx }
        if abs(side - frame) < 1 { return 1 }                     // 8K: the whole frame
        if side == 3000, frame == 3840 { return 3000 / 3776 }     // 6K: the middle 3776 pixels
        if side == 1024, frame == 3840 {                          // half of the small copy
            return 1024 / ((0.97...1.05).contains(ratio ?? 0) ? 3840 : 3776)
        }
        // Another size: its own focal length against the calibration's, unless that names a larger parent.
        if let dfl = digitalFocalLength, let ratio, ratio > 0, dfl / (829.3612 / 3000) < 1.4 * side { return ratio }
        return side / min(3776, frame)
    }
}
