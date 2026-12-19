import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Opens picture bytes with ImageIO, which is told nothing about the file but its bytes.
///
/// That is enough for most formats and not for camera RAW from Nikon, Sony, Pentax and Samsung.
/// Their files are TIFF containers, and ImageIO, given no name, reads them as TIFF: a Nikon file
/// becomes the 160 x 120 stub at its front, the others become nothing at all. ImageIO will read
/// them properly when told which maker's format to try, so the maker is read here from the TIFF
/// header, the one place it is always written. No file name is needed, so none has to cross
/// into the sandbox for a thumbnail.
enum ImageSource {
    static func make(_ data: CFData, options: [CFString: Any] = [:]) -> CGImageSource? {
        guard let plain = CGImageSourceCreateWithData(data, options as CFDictionary) else { return nil }
        guard CGImageSourceGetType(plain) as String? == "public.tiff" else { return plain }
        let count = CFDataGetLength(data)
        guard let start = CFDataGetBytePtr(data),
              let hint = rawHint(UnsafeRawBufferPointer(start: start, count: count), readable: CGImageSourceGetCount(plain) > 0) else { return plain }
        var hinted = options
        hinted[kCGImageSourceTypeIdentifierHint] = hint
        // A hint is not checked by ImageIO against the bytes beyond the maker's own signature, so
        // the answer is only believed if it is RAW and has something to show.
        guard let raw = CGImageSourceCreateWithData(data, hinted as CFDictionary),
              let type = CGImageSourceGetType(raw) as String?, isRAW(type), CGImageSourceGetCount(raw) > 0 else { return plain }
        // A camera macOS cannot develop states no size. Its file is still better shown by the
        // preview the RAW reader finds than by the stub the TIFF reader does.
        if pixelSize(raw) == nil, CGImageSourceGetCount(plain) > 0, carriedPreview(raw, edge: 16384) == nil { return plain }
        return raw
    }

    static func isRAW(_ type: String) -> Bool { UTType(type)?.conforms(to: .rawImage) == true }

    static func isRAW(_ source: CGImageSource) -> Bool { (CGImageSourceGetType(source) as String?).map(isRAW) ?? false }

    /// The size the file states for its first picture, before orientation, and that orientation.
    static func pixelSize(_ source: CGImageSource) -> (width: Int, height: Int, orientation: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 1_000_000, h <= 1_000_000 else { return nil }
        return (w, h, properties[kCGImagePropertyOrientation] as? Int ?? 1)
    }

    /// The size the picture is shown at, after orientation. Falls back to the stored preview's
    /// size for a RAW file that states none.
    static func shownSize(_ source: CGImageSource) -> (width: Int, height: Int)? {
        if let size = pixelSize(source) {
            let turned = size.orientation >= 5 && size.orientation <= 8
            return turned ? (size.height, size.width) : (size.width, size.height)
        }
        guard isRAW(source), let preview = carriedPreview(source, edge: 16384) else { return nil }
        return (preview.width, preview.height)
    }

