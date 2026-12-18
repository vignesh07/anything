import CoreGraphics
import Foundation
import ImageIO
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
}
