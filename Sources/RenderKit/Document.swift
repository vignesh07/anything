import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import Shared

/// One opened file inside the sandbox. Everything here treats the bytes as hostile.
public final class Document {
    public let file: MappedFile
    public private(set) var info: DocInfo
    private var imageSource: CGImageSource?
    /// A drawn sheet shown in place of a decoded image (a font's specimen).
    private var sheet: CGImage?
    private var pdf: CGPDFDocument?
    private let pdfLock = NSLock()
    private var pdfKit: PDFDocument?
    /// The PDF's bytes when it was extracted from inside another file rather than mapped.
    private var pdfData: Data?
    private let dataLock = NSLock()
    private var csv: CSVIndex?
    private var workbook: Workbook?
    private var workbookTried = false
    private var tape: JSONTape?
    private var tapeTried = false
    private var player: MediaPlayer?
    /// What the text view reads: the file itself, or a UTF-8 copy when the file is in another encoding.
    private var textSource: MappedFile
    /// A JSON rendering of the file, when it is a property list.
    private var jsonSource: MappedFile?
    private var playerTried = false
    private let lock = NSLock()
    private var textIndex: TextIndex?
    private var findGeneration = 0
    private let name: String
    /// Above this, languages whose colours depend on earlier rows are shown plain,
    /// because carrying lexer state would slow indexing.
    static let statefulHighlightLimit = 128 << 20

    /// Takes ownership of `fd`.
    public convenience init(fd: Int32, name: String) throws {
        self.init(file: try MappedFile(fd: fd), name: name)
    }

    /// A document over bytes already in hand: a mapped file, or a member lifted out of an archive.
    init(file: MappedFile, name: String) {
        self.file = file
        self.name = name
        textSource = file
        var (kind, typeName) = Sniffer.sniff(file, name: name)
        var info = DocInfo(size: Int64(file.size), kind: kind, typeName: typeName)
        let ext = (name as NSString).pathExtension.lowercased()

        // Pages, Numbers and Keynote files carry a ready-made preview of themselves.
        // Showing that is faithful to the document without reimplementing iWork.
        var embedded: Data?
        if kind == "archive", ["pages", "numbers", "key"].contains(ext) {
            let items = Zip.items(file)
            func member(_ names: [String]) -> Data? {
                for n in names {
                    if let item = items.first(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }),
                       let data = Zip.extract(file, item, limit: 128 << 20) { return data }
                }
                return nil
            }
            if let pdf = member(["QuickLook/Preview.pdf"]) {
                (embedded, kind) = (pdf, "pdf")
            } else if let image = member(["preview.jpg", "QuickLook/Thumbnail.jpg", "preview-web.jpg", "QuickLook/Thumbnail.png"]) {
                (embedded, kind) = (image, "image")
            }
            if embedded != nil { info.note = "Showing the preview saved inside the file" }
        }
        let source: CFData = embedded.map { $0 as CFData } ?? file.cfData

        // Fonts are parsed here, in the sandbox, and shown as a specimen sheet.
        if typeName.hasSuffix(" font"), file.size <= 256 << 20, let specimen = Raster.fontSpecimen(file.cfData) {
            sheet = specimen.image
            kind = "image"
            info.pixelWidth = specimen.image.width
            info.pixelHeight = specimen.image.height
            info.note = specimen.note
        } else

