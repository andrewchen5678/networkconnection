import SwiftUI

// Draws AppIcon.icns, which build.sh puts in the app. Run after changing the design: swift AppIcon.swift

// Measured on a 1024-point canvas, with y going up.
func draw(in context: CGContext) {
    // macOS icons leave a margin around the tile, with room for its shadow.
    let tile = RoundedRectangle(cornerRadius: 185, style: .continuous)
        .path(in: CGRect(x: 100, y: 100, width: 824, height: 824)).cgPath
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: CGColor(gray: 0, alpha: 0.3))
    context.addPath(tile)
    context.setFillColor(CGColor(srgbRed: 0.15, green: 0.44, blue: 0.85, alpha: 1))    // shows at the edges
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(tile)
    context.clip()
    let gradient = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [
            CGColor(srgbRed: 0.20, green: 0.62, blue: 0.98, alpha: 1),
            CGColor(srgbRed: 0.10, green: 0.25, blue: 0.72, alpha: 1),
        ] as CFArray, locations: nil)!
    context.drawLinearGradient(
        gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    context.restoreGState()

    // A mast sending waves to both sides.
    let center = CGPoint(x: 512, y: 570)
    context.setStrokeColor(CGColor(gray: 1, alpha: 1))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.setLineCap(.round)
    context.setLineWidth(52)
    context.move(to: center)
    context.addLine(to: CGPoint(x: 512, y: 270))
    context.strokePath()
    context.fillEllipse(in: CGRect(x: center.x - 62, y: center.y - 62, width: 124, height: 124))
    for radius in [170.0, 285.0] {
        for direction in [0, Double.pi] {
            context.addArc(
                center: center, radius: radius, startAngle: direction - 0.75, endAngle: direction + 0.75,
                clockwise: false)
            context.strokePath()
        }
    }
}

let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appending(path: "StreamCheck-\(UUID()).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: Double(pixels) / 1024, y: Double(pixels) / 1024)
        draw(in: context)
        let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
        let suffix = scale == 2 ? "@2x" : ""
        try png.write(to: iconset.appending(path: "icon_\(points)x\(points)\(suffix).png"))
    }
}

let iconutil = try Process.run(
    URL(fileURLWithPath: "/usr/bin/iconutil"),
    arguments: ["-c", "icns", iconset.path, "-o", folder.appending(path: "AppIcon.icns").path])
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
