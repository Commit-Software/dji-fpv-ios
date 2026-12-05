import CoreGraphics
import Foundation

public enum Role: Hashable, Sendable {
    case flight, osd, camera(Source)
    public var name: String {
        switch self {
        case .flight: "Flight"
        case .osd: "Goggles"
        case .camera(let source): source.name
        }
    }
}

extension Role: Codable {
    /// Saved as its name: "flight", "osd", or the camera's.
    public init(from decoder: Decoder) throws {
        if try decoder.singleValueContainer().decode(String.self) == "flight" { self = .flight; return }
        switch try Overlay(from: decoder) {
        case .osd: self = .osd
        case .camera(let source): self = .camera(source)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .flight:
            var saved = encoder.singleValueContainer()
            try saved.encode("flight")
        case .osd: try Overlay.osd.encode(to: encoder)
        case .camera(let source): try Overlay.camera(source).encode(to: encoder)
        }
    }
}

/// Where one picture sits in the frame: `rect` is in fractions of the frame from its top left.
/// A picture that `cover`s is cropped to fill its area; otherwise it is shown whole.
public struct Placed: Codable, Hashable, Sendable {
    public var role: Role
    public var rect: CGRect
    public var cover: Bool
    public var order: Int
}

public struct Inset: Sendable {
    public var role: Role
    public var aspect: Double
    public var corner: Corner
    public var size: Double
    public init(role: Role, aspect: Double, corner: Corner, size: Double) {
        (self.role, self.aspect, self.corner, self.size) = (role, aspect, corner, size)
    }
}

public let wideCanvas = 16.0 / 9.0
let column = 0.25 // width of the side column, as a fraction of the frame
let tallest = 0.75 // a camera's area in the column is never taller than this much of the frame
let smallFlight = 0.4 // width of the flight when the pilot is the main picture
let smallOsd = 0.3
let edge = 0.02 // gap to the frame's edge, as a fraction of its width

/// Give each picture its place in the frame. Returns the frame's shape and the pictures, back to front.
///
/// corners: the flight fills the frame and the others float over its corners.
/// column:  the flight on the left, whole; the goggle display and the cameras in a column on the right.
/// pilot:   the first camera fills the frame; the flight and the goggle display sit small at the bottom.
///          Where no camera was running the flight has the frame to itself.
/// custom:  each picture where it was put by hand (`custom`), on a wide frame. One that has not been put
///          anywhere yet goes where Corners puts it, in front of the rest.
public func arrange(_ layout: Layout, flight: Double, osd: Inset?, cameras: [Inset], custom: [Placed] = []) -> (Double, [Placed]) {
    switch layout {
    case .custom:
        let front = (custom.map(\.order).max() ?? 0) + 1
        let placed = onWide(.corners, flight: flight, osd: osd, cameras: cameras).map { p in
            custom.first { $0.role == p.role } ?? Placed(role: p.role, rect: p.rect, cover: p.cover, order: front + p.order)
        }
        return (wideCanvas, placed.sorted { $0.order < $1.order })
    case .corners:
        var placed = [Placed(role: .flight, rect: CGRect(x: 0, y: 0, width: 1, height: 1), cover: false, order: 0)]
        for (inset, gap) in cameras.map({ ($0, edge) }) + (osd.map { [($0, 0.0)] } ?? []) {
            let w = inset.size, h = w * flight / inset.aspect
            let left = inset.corner == .tl || inset.corner == .bl, top = inset.corner == .tl || inset.corner == .tr
            placed.append(Placed(role: inset.role, rect: CGRect(x: left ? gap : 1 - w - gap, y: top ? gap * flight : 1 - h - gap * flight,
                                                                width: w, height: h), cover: true, order: placed.count))
        }
        return (flight, placed)
    case .column:
        // The flight is shown whole in the space left of the column.
        let room = (1 - column) * wideCanvas
        let w = min(1 - column, (1 - column) * flight / room), h = min(1, room / flight)
        var placed = [Placed(role: .flight, rect: CGRect(x: (1 - column - w) / 2, y: (1 - h) / 2, width: w, height: h), cover: false, order: 0)]
        var heights = (osd.map { [$0] } ?? []).map { min(1, column * wideCanvas / $0.aspect) }
        let share = cameras.isEmpty ? 0 : min(tallest, (1 - heights.reduce(0, +)) / Double(cameras.count))
        heights += cameras.map { _ in share }
        var top = (1 - heights.reduce(0, +)) / 2
        for (inset, height) in zip((osd.map { [$0] } ?? []) + cameras, heights) {
            placed.append(Placed(role: inset.role, rect: CGRect(x: 1 - column, y: top, width: column, height: height), cover: true, order: placed.count))
            top += height
        }
        return (wideCanvas, placed)
    case .pilot:
        guard let front = cameras.first else {
            let w = min(1, flight / wideCanvas)
            return (wideCanvas, [Placed(role: .flight, rect: CGRect(x: (1 - w) / 2, y: 0, width: w, height: 1), cover: false, order: 0)]
                + (osd.map { o in
                    let h = smallOsd * wideCanvas / o.aspect
                    return [Placed(role: .osd, rect: CGRect(x: edge, y: 1 - h - edge * wideCanvas, width: smallOsd, height: h), cover: true, order: 1)]
                } ?? []))
        }
        var placed = [Placed(role: front.role, rect: CGRect(x: 0, y: 0, width: 1, height: 1), cover: true, order: 0)]
        let tall = smallFlight * wideCanvas / flight
        placed.append(Placed(role: .flight, rect: CGRect(x: 1 - smallFlight - edge, y: 1 - tall - edge * wideCanvas, width: smallFlight, height: tall),
                             cover: false, order: 1))
        if let osd {
            let h = smallOsd * wideCanvas / osd.aspect
            placed.append(Placed(role: .osd, rect: CGRect(x: edge, y: 1 - h - edge * wideCanvas, width: smallOsd, height: h), cover: true, order: 2))
        }
        return (wideCanvas, placed)
    }
}

