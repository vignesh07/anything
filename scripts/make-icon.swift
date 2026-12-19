// Draws the app's icon and writes Support/AppIcon.icns.
//   swift scripts/make-icon.swift
// A sheet of paper whose lines are each a different colour: any kind of file, read the same way.
import AppKit

func draw(_ side: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(side) / 1024
    ctx.scaleBy(x: s, y: s)
    func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
    // The plate, in the shape and margins macOS icons share.
    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: plate, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x000000, 0.35))
    ctx.addPath(shape)
    ctx.setFillColor(rgb(0x1B1D2B))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgb(0x3D4470), rgb(0x1E2134), rgb(0x12131C)] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(glow, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    ctx.restoreGState()

    // The sheet, a little turned, with its corner folded.
    ctx.saveGState()
    ctx.translateBy(x: 512, y: 506)
    ctx.rotate(by: -0.045)
    let sheet = CGRect(x: -215, y: -285, width: 430, height: 570)
    let fold: CGFloat = 104, radius: CGFloat = 34
    let outline = CGMutablePath()
    outline.move(to: CGPoint(x: sheet.minX + radius, y: sheet.minY))
    outline.addArc(tangent1End: CGPoint(x: sheet.maxX, y: sheet.minY), tangent2End: CGPoint(x: sheet.maxX, y: sheet.maxY), radius: radius)
    outline.addLine(to: CGPoint(x: sheet.maxX, y: sheet.maxY - fold))
    outline.addLine(to: CGPoint(x: sheet.maxX - fold, y: sheet.maxY))
    outline.addArc(tangent1End: CGPoint(x: sheet.minX, y: sheet.maxY), tangent2End: CGPoint(x: sheet.minX, y: sheet.minY), radius: radius)
    outline.addArc(tangent1End: CGPoint(x: sheet.minX, y: sheet.minY), tangent2End: CGPoint(x: sheet.maxX, y: sheet.minY), radius: radius)
    outline.closeSubpath()
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: rgb(0x000000, 0.45))
    ctx.addPath(outline)
    ctx.setFillColor(rgb(0xF7F8FB))
    ctx.fillPath()
    ctx.restoreGState()
    let corner = CGMutablePath()
    corner.move(to: CGPoint(x: sheet.maxX - fold, y: sheet.maxY))
    corner.addLine(to: CGPoint(x: sheet.maxX - fold, y: sheet.maxY - fold + 22))
    corner.addQuadCurve(to: CGPoint(x: sheet.maxX - fold + 22, y: sheet.maxY - fold), control: CGPoint(x: sheet.maxX - fold, y: sheet.maxY - fold))
    corner.addLine(to: CGPoint(x: sheet.maxX, y: sheet.maxY - fold))
    corner.closeSubpath()
    ctx.addPath(corner)
    ctx.setFillColor(rgb(0xC9CEDD))
    ctx.fillPath()

    // Its lines: each a different kind of thing, all of them read.
    let rows: [(UInt32, CGFloat)] = [(0x4C8DFF, 0.62), (0x35C97B, 0.88), (0xFFA53D, 0.74), (0xFF5C8A, 0.90), (0x9B7BFF, 0.52)]
    var y = sheet.maxY - 168
    for (colour, part) in rows {
        let bar = CGRect(x: sheet.minX + 58, y: y, width: (sheet.width - 116) * part, height: 42)
        ctx.addPath(CGPath(roundedRect: bar, cornerWidth: 21, cornerHeight: 21, transform: nil))
        ctx.setFillColor(rgb(colour))
        ctx.fillPath()
        y -= 78
    }
    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Support")
let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try draw(points * scale).write(to: set.appendingPathComponent(name))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", root.appendingPathComponent("AppIcon.icns").path]
try tool.run()
tool.waitUntilExit()
try draw(1024).write(to: FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-preview.png"))
print(tool.terminationStatus == 0 ? "wrote \(root.path)/AppIcon.icns" : "iconutil failed")
