import CoreImage
import Foundation
@testable import FPVKit
import ImageIO
import Testing

// Checks against real recordings, which are not kept here. They run when FPV_OSMO names a D-Log M
// .OSV and FPV_OSMO_LOOK a 1440x720 picture of its back lens from another tool, untouched on the left
// and through the same .cube on the right. FPV_OSMO_AT is the moment (20.03 picks the frame below):
//   ffmpeg -ss 20 -i clip.OSV -filter_complex "[0:0]scale=720:720:in_range=tv:in_color_matrix=bt709:flags=area,
//     format=rgb48le,split[a][b];[b]lut3d=file=look.cube[c];[a][c]hstack,format=rgb24[out]" -map "[out]" -frames:v 1 -update 1 look.png
// A JPEG will not do: its own noise, stretched by the correction, is about 3 levels.

private let footage = ProcessInfo.processInfo.environment

@Test(.enabled(if: footage["FPV_OSMO_LOOK"] != nil))
func dLogMLooksAsAnotherToolMakesIt() async throws {
    let at = Double(footage["FPV_OSMO_AT"] ?? "") ?? 20.03
    let moment = try #require(await sphere(URL(fileURLWithPath: footage["FPV_OSMO"]!), at: at, rig: .ideal, color: .dLogM))
    let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: footage["FPV_OSMO_LOOK"]!) as CFURL, nil))
    let reference = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let side = reference.height
    let recorded = CIImage(cvPixelBuffer: moment.frames[0], options: [.colorSpace: NSNull()])
    let small = recorded.transformed(by: CGAffineTransform(scaleX: CGFloat(side) / recorded.extent.width, y: CGFloat(side) / recorded.extent.height),
                                     highQualityDownsample: true)
    // The other tool's own uncorrected half, corrected here: the same pixels in, so only the correction differs.
    let theirs = CIImage(cgImage: reference.cropping(to: CGRect(x: 0, y: 0, width: side, height: side))!, options: [.colorSpace: NSNull()])
    for (name, image, column, colors) in [("as recorded", small, 0, nil), ("corrected", graded(small), side, Compositor.colors),
                                          ("their recorded half corrected", graded(theirs), side, Compositor.colors)] {
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        Compositor.context.render(image, toBitmap: &pixels, rowBytes: side * 4, bounds: CGRect(x: 0, y: 0, width: side, height: side),
                                  format: .RGBA8, colorSpace: colors)
        let (difference, bias) = compare(pixels, reference, column: column, side: side)
        print("D-Log M \(name), on the lens picture (of 255): mean difference", difference.map { String(format: "%.2f", $0) },
              "mean bias", bias.map { String(format: "%+.2f", $0) })
        #expect(difference.allSatisfy { $0 < 3 } && bias.allSatisfy { abs($0) < 1 })
    }
}

/// The mean difference per channel between `pixels` and the square of `reference` from `column`, inside the
/// round lens picture, and the mean of the signed difference (how much lighter `pixels` is).
private func compare(_ pixels: [UInt8], _ reference: CGImage, column: Int, side: Int) -> ([Double], [Double]) {
    let data = reference.dataProvider!.data! as Data
    let (step, row) = (reference.bitsPerPixel / 8, reference.bytesPerRow)
    var sum = [0.0, 0.0, 0.0], signed = [0.0, 0.0, 0.0], count = 0.0
    let r = Double(side) * 0.45
    for y in 0..<side {
        for x in 0..<side where hypot(Double(x) - Double(side) / 2, Double(y) - Double(side) / 2) < r {
            let mine = (y * side + x) * 4, theirs = y * row + (column + x) * step
            for c in 0..<3 {
                let d = Double(pixels[mine + c]) - Double(data[theirs + c])
                (sum[c], signed[c]) = (sum[c] + abs(d), signed[c] + d)
            }
            count += 1
        }
    }
    return (sum.map { $0 / count }, signed.map { $0 / count })
}

// Each lens alone, unrolled into the panorama, compared where both see fully (within 3.5 degrees of the
// seam, away from the poles). On a recording whose seam sees things a few metres off or more, the
// camera's own calibration should line them up better than the same
// calibration turned a degree either way, or read the other way round.
@Test(.enabled(if: footage["FPV_OSMO"] != nil))
func theLensesMeetAtTheSeam() async throws {
    let url = URL(fileURLWithPath: footage["FPV_OSMO"]!)
    let rig = try #require(readOsmo(url)?.rig)
    let moment = try #require(await sphere(url, at: 20, rig: rig, color: nil))
    let pictures = moment.frames.map { CIImage(cvPixelBuffer: $0) }
    let lenses = pictures.count == 2 ? pictures.map { ($0, $0.extent) }
        : [0, 1].map { i in (pictures[0], pictures[0].extent.divided(atDistance: pictures[0].extent.width / 2, from: .minXEdge).slice.offsetBy(dx: CGFloat(i) * pictures[0].extent.width / 2, dy: 0)) }
    let (wide, tall) = (1440, 720)
    func mismatch(_ rig: Rig) -> Double {
        let alone = (0..<2).map { i -> [UInt8] in
            var one = rig
            one.lenses = [rig.lenses[i]]
            var pixels = [UInt8](repeating: 0, count: wide * tall * 4)
            Compositor.context.render(stitch([lenses[i]], rig: one, projection: .panorama, size: CGSize(width: wide, height: tall)), toBitmap: &pixels,
                                      rowBytes: wide * 4, bounds: CGRect(x: 0, y: 0, width: wide, height: tall), format: .RGBA8, colorSpace: Compositor.colors)
            return pixels
        }
        var sum = 0.0, count = 0.0
        for y in 0..<tall {
            let lat = .pi / 2 - (Double(y) + 0.5) / Double(tall) * .pi
            guard abs(lat) < rad(45) else { continue }
            for x in 0..<wide {
                let lon = (Double(x) + 0.5) / Double(wide) * 2 * .pi - .pi
                guard abs(deg(acos(cos(lon) * cos(lat))) - 90) < 3.5 else { continue }
                // Core Image counts rows up from the bottom.
                let i = ((tall - 1 - y) * wide + x) * 4
                for c in 0..<3 { sum += abs(Double(alone[0][i + c]) - Double(alone[1][i + c])) }
                count += 3
            }
        }
        return sum / count
    }
    func turned(_ degrees: Double) -> Rig {
        var out = rig
        let (h, q) = (rad(degrees) / 2, rig.lenses[1].q)
        // The front lens turned about the body's up.
        out.lenses[1].q = [q[0] * cos(h) - q[3] * sin(h), q[1] * cos(h) + q[2] * sin(h), q[2] * cos(h) - q[1] * sin(h), q[3] * cos(h) + q[0] * sin(h)]
        return out
    }
    var transposed = rig
    transposed.lenses = rig.lenses.map { var l = $0; l.q = [l.q[0], -l.q[1], -l.q[2], -l.q[3]]; return l }
    let calibrated = mismatch(rig)
    let others = [("turned 1° left", mismatch(turned(-1))), ("turned 1° right", mismatch(turned(1))), ("read the other way round", mismatch(transposed))]
    print("Seam mismatch (of 255): calibrated", String(format: "%.2f", calibrated), others.map { "\($0.0) \(String(format: "%.2f", $0.1))" })
    #expect(others.allSatisfy { calibrated < $0.1 })
}
