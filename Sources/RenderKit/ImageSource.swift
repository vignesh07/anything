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
        if pixelSize(raw) == nil, CGImageSourceGetCount(plain) > 0 { return plain }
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
        let preview = carriedPreview(source, edge: edge)
        if let preview {
            guard let size = pixelSize(source) else { return preview }
            if covers(preview, edge: edge, fullEdge: max(size.width, size.height)) { return preview }
        }
        return developed(source, edge: edge) ?? preview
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
