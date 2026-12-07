// Draws the app icon and writes every size the asset catalog needs.
//
//     swift MakeAppIcon.swift <path to AppIcon.appiconset>
//
// The picture: two overlapping video frames on a dark plate, the front one marked as the keeper.
import AppKit
import Foundation

func drawIcon(size: Int) -> CGImage? {
    let s = CGFloat(size)
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .high
    func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
    func gradient(_ colors: [CGColor]) -> CGGradient {
        CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil)!
    }

    // The plate: the standard macOS icon shape, 824 of 1024 points, with a soft shadow.
    let plate = CGRect(x: s * 100 / 1024, y: s * 100 / 1024, width: s * 824 / 1024, height: s * 824 / 1024)
    let platePath = CGPath(roundedRect: plate, cornerWidth: plate.width * 0.2237, cornerHeight: plate.width * 0.2237, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: color(0x000000, 0.35))
    context.addPath(platePath)
    context.setFillColor(color(0x1B2230))
    context.fillPath()
    context.restoreGState()
    context.saveGState()
    context.addPath(platePath)
    context.clip()
    context.drawLinearGradient(gradient([color(0x3A4860), color(0x161C28)]), start: CGPoint(x: 0, y: plate.maxY), end: CGPoint(x: 0, y: plate.minY), options: [])
    context.restoreGState()

    // Two video frames. The one behind is the copy: an outline only.
    let frameWidth = plate.width * 0.56, frameHeight = frameWidth * 0.66
    let radius = frameWidth * 0.11
    let back = CGRect(x: plate.minX + plate.width * 0.30, y: plate.minY + plate.height * 0.42, width: frameWidth, height: frameHeight)
    let front = CGRect(x: plate.minX + plate.width * 0.14, y: plate.minY + plate.height * 0.22, width: frameWidth, height: frameHeight)
    context.addPath(CGPath(roundedRect: back, cornerWidth: radius, cornerHeight: radius, transform: nil))
    context.setFillColor(color(0xFFFFFF, 0.10))
    context.fillPath()
    context.addPath(CGPath(roundedRect: back.insetBy(dx: s * 0.007, dy: s * 0.007), cornerWidth: radius, cornerHeight: radius, transform: nil))
    context.setStrokeColor(color(0xFFFFFF, 0.55))
    context.setLineWidth(s * 0.014)
    context.setLineDash(phase: 0, lengths: [s * 0.04, s * 0.028])
    context.strokePath()
    context.setLineDash(phase: 0, lengths: [])

    // The keeper: filled, with a play mark.
    let frontPath = CGPath(roundedRect: front, cornerWidth: radius, cornerHeight: radius, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.035, color: color(0x000000, 0.45))
    context.addPath(frontPath)
    context.setFillColor(color(0xFF8A1F))
    context.fillPath()
    context.restoreGState()
    context.saveGState()
    context.addPath(frontPath)
    context.clip()
    context.drawLinearGradient(gradient([color(0xFFB03A), color(0xF26A0F)]), start: CGPoint(x: 0, y: front.maxY), end: CGPoint(x: 0, y: front.minY), options: [])
    context.restoreGState()

    let centre = CGPoint(x: front.midX, y: front.midY)
    let t = frameHeight * 0.26
    let triangle = CGMutablePath()
    triangle.move(to: CGPoint(x: centre.x - t * 0.72, y: centre.y + t))
    triangle.addLine(to: CGPoint(x: centre.x - t * 0.72, y: centre.y - t))
    triangle.addLine(to: CGPoint(x: centre.x + t * 1.0, y: centre.y))
    triangle.closeSubpath()
    context.addPath(triangle)
    context.setFillColor(color(0xFFFFFF, 0.96))
    context.setLineJoin(.round)
    context.fillPath()
    return context.makeImage()
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift MakeAppIcon.swift <AppIcon.appiconset>\n".utf8))
    exit(64)
}
let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
var images: [[String: String]] = []
for (points, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
    for scale in scales {
        let pixels = points * scale
        guard let image = drawIcon(size: pixels) else { exit(1) }
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let rep = NSBitmapImageRep(cgImage: image)
        try rep.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
        images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)"])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent("Contents.json"))
print("wrote \(images.count) icon images to \(directory.path)")
