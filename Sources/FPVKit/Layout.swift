import CoreGraphics
import Foundation

public enum Role: Hashable, Sendable { case flight, osd, camera(Source) }

/// Where one picture sits in the frame: `rect` is in fractions of the frame from its top left.
/// A picture that `cover`s is cropped to fill its area; otherwise it is shown whole.
public struct Placed: Hashable, Sendable {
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
public func arrange(_ layout: Layout, flight: Double, osd: Inset?, cameras: [Inset]) -> (Double, [Placed]) {
    switch layout {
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
