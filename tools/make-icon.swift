// Draws the app icon: `swift tools/make-icon.swift App/Assets.xcassets/AppIcon.appiconset/icon.png`
import AppKit
import CoreGraphics

let size = 1024.0
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let c = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, a])! }

// Background: deep blue to teal, lighter at the top.
let bg = CGGradient(colorsSpace: space, colors: [rgb(0.05, 0.42, 0.62), rgb(0.04, 0.10, 0.26)] as CFArray, locations: [0, 1])!
c.drawLinearGradient(bg, start: CGPoint(x: 0, y: size), end: CGPoint(x: size, y: 0), options: [])

// Picture-in-picture inset, bottom right, like a camera corner in the edit.
let inset = CGRect(x: 640, y: 110, width: 280, height: 200)
c.setFillColor(rgb(1, 1, 1, 0.14))
c.addPath(CGPath(roundedRect: inset, cornerWidth: 36, cornerHeight: 36, transform: nil)); c.fillPath()
c.setStrokeColor(rgb(1, 1, 1, 0.85)); c.setLineWidth(14)
c.addPath(CGPath(roundedRect: inset, cornerWidth: 36, cornerHeight: 36, transform: nil)); c.strokePath()
// Play mark inside it.
c.setFillColor(rgb(1, 1, 1, 0.95))
c.move(to: CGPoint(x: 750, y: 165)); c.addLine(to: CGPoint(x: 750, y: 255)); c.addLine(to: CGPoint(x: 828, y: 210)); c.closePath(); c.fillPath()

// The quad, seen from above.
let center = CGPoint(x: 440, y: 600)
let reach = 170.0
let motors = [(-1.0, 1.0), (1.0, 1.0), (-1.0, -1.0), (1.0, -1.0)].map { CGPoint(x: center.x + $0.0 * reach, y: center.y + $0.1 * reach) }
c.setStrokeColor(rgb(1, 1, 1)); c.setLineCap(.round); c.setLineWidth(36)
for m in motors { c.move(to: center); c.addLine(to: m) }
c.strokePath()
for m in motors {
    // Prop guard ring and disc.
    c.setFillColor(rgb(1, 1, 1, 0.16)); c.fillEllipse(in: CGRect(x: m.x - 108, y: m.y - 108, width: 216, height: 216))
    c.setStrokeColor(rgb(1, 1, 1)); c.setLineWidth(18); c.strokeEllipse(in: CGRect(x: m.x - 108, y: m.y - 108, width: 216, height: 216))
    c.setFillColor(rgb(1, 1, 1)); c.fillEllipse(in: CGRect(x: m.x - 30, y: m.y - 30, width: 60, height: 60))
}
// Body with a red recording light.
c.setFillColor(rgb(1, 1, 1))
c.addPath(CGPath(roundedRect: CGRect(x: center.x - 72, y: center.y - 92, width: 144, height: 184), cornerWidth: 46, cornerHeight: 46, transform: nil)); c.fillPath()
c.setFillColor(rgb(0.95, 0.22, 0.22)); c.fillEllipse(in: CGRect(x: center.x - 28, y: center.y + 18, width: 56, height: 56))

let rep = NSBitmapImageRep(cgImage: c.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote", out)
