import CoreGraphics
import Foundation
import ImageIO
import Shared

/// One opened file inside the sandbox. Everything here treats the bytes as hostile.
public final class Document {
    public let file: MappedFile
    public private(set) var info: DocInfo
    private var imageSource: CGImageSource?
    private var pdf: CGPDFDocument?
    private let pdfLock = NSLock()
    private let lock = NSLock()
    private var textIndex: TextIndex?
    private var findGeneration = 0
    private let name: String
    /// Above this, languages whose colours depend on earlier rows are shown plain,
    /// because carrying lexer state would slow indexing.
    static let statefulHighlightLimit = 128 << 20

    /// Takes ownership of `fd`.
    public init(fd: Int32, name: String) throws {
        let file = try MappedFile(fd: fd)
        self.file = file
        self.name = name
        var (kind, typeName) = Sniffer.sniff(file, name: name)
        var info = DocInfo(size: Int64(file.size), kind: kind, typeName: typeName)

        if kind == "image" {
            if let src = CGImageSourceCreateWithData(file.cfData, nil), CGImageSourceGetCount(src) > 0,
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int,
               let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 {
                let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
                let turned = orientation >= 5 && orientation <= 8
                info.pixelWidth = turned ? h : w
                info.pixelHeight = turned ? w : h
                let frames = CGImageSourceGetCount(src)
                if frames > 1 { info.note = "\(frames) frames, showing the first" }
                imageSource = src
            } else {
                info.note = "Looks like a \(typeName) but could not be decoded"
                (kind, typeName) = Sniffer.fallback(file, name: name)
            }
        } else if kind == "pdf" {
            if let provider = CGDataProvider(data: file.cfData), let doc = CGPDFDocument(provider),
               !doc.isEncrypted || doc.unlockWithPassword(""), doc.numberOfPages > 0 {
                var sizes: [[Double]] = []
                sizes.reserveCapacity(doc.numberOfPages)
                for i in 1...doc.numberOfPages {
                    let s = doc.page(at: i).map(Raster.pageSize) ?? CGSize(width: 612, height: 792)
                    sizes.append([Double(s.width), Double(s.height)])
                }
                info.pageSizes = sizes
                pdf = doc
            } else {
                info.note = "PDF is password-protected or damaged"
                (kind, typeName) = ("binary", typeName)
            }
        }
        info.kind = kind
        info.typeName = typeName
        self.info = info
        if kind == "text" { _ = text }
    }

    deinit { textIndex?.cancel() }

    public func close() {
        lock.lock()
        textIndex?.cancel()
        findGeneration += 1
        lock.unlock()
    }

    /// Any file can be viewed as text; the index is built on first use.
    public var text: TextIndex {
        lock.lock()
        defer { lock.unlock() }
        if let textIndex { return textIndex }
        var language = info.kind == "text" ? Languages.named(name) : nil
        if let l = language, l.stateful, file.size > Self.statefulHighlightLimit { language = nil }
        let t = TextIndex(file: file, language: language)
        textIndex = t
        return t
    }

    public func image(maxPixel: Int) -> Bitmap? {
        guard let imageSource else { return nil }
        return Raster.image(imageSource, maxPixel: maxPixel)
    }

    public func pdfPage(_ index: Int, pixelWidth: Int) -> Bitmap? {
        pdfLock.lock()
        defer { pdfLock.unlock() }
        guard let page = pdf?.page(at: index + 1) else { return nil }
        return Raster.pdfPage(page, pixelWidth: pixelWidth)
    }

    public func archiveEntries() -> [ArchiveEntry] {
        info.kind == "archive" ? Zip.entries(file) : []
    }

    public struct Match {
        public let offset: Int
        public let row: Int
        public let column: Int
        public let length: Int
    }

    /// A newer search on the same document cancels an older one.
    public func find(_ needle: [UInt8], from: Int, backwards: Bool) -> Match? {
        lock.lock()
        findGeneration += 1
        let generation = findGeneration
        lock.unlock()
        let cancelled = { [self] () -> Bool in
            lock.lock()
            defer { lock.unlock() }
            return findGeneration != generation
        }
        guard let off = ByteSearch.find(file.base, file.size, needle: needle, from: from,
                                        backwards: backwards, cancelled: cancelled) else { return nil }
        guard let (row, start) = text.row(containing: off) else {
            return Match(offset: off, row: 0, column: 0, length: 0)
        }
        let column = TextIndex.decode(file.base + start, off - start).utf16.count
        let length = TextIndex.decode(file.base + off, needle.count).utf16.count
        return Match(offset: off, row: row, column: column, length: length)
    }
}
