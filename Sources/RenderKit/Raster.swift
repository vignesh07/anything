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

enum Zip {
    static let maxEntries = 500_000

    /// Lists the central directory. Nothing is decompressed.
    static func entries(_ f: MappedFile) -> [ArchiveEntry] {
        let size = f.size
        guard size >= 22 else { return [] }
        var eocd = -1
        var i = size - 22
        let floor = max(0, size - 22 - 65535)
        while i >= floor {
            if f.u32(i) == 0x0605_4B50 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0, var count = f.u16(eocd + 10), var offset = f.u32(eocd + 16) else { return [] }
        if count == 0xFFFF || offset == 0xFFFF_FFFF {
            guard f.u32(eocd - 20) == 0x0706_4B50, let z = f.u64(eocd - 12), f.u32(z) == 0x0606_4B50,
                  let c = f.u64(z + 32), let o = f.u64(z + 48) else { return [] }
            count = c
            offset = o
        }
        var out: [ArchiveEntry] = []
        var p = offset
        for _ in 0..<min(count, maxEntries) {
            guard f.u32(p) == 0x0201_4B50,
                  let time = f.u16(p + 12), let date = f.u16(p + 14),
                  var csize = f.u32(p + 20), var usize = f.u32(p + 24),
                  let nameLen = f.u16(p + 28), let extraLen = f.u16(p + 30), let commentLen = f.u16(p + 32),
                  p + 46 + nameLen + extraLen + commentLen <= size else { break }
            let name = String(decoding: UnsafeBufferPointer(start: f.base + p + 46, count: nameLen), as: UTF8.self)
            // ZIP64 sizes live in extra field 0x0001, in a fixed order.
            var e = p + 46 + nameLen
            let extraEnd = e + extraLen
            while e + 4 <= extraEnd, let id = f.u16(e), let len = f.u16(e + 2) {
                if id == 1 {
                    var q = e + 4
                    if usize == 0xFFFF_FFFF, q + 8 <= extraEnd, let v = f.u64(q) {
                        usize = v
                        q += 8
                    }
                    if csize == 0xFFFF_FFFF, q + 8 <= extraEnd, let v = f.u64(q) { csize = v }
                    break
                }
                e += 4 + len
            }
            let modified = String(
                format: "%04d-%02d-%02d %02d:%02d",
                1980 + (date >> 9), (date >> 5) & 15, date & 31, time >> 11, (time >> 5) & 63)
            out.append(ArchiveEntry(name: name, size: Int64(usize), compressedSize: Int64(csize),
                                    modified: modified, isDirectory: name.hasSuffix("/")))
            p += 46 + nameLen + extraLen + commentLen
        }
        return out
    }
}