/// A layout's places on the wide frame. A layout drawn on the flight's own shape sits in the middle of the
/// wide frame, as big as fits, so each picture keeps its shape and its place over the flight.
func onWide(_ layout: Layout, flight: Double, osd: Inset?, cameras: [Inset], custom: [Placed] = []) -> [Placed] {
    let (shape, placed) = arrange(layout, flight: flight, osd: osd, cameras: cameras, custom: custom)
    let (w, h) = shape > wideCanvas ? (1, wideCanvas / shape) : (shape / wideCanvas, 1)
    return placed.map { p in
        var p = p
        p.rect = CGRect(x: (1 - w) / 2 + p.rect.minX * w, y: (1 - h) / 2 + p.rect.minY * h, width: p.rect.width * w, height: p.rect.height * h)
        return p
    }
}

// MARK: Putting a picture somewhere by hand

/// Where on the frame, across and down, a picture settles when it comes near: the edges and the middle.
let frameLines = [0.0, 0.5, 1.0]
/// A picture is never made narrower than this, as a fraction of the frame.
let smallest = 0.08

/// Where a picture dragged to `rect` settles: an edge or its middle that comes within `reach` of an edge or
/// the middle of the frame goes onto it, and the picture stays inside the frame.
public func settle(_ rect: CGRect, reach: CGSize) -> CGRect {
    func nudge(_ marks: [Double], _ reach: Double) -> Double {
        marks.flatMap { m in frameLines.map { $0 - m } }.filter { abs($0) <= reach }.min { abs($0) < abs($1) } ?? 0
    }
    let moved = rect.offsetBy(dx: nudge([rect.minX, rect.midX, rect.maxX], reach.width), dy: nudge([rect.minY, rect.midY, rect.maxY], reach.height))
    return moved.offsetBy(dx: min(max(moved.minX, 0), max(0, 1 - moved.width)) - moved.minX,
                          dy: min(max(moved.minY, 0), max(0, 1 - moved.height)) - moved.minY)
}

/// A picture made bigger or smaller by dragging its `corner` to `point`, keeping its shape: the opposite corner
/// stays put and the picture fits the frame. The dragged corner settles on a line of the frame within `reach`.
public func resized(_ rect: CGRect, corner: Corner, to point: CGPoint, reach: CGSize) -> CGRect {
    let shape = Double(rect.width / rect.height)
    let left = corner == .tl || corner == .bl, top = corner == .tl || corner == .tr
    // The corner that stays put, and how wide the picture is with its dragged corner across or down at a line.
    let (x, y) = (Double(left ? rect.maxX : rect.minX), Double(top ? rect.maxY : rect.minY))
    func across(_ to: Double) -> Double { left ? x - to : to - x }
    func down(_ to: Double) -> Double { (top ? y - to : to - y) * shape }
    var width = max(across(Double(point.x)), down(Double(point.y)))
    let lines = frameLines.map(across).filter { abs($0 - width) <= Double(reach.width) }
        + frameLines.map(down).filter { abs($0 - width) <= Double(reach.height) * shape }
    if let line = lines.filter({ $0 > 0 }).min(by: { abs($0 - width) < abs($1 - width) }) { width = line }
    let room = min(across(left ? 0 : 1), down(top ? 0 : 1))
    width = min(room, max(min(smallest, room), width))
    let height = width / shape
    return CGRect(x: left ? x - width : x, y: top ? y - height : y, width: width, height: height)
}