        if kind == "image" {
            // A RAW file from a camera macOS cannot develop states no size; its preview has one.
            if let src = ImageSource.make(source), CGImageSourceGetCount(src) > 0,
               let size = ImageSource.shownSize(src) {
                info.pixelWidth = size.width
                info.pixelHeight = size.height
                if ImageSource.isRAW(src) { typeName = "Camera RAW image" }
                let frames = CGImageSourceGetCount(src)
                if frames > 1 { info.note = "\(frames) frames, showing the first" }
                imageSource = src
            } else if embedded != nil {
                (kind, info.note) = ("archive", nil)
            } else {
                info.note = "Looks like a \(typeName) but could not be decoded"
                (kind, typeName) = Sniffer.fallback(file, name: name)
            }
        } else if kind == "pdf" {
            if let provider = CGDataProvider(data: source), let doc = CGPDFDocument(provider),
               !doc.isEncrypted || doc.unlockWithPassword(""), doc.numberOfPages > 0 {
                var sizes: [[Double]] = []
                sizes.reserveCapacity(doc.numberOfPages)
                for i in 1...doc.numberOfPages {
                    let s = doc.page(at: i).map(Raster.pageSize) ?? CGSize(width: 612, height: 792)
                    sizes.append([Double(s.width), Double(s.height)])
                }
                info.pageSizes = sizes
                pdf = doc
                pdfData = embedded
            } else if embedded != nil {
                (kind, info.note) = ("archive", nil)
            } else {
                info.note = "PDF is password-protected or damaged"
                (kind, typeName) = ("binary", typeName)
            }
        }
        info.kind = kind
        info.typeName = typeName
        if typeName == "UTF-16 text", let converted = Conversions.utf8(fromUTF16: file) {
            textSource = converted
            (kind, info.kind) = ("text", "text")
            info.note = "Converted from UTF-16 for display"
        } else if kind == "text", let converted = Conversions.normalizingCarriageReturns(file) {
            textSource = converted
            info.note = "Classic Mac line endings"
        }
        if ext == "plist" || typeName == "Binary property list", let json = Conversions.json(fromPropertyList: file) {
            jsonSource = json
            info.preview = "json"
            if kind == "text" { (typeName, info.typeName) = ("Property list", "Property list") }
        } else if kind == "text" {
            if ["md", "markdown", "mdown"].contains(ext), file.size <= Markdown.maxBytes { info.preview = "markdown" }
            // HTML and SVG are rendered by a locked-down web view in the app; see WebContentView.
            if ["html", "htm", "xhtml"].contains(ext), file.size <= 32 << 20 { info.preview = "html" }
            if ext == "svg", file.size <= 32 << 20 { info.preview = "svg" }
            if ["csv", "tsv", "tab"].contains(ext) { info.preview = "table" }
            if ["json", "jsonc", "geojson", "webmanifest"].contains(ext), file.size <= JSONTape.maxBytes { info.preview = "json" }
        } else if kind == "archive" {
            func has(_ member: String) -> Bool { Zip.items(file).contains { $0.name == member } }
            if ["xlsx", "xlsm", "xltx"].contains(ext), has("xl/workbook.xml") {
                (info.preview, info.typeName) = ("table", "Excel workbook")
            } else if ["docx", "docm", "dotx"].contains(ext), has("word/document.xml") {
                (info.preview, info.typeName) = ("docx", "Word document")
            } else if ["pptx", "ppsx", "potx"].contains(ext), has("ppt/presentation.xml") {
                (info.preview, info.typeName) = ("pptx", "PowerPoint presentation")
            }
        }
        self.info = info
        if kind == "text" { _ = text }
    }

    deinit {
        textIndex?.cancel()
        csv?.cancel()
    }

    public func close() {
        lock.lock()
        textIndex?.cancel()
        findGeneration += 1
        lock.unlock()
        dataLock.lock()
        csv?.cancel()
        player?.stop()
        player = nil
        dataLock.unlock()
    }

    // MARK: Audio and video

    /// The player for a media file, created on first use.
    public func media() -> MediaPlayer? {
        dataLock.lock()
        defer { dataLock.unlock() }
        if !playerTried {
            playerTried = true
            if info.kind == "media" { player = MediaPlayer(file: file, typeName: info.typeName) }
        }
        return player
    }

    /// Any file can be viewed as text; the index is built on first use.
    public var text: TextIndex {
        lock.lock()
        defer { lock.unlock() }
        if let textIndex { return textIndex }
        var language = info.kind == "text" ? Languages.named(name) : nil
        if let l = language, l.stateful, textSource.size > Self.statefulHighlightLimit { language = nil }
        let t = TextIndex(file: textSource, language: language)
        textIndex = t
        return t
    }

    public func image(maxPixel: Int) -> Bitmap? {
        if let sheet {
            let scale = min(1, CGFloat(max(16, maxPixel)) / CGFloat(max(sheet.width, sheet.height)))
            let w = max(1, Int(CGFloat(sheet.width) * scale)), h = max(1, Int(CGFloat(sheet.height) * scale))
            guard let ctx = Raster.context(w, h) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(sheet, in: CGRect(x: 0, y: 0, width: w, height: h))
            return Raster.bitmap(ctx)
        }
        guard let imageSource else { return nil }
        return Raster.image(imageSource, maxPixel: maxPixel)
    }

    /// What the picture's metadata says. Only reads the file's directories: nothing is decoded.
    public func photoInfo() -> PhotoInfo? {
        guard let imageSource, let all = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] else { return nil }
        let tiff = all[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = all[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let gps = all[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        func text(_ value: Any?) -> String? {
            guard let string = value as? String else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(200))
        }
        func number(_ value: Any?) -> Double? { Self.finite(value) }
        func heading(_ value: Any?) -> String { (value as? String ?? "").trimmingCharacters(in: .whitespaces).uppercased() }
        var info = PhotoInfo()
        info.maker = text(tiff[kCGImagePropertyTIFFMake])
        info.model = text(tiff[kCGImagePropertyTIFFModel])
        info.software = text(tiff[kCGImagePropertyTIFFSoftware])
        info.lens = text(exif[kCGImagePropertyExifLensModel]) ?? text(aux[kCGImagePropertyExifAuxLensModel])
        info.taken = text(exif[kCGImagePropertyExifDateTimeOriginal]) ?? text(tiff[kCGImagePropertyTIFFDateTime])
        info.exposure = number(exif[kCGImagePropertyExifExposureTime])
        info.aperture = number(exif[kCGImagePropertyExifFNumber])
        info.iso = ((exif[kCGImagePropertyExifISOSpeedRatings] as? [Any])?.first as? NSNumber)?.intValue
        info.focalLength = number(exif[kCGImagePropertyExifFocalLength])
        info.focalLength35 = number(exif[kCGImagePropertyExifFocalLenIn35mmFilm])
        info.flashFired = (exif[kCGImagePropertyExifFlash] as? NSNumber).map { $0.intValue & 1 == 1 }
        info.profile = text(all[kCGImagePropertyProfileName])
        info.bitsPerChannel = (all[kCGImagePropertyDepth] as? NSNumber)?.intValue
        if let latitude = number(gps[kCGImagePropertyGPSLatitude]), let longitude = number(gps[kCGImagePropertyGPSLongitude]) {
            info.latitude = heading(gps[kCGImagePropertyGPSLatitudeRef]) == "S" ? -latitude : latitude
            info.longitude = heading(gps[kCGImagePropertyGPSLongitudeRef]) == "W" ? -longitude : longitude
        }
        if let altitude = number(gps[kCGImagePropertyGPSAltitude]) {
            info.altitude = (gps[kCGImagePropertyGPSAltitudeRef] as? NSNumber)?.intValue == 1 ? -altitude : altitude
        }
        return info
    }

    /// A number from a file's metadata, if it is one that can be sent. A rational of 0/0 or 1/0
    /// comes through as not-a-number or infinity, which cannot be encoded: one such field would
    /// lose the whole answer.
    static func finite(_ value: Any?) -> Double? {
        guard let double = (value as? NSNumber)?.doubleValue, double.isFinite else { return nil }
        return double
    }

    public func pdfPage(_ index: Int, pixelWidth: Int) -> Bitmap? {
        pdfLock.lock()
        defer { pdfLock.unlock() }
        guard let page = pdf?.page(at: index + 1) else { return nil }
        return Raster.pdfPage(page, pixelWidth: pixelWidth)
    }

    /// PDFKit is only needed for text, so it is loaded on first use. Call with `pdfLock` held.
    private func kit() -> PDFDocument? {
        if let pdfKit { return pdfKit }
        guard pdf != nil else { return nil }
        let data = pdfData ?? Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: file.base), count: file.size, deallocator: .none)
        let d = PDFDocument(data: data)
        if d?.isLocked == true { _ = d?.unlock(withPassword: "") }
        pdfKit = d
        return d
    }

    public struct PageText {
        public let string: String
        /// x, y, width, height per UTF-16 unit; top-left origin, in page points.
        public let rects: [Float]
    }

    public func pdfText(_ index: Int) -> PageText? {
        pdfLock.lock()
        defer { pdfLock.unlock() }
        guard index >= 0, let page = kit()?.page(at: index), let s = page.string else { return nil }
        let ns = s as NSString
        let n = min(ns.length, page.numberOfCharacters, 200_000)
        let size = page.pageRef.map(Raster.pageSize) ?? page.bounds(for: .cropBox).size
        let toBox = page.transform(for: .cropBox)
        var rects: [Float] = []
        rects.reserveCapacity(n * 4)
        // Selections are indexed by the page string. `characterBounds(at:)` is not: it
        // skips line breaks and drifts, which puts highlights on the wrong words.
        for i in 0..<n {
            let box = page.selection(for: NSRange(location: i, length: 1))?.bounds(for: page) ?? .zero
            let r = box.applying(toBox)
            rects.append(contentsOf: [Float(r.minX), Float(size.height - r.maxY), Float(r.width), Float(r.height)])
        }
        return PageText(string: n < ns.length ? ns.substring(to: n) : s, rects: rects)
    }

    /// Case-insensitive search across pages. Forwards: first match at or after
    /// `index`. Backwards: last match ending at or before `index`.
    public func pdfFind(_ query: String, page: Int, index: Int, backwards: Bool) -> (page: Int, index: Int, length: Int)? {
        guard !query.isEmpty else { return nil }
        lock.lock()
        findGeneration += 1
        let generation = findGeneration
        lock.unlock()
        pdfLock.lock()
        let count = kit()?.pageCount ?? 0
        pdfLock.unlock()
        var p = page, from = index
        while p >= 0, p < count {
            lock.lock()
            let stale = findGeneration != generation
            lock.unlock()
            if stale { return nil }
            pdfLock.lock()
            let s = (kit()?.page(at: p)?.string ?? "") as NSString
            pdfLock.unlock()
            let at = min(max(from, 0), s.length)
            let range = backwards ? NSRange(location: 0, length: at) : NSRange(location: at, length: s.length - at)
            let r = s.range(of: query, options: backwards ? [.caseInsensitive, .backwards] : [.caseInsensitive], range: range)
            if r.location != NSNotFound { return (p, r.location, r.length) }
            p += backwards ? -1 : 1
            from = backwards ? Int.max : 0
        }
        return nil
    }

    // MARK: Inside archives

    /// The most one archive member may expand to. It bounds memory, and it is what stops a zip bomb.
    public static let memberLimit = 256 << 20

    public enum MemberError: Error, CustomStringConvertible {
        case notFound, tooLarge(Int), unreadable

        public var description: String {
            switch self {
            case .notFound: return "That item is not in the archive"
            case .tooLarge(let size): return "This item expands to \(size / (1 << 20)) MB, more than can be previewed from inside an archive"
            case .unreadable: return "This item is encrypted or uses a compression method that cannot be read"
            }
        }
    }

    /// Opens a file that lives inside this archive, entirely in memory. Nothing is written to
    /// disk, and the member is treated exactly like any other untrusted file, including being
    /// an archive itself.
    public func member(_ name: String) throws -> Document {
        guard info.kind == "archive" else { throw MemberError.notFound }
        let data: Data
        if info.typeName == "tar archive" {
            guard let m = Tar.members(file).first(where: { $0.name == name && !$0.isDirectory }) else { throw MemberError.notFound }
            guard m.size <= Self.memberLimit else { throw MemberError.tooLarge(m.size) }
            data = file.data(offset: m.offset, count: m.size)
        } else {
            guard let item = Zip.items(file).first(where: { $0.name == name && !$0.name.hasSuffix("/") }) else { throw MemberError.notFound }
            guard item.size <= Self.memberLimit else { throw MemberError.tooLarge(item.size) }
            guard let extracted = Zip.extract(file, item, limit: Self.memberLimit) else { throw MemberError.unreadable }
            data = extracted
        }
        return Document(file: MappedFile(copying: data), name: (name as NSString).lastPathComponent)
    }

    // MARK: Tables

    private func csvIndex() -> CSVIndex {
        dataLock.lock()
        defer { dataLock.unlock() }
        if let csv { return csv }
        let c = CSVIndex(file: file, name: name)
        csv = c
        return c
    }

    private func loadedWorkbook() -> Workbook? {
        dataLock.lock()
        defer { dataLock.unlock() }
        if !workbookTried {
            workbookTried = true
            workbook = Workbook(file: file)
        }
        return workbook
    }

    public func tableInfo() -> TableInfo? {
        guard info.preview == "table" else { return nil }
        if info.kind == "text" {
            let s = csvIndex().status()
            return TableInfo(sheets: [TableSheet(name: "", rows: s.rows, columns: s.columns)], headerRow: true, done: s.done)
        }
        guard let book = loadedWorkbook() else { return nil }
        let cut = book.sheets.contains { $0.truncated }
        return TableInfo(sheets: book.sheets.map { TableSheet(name: $0.name, rows: $0.rows.count, columns: $0.columns) },
                         headerRow: false, done: true, note: cut ? "Very large workbook: some rows are not shown" : nil)
    }

    public func tableRows(sheet: Int, start: Int, count: Int) -> [[String]] {
        guard info.preview == "table", start >= 0, count > 0 else { return [] }
        if info.kind == "text" { return csvIndex().rows(start: start, count: count) }
        guard let book = loadedWorkbook(), sheet >= 0, sheet < book.sheets.count else { return [] }
        let rows = book.sheets[sheet].rows
        guard start < rows.count else { return [] }
        return Array(rows[start..<min(rows.count, start + count)])
    }

    /// The next cell containing `query`, ignoring case, scanning row by row.
    public func tableFind(sheet: Int, query: String, row: Int, column: Int, backwards: Bool) -> (row: Int, column: Int)? {
        guard !query.isEmpty, let total = tableInfo()?.sheets[safe: sheet]?.rows, total > 0 else { return nil }
        lock.lock()
        findGeneration += 1
        let generation = findGeneration
        lock.unlock()
        let batch = 2048
        var r = min(max(row, 0), total - 1)
        var first = true
        while r >= 0, r < total {
            lock.lock()
            let stale = findGeneration != generation
            lock.unlock()
            if stale { return nil }
            let from = backwards ? max(0, r - batch + 1) : r
            let rows = tableRows(sheet: sheet, start: from, count: backwards ? r - from + 1 : batch)
            if rows.isEmpty { return nil }
            let order = backwards ? Array(rows.indices.reversed()) : Array(rows.indices)
            for k in order {
                let cells = rows[k]
                let isStartRow = first && from + k == row
                var columns = Array(cells.indices)
                if backwards { columns.reverse() }
                for c in columns {
                    if isStartRow, backwards ? c > column : c < column { continue }
                    if cells[c].range(of: query, options: .caseInsensitive) != nil { return (from + k, c) }
                }
            }
            first = false
            r = backwards ? from - 1 : from + rows.count
        }
        return nil
    }

    // MARK: JSON

    /// Nil if the document is not valid JSON or is too large for a tree.
    public func jsonNodes(parent: Int, skip: Int, count: Int) -> (total: Int, items: [JSONNode])? {
        guard info.preview == "json" else { return nil }
        dataLock.lock()
        if !tapeTried {
            tapeTried = true
            tape = JSONTape(file: jsonSource ?? file)
        }
        let t = tape
        dataLock.unlock()
        return t?.children(of: parent, skip: skip, count: min(count, 5000))
    }

    public func richText() -> [MDRun]? {
        switch info.preview {
        case "markdown":
            return Markdown.runs(String(decoding: UnsafeBufferPointer(start: file.base, count: file.size), as: UTF8.self))
        case "docx": return Office.docx(file)
        case "pptx": return Office.pptx(file)
        default: return nil
        }
    }

    /// A picture embedded in a Word or PowerPoint file. Only media folders are reachable.
    public func media(_ path: String, maxPixel: Int) -> Bitmap? {
        guard info.preview == "docx" || info.preview == "pptx",
              path.hasPrefix("word/media/") || path.hasPrefix("ppt/media/"), !path.contains(".."),
              let item = Zip.items(file).first(where: { $0.name == path }),
              let data = Zip.extract(file, item, limit: 64 << 20),
              let src = ImageSource.make(data as CFData), CGImageSourceGetCount(src) > 0 else { return nil }
        return Raster.image(src, maxPixel: maxPixel)
    }

    public func archiveEntries() -> [ArchiveEntry] {
        guard info.kind == "archive" else { return [] }
        return info.typeName == "tar archive" ? Tar.entries(file) : Zip.entries(file)
    }

    public struct Match {
        public let offset: Int
        public let row: Int
        public let column: Int
        public let length: Int
    }

    /// A newer search on the same document cancels an older one.
    public func find(_ needle: [UInt8], from: Int, backwards: Bool, raw: Bool = false) -> Match? {
        lock.lock()
        findGeneration += 1
        let generation = findGeneration
        lock.unlock()
        // `raw` searches the file's own bytes (the hex view); otherwise the text as displayed.
        let source = raw ? file : textSource
        let cancelled = { [self] () -> Bool in
            lock.lock()
            defer { lock.unlock() }
            return findGeneration != generation
        }
        guard let off = ByteSearch.find(source.base, source.size, needle: needle, from: from,
                                        backwards: backwards, cancelled: cancelled) else { return nil }
        if raw { return Match(offset: off, row: 0, column: 0, length: needle.count) }
        guard let (row, start) = text.row(containing: off) else {
            return Match(offset: off, row: 0, column: 0, length: 0)
        }
        let column = TextIndex.decode(textSource.base + start, off - start).utf16.count
        let length = TextIndex.decode(textSource.base + off, needle.count).utf16.count
        return Match(offset: off, row: row, column: column, length: length)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