    /// The preview the camera stored in the file, no larger than `edge`. The picture itself is not decoded.
    static func carriedPreview(_ source: CGImageSource, edge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Both must be said. Left out, ImageIO decodes the whole picture to make the preview
            // it did not find.
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailFromImageAlways: false,
        ] as CFDictionary)
    }

    /// Whether a preview is as good as the picture for showing at up to `edge` pixels: as large as
    /// was asked for, or within a few pixels of the sensor's own size.
    static func covers(_ preview: CGImage, edge: Int, fullEdge: Int) -> Bool {
        max(preview.width, preview.height) * 100 >= min(edge, fullEdge) * 97
    }

    /// The picture itself, decoded at up to `edge` pixels. For RAW this develops the sensor data,
    /// 45 to 450 ms a file against 20 to 100 for the camera's preview.
    static func developed(_ source: CGImageSource, edge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
        ] as CFDictionary)
    }

    /// What to show for a picture at up to `edge` pixels. A RAW file shows the camera's preview
    /// when that is large enough, and is developed when it is not.
    static func picture(_ source: CGImageSource, edge: Int) -> CGImage? {
        guard isRAW(source) else { return developed(source, edge: edge) }
        // The preview at whatever size it is: an open document does not develop a RAW file,
        // which takes gigabytes for as long as it runs and a while after. The app asks for
        // that separately, one file at a time (see `Thumbnailer.make(develop:)`).
        return carriedPreview(source, edge: edge) ?? developed(source, edge: edge)
    }

    /// A stored preview with the bars taken off. Cameras store a 160 x 120 thumbnail whatever shape
    /// the sensor is, and fill what is left over with black; shown as it is, a 3:2 picture would
    /// sit in a 4:3 frame until the real one arrived and then change shape. `width` and `height`
    /// are the picture's own. Nothing is cut unless the part to cut really is black.
    static func withoutBars(_ preview: CGImage, width: Int, height: Int) -> CGImage {
        guard width > 0, height > 0, preview.width >= 16, preview.height >= 16 else { return preview }
        let w = preview.width, h = preview.height
        // The height this width would have at the picture's shape, and the other way about.
        let fitH = Int((Double(w) * Double(height) / Double(width)).rounded())
        let fitW = Int((Double(h) * Double(width) / Double(height)).rounded())
        let keep: CGRect, bars: [CGRect]
        if h - fitH >= 4 {
            let top = (h - fitH) / 2
            keep = CGRect(x: 0, y: top, width: w, height: fitH)
            bars = [CGRect(x: 0, y: 0, width: w, height: top - 1), CGRect(x: 0, y: top + fitH + 1, width: w, height: h - top - fitH - 1)]
        } else if w - fitW >= 4 {
            let left = (w - fitW) / 2
            keep = CGRect(x: left, y: 0, width: fitW, height: h)
            bars = [CGRect(x: 0, y: 0, width: left - 1, height: h), CGRect(x: left + fitW + 1, y: 0, width: w - left - fitW - 1, height: h)]
        } else {
            return preview
        }
        for bar in bars where bar.width >= 1 && bar.height >= 1 {
            guard let strip = preview.cropping(to: bar), isBlack(strip) else { return preview }
        }
        return preview.cropping(to: keep) ?? preview
    }

    /// Whether every part of a small image is close to black. JPEG leaves a little noise in black.
    private static func isBlack(_ image: CGImage) -> Bool {
        let side = 16
        var pixels = [UInt8](repeating: 255, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn && pixels.allSatisfy { $0 < 28 }
    }

    /// The small thumbnail a TIFF-based RAW file keeps near its front, upright, or nil if there is
    /// none this reads. ImageIO, asked for a RAW file's preview, takes the full-size one and scales
    /// it down, 20 to 100 ms a file; the thumbnail is a few kilobytes and takes about one. It is
    /// only looked for in the first two directories, where cameras put it.
    static func stub(_ data: CFData, noLargerThan edge: Int) -> CGImage? {
        let total = CFDataGetLength(data)
        guard total >= 16, let start = CFDataGetBytePtr(data) else { return nil }
        let bytes = UnsafeRawBufferPointer(start: start, count: total)
        let little: Bool
        switch (bytes[0], bytes[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return nil
        }
        func u16(_ o: Int) -> Int? {
            guard o >= 0, o + 2 <= total else { return nil }
            let a = Int(bytes[o]), b = Int(bytes[o + 1])
            return little ? a | b << 8 : a << 8 | b
        }
        func u32(_ o: Int) -> Int? {
            guard let a = u16(o), let b = u16(o + 2) else { return nil }
            return little ? a | b << 16 : a << 16 | b
        }
        guard u16(2) == 42, var directory = u32(4) else { return nil }
        var orientation = 1
        var jpegOrientation: Int?
        var jpeg: Range<Int>?
        var pixels: (range: Range<Int>, width: Int, height: Int)?
        for index in 0..<2 {
            guard directory > 0, let entries = u16(directory), entries <= 512 else { break }
            var tags: [Int: Int] = [:]
            for i in 0..<entries {
                let at = directory + 2 + i * 12
                guard let tag = u16(at), let type = u16(at + 2), let count = u32(at + 4) else { return nil }
                // Only single short or long values matter here; three samples' bit depths are taken as 8 below.
                guard count == 1 || tag == 0x0102, type == 3 || type == 4 else { continue }
                if let value = type == 3 ? u16(at + 8) : u32(at + 8) { tags[tag] = count == 1 ? value : -1 }
            }
            if index == 0, let o = tags[0x0112] { orientation = o }
            func within(_ offset: Int?, _ length: Int?) -> Range<Int>? {
                guard let offset, let length, offset > 0, length >= 128, length <= 256 << 10, offset + length <= total else { return nil }
                return offset..<(offset + length)
            }
            var found = within(tags[0x0201], tags[0x0202])
            if found == nil, tags[0x0103] == 6 || tags[0x0103] == 7 { found = within(tags[0x0111], tags[0x0117]) }
            // A thumbnail that says which way up it is goes by that, not by what the picture says.
            if let found, found.count < jpeg?.count ?? .max { (jpeg, jpegOrientation) = (found, tags[0x0112]) }
            if tags[0x0103] == 1, tags[0x0115] == 3, tags[0x0106] == 2, let w = tags[0x0100], let h = tags[0x0101],
               w >= 16, h >= 16, w <= 1024, h <= 1024, let range = within(tags[0x0111], tags[0x0117]), range.count == w * h * 3 {
                pixels = (range, w, h)
            }
            guard let next = u32(directory + 2 + entries * 12) else { break }
            directory = next
        }
        var image: CGImage?
        if let jpeg, let part = CFDataCreateWithBytesNoCopy(nil, start + jpeg.lowerBound, jpeg.count, kCFAllocatorNull),
           let source = CGImageSourceCreateWithData(part, [kCGImageSourceTypeIdentifierHint: "public.jpeg", kCGImageSourceShouldCache: false] as CFDictionary),
           CGImageSourceGetType(source) as String? == "public.jpeg", let size = pixelSize(source), size.width <= 8192, size.height <= 8192 {
            // One larger than was asked for is scaled as it is decoded, which costs less than decoding it whole.
            image = max(size.width, size.height) <= edge ? CGImageSourceCreateImageAtIndex(source, 0, nil)
                : CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                   kCGImageSourceThumbnailMaxPixelSize: edge] as CFDictionary)
            if image != nil, let own = jpegOrientation { orientation = own }
        }
        if image == nil, let pixels, let provider = CGDataProvider(data: Data(bytes: start + pixels.range.lowerBound, count: pixels.range.count) as CFData) {
            image = CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: pixels.width * 3,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        guard let image, max(image.width, image.height) <= edge, min(image.width, image.height) >= 16 else { return nil }
        return upright(image, orientation: orientation)
    }

    /// Turns a small image the way its orientation tag says. Mirrored ones are left to ImageIO.
    private static func upright(_ image: CGImage, orientation: Int) -> CGImage? {
        if orientation == 1 { return image }
        guard [3, 6, 8].contains(orientation) else { return nil }
        let w = image.width, h = image.height
        let turned = orientation != 3
        guard let ctx = CGContext(data: nil, width: turned ? h : w, height: turned ? w : h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        switch orientation {
        case 3:
            ctx.translateBy(x: CGFloat(w), y: CGFloat(h))
            ctx.rotate(by: .pi)
        case 6:
            // Stored on its side with the top at the right: a quarter turn clockwise stands it up.
            ctx.translateBy(x: 0, y: CGFloat(w))
            ctx.rotate(by: -.pi / 2)
        default:
            ctx.translateBy(x: CGFloat(h), y: 0)
            ctx.rotate(by: .pi / 2)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// The RAW type to try for bytes ImageIO took for TIFF, or nil if they look like an ordinary
    /// TIFF. `readable` says whether ImageIO found a picture in them as TIFF.
    ///
    /// A camera that writes real TIFFs puts its name in them too, so the name alone is not enough:
    /// the file must also be one ImageIO cannot read as TIFF, or one whose first directory is
    /// marked as a reduced copy with the real picture in a sub-directory, as RAW files are laid out.
    static func rawHint(_ bytes: UnsafeRawBufferPointer, readable: Bool) -> String? {
        guard bytes.count >= 16 else { return nil }
        let little: Bool
        switch (bytes[0], bytes[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return nil
        }
        func u16(_ o: Int) -> Int? {
            guard o >= 0, o + 2 <= bytes.count else { return nil }
            let a = Int(bytes[o]), b = Int(bytes[o + 1])
            return little ? a | b << 8 : a << 8 | b
        }
        func u32(_ o: Int) -> Int? {
            guard let a = u16(o), let b = u16(o + 2) else { return nil }
            return little ? a | b << 16 : a << 16 | b
        }
        guard u16(2) == 42, let directory = u32(4), let entries = u16(directory), entries <= 512 else { return nil }
        var maker: String?
        var reduced = false, nested = false
        for i in 0..<entries {
            let at = directory + 2 + i * 12
            guard let tag = u16(at), let type = u16(at + 2), let count = u32(at + 4) else { return nil }
            switch tag {
            case 0x00FE:
                // NewSubfileType: bit 0 marks a reduced-resolution copy of another picture.
                if let value = type == 3 ? u16(at + 8) : u32(at + 8) { reduced = value & 1 == 1 }
            case 0x014A:
                nested = count > 0
            case 0x010F where type == 2 && count > 0 && count <= 64:
                guard let offset = count <= 4 ? at + 8 : u32(at + 8), offset >= 0, offset + count <= bytes.count else { return nil }
                let text = bytes[offset..<(offset + count)].prefix { $0 != 0 }
                maker = String(decoding: text, as: UTF8.self).uppercased()
            default:
                break
            }
        }
        guard let maker, !readable || (reduced && nested) else { return nil }
        for (name, type) in makers where maker.hasPrefix(name) { return type }
        return nil
    }

    private static let makers: [(String, String)] = [
        ("NIKON", "com.nikon.raw-image"),
        ("SONY", "com.sony.arw-raw-image"),
        ("PENTAX", "com.pentax.raw-image"),
        ("RICOH", "com.pentax.raw-image"),
        ("SAMSUNG", "com.samsung.raw-image"),
    ]
}
