import CoreGraphics
import CoreText
import Foundation
import ImageIO
import IOSurface
import Shared

/// Raw pixels: the only form in which image or PDF content leaves the sandbox.
public struct Bitmap {
    public let data: Data
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
}

enum Raster {
    static let maxPixels = 120_000_000

    static func context(_ w: Int, _ h: Int) -> CGContext? {
        guard w > 0, h > 0, w * h <= maxPixels else { return nil }
        return CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    static func bitmap(_ ctx: CGContext) -> Bitmap? {
        guard let p = ctx.data else { return nil }
        return Bitmap(data: Data(bytes: p, count: ctx.bytesPerRow * ctx.height),
                      width: ctx.width, height: ctx.height, bytesPerRow: ctx.bytesPerRow)
    }

    static func image(_ src: CGImageSource, maxPixel: Int) -> Bitmap? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, min(maxPixel, 16384)),
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
              let ctx = context(img.width, img.height) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return bitmap(ctx)
    }

    /// The pixels `context` would hold, drawn instead into memory the app can put on a layer as it
    /// is. A thumbnail crosses as a surface so that nothing is copied on the way to the screen.
    static func surface(_ image: CGImage) -> IOSurface? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w * h <= maxPixels,
              let surface = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: bgra]) else { return nil }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        // The surface chooses its own row length, padded past `w * 4`.
        guard let ctx = CGContext(
            data: surface.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Untagged, a surface is shown in the display's own space and sRGB colours come out too vivid.
        if let tag = space.copyPropertyList() { surface.setAttachment(tag, forKey: kIOSurfaceColorSpace as String) }
        return surface
    }

    /// 'BGRA', the one pixel format that leaves the sandbox.
    static let bgra: UInt32 = 0x4247_5241

    static func pageSize(_ page: CGPDFPage) -> CGSize {
        var box = page.getBoxRect(.cropBox)
        if box.width < 1 || box.height < 1 { box = CGRect(x: 0, y: 0, width: 612, height: 792) }
        let turned = (page.rotationAngle / 90) % 2 != 0
        return turned ? CGSize(width: box.height, height: box.width) : box.size
    }

    static func pdfPage(_ page: CGPDFPage, pixelWidth: Int) -> Bitmap? {
        let size = pageSize(page)
        let scale = CGFloat(max(16, min(pixelWidth, 8192))) / size.width
        let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
        guard let ctx = context(w, h) else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        // getDrawingTransform never scales up, so it is only used at 1x for crop and rotation.
        ctx.concatenate(page.getDrawingTransform(
            .cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
        ctx.drawPDFPage(page)
        return bitmap(ctx)
    }

    /// Draws a specimen sheet for a font file: its name, a large sample, the
    /// alphabet, and a sentence at several sizes. Returns nil if CoreText cannot
    /// read the data as a font.
    static func fontSpecimen(_ data: CFData) -> (image: CGImage, note: String)? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(data) as? [CTFontDescriptor],
              let first = descriptors.first else { return nil }
        let base = CTFontCreateWithFontDescriptor(first, 48, nil)
        let glyphs = CTFontGetGlyphCount(base)
        guard glyphs > 0 else { return nil }
        let width = 1600, height = 1180
        guard let ctx = context(width, height) else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let ink = CGColor(srgbRed: 0.09, green: 0.09, blue: 0.1, alpha: 1)
        let faint = CGColor(srgbRed: 0.45, green: 0.45, blue: 0.48, alpha: 1)
        let labelFont = CTFontCreateUIFontForLanguage(.system, 22, nil) ?? base
        var y = CGFloat(height) - 70
        func draw(_ text: String, _ font: CTFont, _ color: CGColor, advance: CGFloat) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: color,
            ]))
            ctx.textPosition = CGPoint(x: 70, y: y)
            CTLineDraw(line, ctx)
            y -= advance
        }
        let name = (CTFontCopyFullName(base) as String?) ?? "Font"
        let faces = descriptors.count > 1 ? "  ·  \(descriptors.count) faces in this file" : ""
        draw("\(name)\(faces)", labelFont, faint, advance: 190)
        draw("Aa Bb Cc", CTFontCreateCopyWithAttributes(base, 170, nil, nil), ink, advance: 120)
        draw("ABCDEFGHIJKLMNOPQRSTUVWXYZ", CTFontCreateCopyWithAttributes(base, 56, nil, nil), ink, advance: 78)
        draw("abcdefghijklmnopqrstuvwxyz", CTFontCreateCopyWithAttributes(base, 56, nil, nil), ink, advance: 78)
        draw("0123456789  ! ? & @ # % ( ) { } [ ] / * + = — “ ”", CTFontCreateCopyWithAttributes(base, 50, nil, nil), ink, advance: 110)
        for size in [64, 44, 30, 20] as [CGFloat] {
            draw("Sphinx of black quartz, judge my vow.", CTFontCreateCopyWithAttributes(base, size, nil, nil), ink, advance: size * 1.55)
        }
        guard let image = ctx.makeImage() else { return nil }
        return (image, "\(glyphs) glyphs")
    }
}
