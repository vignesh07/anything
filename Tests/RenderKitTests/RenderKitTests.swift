import CoreGraphics
import CoreText
import ImageIO
import XCTest
@testable import RenderKit
import Shared

final class RenderKitTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("anything-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func write(_ name: String, _ data: Data) -> URL {
        let url = dir.appendingPathComponent(name)
        try! data.write(to: url)
        return url
    }

    func open(_ url: URL) throws -> Document {
        let fd = Darwin.open(url.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        return try Document(fd: fd, name: url.lastPathComponent)
    }

    func doc(_ name: String, _ data: Data) throws -> Document { try open(write(name, data)) }

    func indexed(_ d: Document) -> TextIndex {
        let t = d.text
        while !t.status().done { usleep(1000) }
        return t
    }

    func allRows(_ d: Document) -> (rows: [String], lines: [Int]) {
        let t = indexed(d)
        let r = t.rows(start: 0, count: t.status().rows)
        return (r.rows, r.lines)
    }

    // MARK: Text rows

    func testBasicRowsAndLineEndings() throws {
        let r = allRows(try doc("a.txt", Data("a\nb\r\n\nc".utf8)))
        XCTAssertEqual(r.rows, ["a", "b", "", "c"])
        XCTAssertEqual(r.lines, [1, 2, 3, 4])
    }

    func testTrailingNewlineAddsNoRow() throws {
        XCTAssertEqual(allRows(try doc("a.txt", Data("a\n".utf8))).rows, ["a"])
    }

    func testEmptyFile() throws {
        let d = try doc("empty", Data())
        XCTAssertEqual(d.info.kind, "text")
        XCTAssertEqual(allRows(d).rows, [])
    }

    func testLongLineIsSplitIntoContinuationRows() throws {
        let text = String(repeating: "x", count: 5000) + "\ny"
        let r = allRows(try doc("long.txt", Data(text.utf8)))
        XCTAssertEqual(r.rows.map(\.count), [2000, 2000, 1000, 1])
        XCTAssertEqual(r.lines, [1, 0, 0, 2])
    }

    func testLineOfExactlyMaxBytesIsOneRow() throws {
        let text = String(repeating: "x", count: TextIndex.maxRowBytes) + "\nnext\n"
        let r = allRows(try doc("exact.txt", Data(text.utf8)))
        XCTAssertEqual(r.rows.map(\.count), [2000, 4])
        XCTAssertEqual(r.lines, [1, 2])
    }

    func testForcedBreakNeverSplitsUTF8() throws {
        for lead in 1995...2001 {
            let text = String(repeating: "a", count: lead) + String(repeating: "é😀", count: 900)
            let r = allRows(try doc("utf8-\(lead).txt", Data(text.utf8)))
            XCTAssertGreaterThan(r.rows.count, 1)
            XCTAssertEqual(r.rows.joined(), text)
            XCTAssertFalse(r.rows.joined().contains("\u{FFFD}"))
        }
    }

    func testControlCharactersAreMadeVisible() throws {
        let r = allRows(try doc("ctl.txt", Data([0x61, 0x1B, 0x5B, 0x62, 0x09, 0x63, 0x7F, 0x0A])))
        XCTAssertEqual(r.rows, ["a\u{241B}[b\tc\u{2421}"])
    }

    func testLargeFileRandomAccessAndFind() throws {
        var s = ""
        s.reserveCapacity(4_000_000)
        for i in 0..<300_000 { s += "line \(i)\n" }
        let d = try doc("big.log", Data(s.utf8))
        let t = indexed(d)
        XCTAssertEqual(t.status().rows, 300_000)
        XCTAssertEqual(t.status().lines, 300_000)
        XCTAssertEqual(t.rows(start: 299_999, count: 5).rows, ["line 299999"])
        XCTAssertEqual(t.rows(start: 123_456, count: 2).rows, ["line 123456", "line 123457"])
        XCTAssertEqual(t.rows(start: 123_456, count: 2).lines, [123_457, 123_458])
        XCTAssertEqual(t.rows(start: 300_000, count: 5).rows, [])

        let m = try XCTUnwrap(d.find(Array("LINE 250000".utf8), from: 0, backwards: false))
        XCTAssertEqual(m.row, 250_000)
        XCTAssertEqual(m.column, 0)
        XCTAssertEqual(m.length, 11)
        XCTAssertNil(d.find(Array("no such thing".utf8), from: 0, backwards: false))
    }

    func testFindDirectionsAndColumns() throws {
        let d = try doc("f.txt", Data("héllo Foo\nbar foo\nFOO".utf8))
        let first = try XCTUnwrap(d.find(Array("foo".utf8), from: 0, backwards: false))
        XCTAssertEqual([first.row, first.column, first.length], [0, 6, 3])
        let second = try XCTUnwrap(d.find(Array("foo".utf8), from: first.offset + 1, backwards: false))
        XCTAssertEqual([second.row, second.column], [1, 4])
        let last = try XCTUnwrap(d.find(Array("foo".utf8), from: d.file.size, backwards: true))
        XCTAssertEqual([last.row, last.column], [2, 0])
        let back = try XCTUnwrap(d.find(Array("foo".utf8), from: last.offset - 1, backwards: true))
        XCTAssertEqual(back.offset, second.offset)
        XCTAssertNil(d.find(Array("foo".utf8), from: first.offset - 1, backwards: true))
    }

    // MARK: Sniffing

    func testSniffsTextAndBinary() throws {
        XCTAssertEqual(try doc("x.json", Data("{\"a\": 1}".utf8)).info.typeName, "JSON")
        XCTAssertEqual(try doc("noext", Data("hello".utf8)).info.kind, "text")
        let bin = try doc("x.bin", Data([0, 1, 2, 3, 0xFF, 0xFE, 0, 0]))
        XCTAssertEqual(bin.info.kind, "binary")
        let ls = try open(URL(fileURLWithPath: "/bin/ls"))
        XCTAssertEqual(ls.info.kind, "binary")
        XCTAssertTrue(ls.info.typeName.hasPrefix("Mach-O"))
        XCTAssertEqual(ls.file.data(offset: 0, count: 4).count, 4)
        XCTAssertEqual(ls.file.data(offset: ls.file.size - 2, count: 100).count, 2)
        XCTAssertEqual(ls.file.data(offset: ls.file.size, count: 100).count, 0)
    }

    func testBinaryCanStillBeReadAsText() throws {
        let d = try doc("x.bin", Data([0x00, 0x41, 0x0A, 0xFF, 0x42]))
        XCTAssertEqual(allRows(d).rows, ["\u{2400}A", "\u{FFFD}B"])
    }

    // MARK: Images

    func makePNG(_ w: Int, _ h: Int) -> Data {
        let ctx = Raster.context(w, h)!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    func testImageDecodesToRawPixels() throws {
        let d = try doc("r.png", makePNG(400, 200))
        XCTAssertEqual(d.info.kind, "image")
        XCTAssertEqual(d.info.pixelWidth, 400)
        XCTAssertEqual(d.info.pixelHeight, 200)
        let b = try XCTUnwrap(d.image(maxPixel: 100))
        XCTAssertEqual([b.width, b.height], [100, 50])
        XCTAssertEqual(b.data.count, b.bytesPerRow * b.height)
        // BGRA: opaque red
        XCTAssertEqual([UInt8](b.data.prefix(4)), [0, 0, 255, 255])
        let full = try XCTUnwrap(d.image(maxPixel: 100_000))
        XCTAssertEqual([full.width, full.height], [400, 200])
    }

    func testCorruptImageFallsBackInsteadOfFailing() throws {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bytes += (0..<500).map { _ in UInt8.random(in: 0...255) }
        let d = try doc("bad.png", Data(bytes))
        XCTAssertNotEqual(d.info.kind, "image")
        XCTAssertNotNil(d.info.note)
        XCTAssertNil(d.image(maxPixel: 100))
    }

    // MARK: PDF

    func testPDFPagesRender() throws {
        let url = dir.appendingPathComponent("t.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        for _ in 0..<2 {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        let d = try open(url)
        XCTAssertEqual(d.info.kind, "pdf")
        XCTAssertEqual(d.info.pageSizes?.count, 2)
        XCTAssertEqual(d.info.pageSizes?.first, [300, 400])
        let b = try XCTUnwrap(d.pdfPage(1, pixelWidth: 600))
        XCTAssertEqual([b.width, b.height], [600, 800])
        // Row 0 is the top of the page: white. The bottom half is blue.
        XCTAssertEqual([UInt8](b.data.prefix(4)), [255, 255, 255, 255])
        XCTAssertEqual([UInt8](b.data.suffix(4)), [255, 0, 0, 255])
        XCTAssertNil(d.pdfPage(2, pixelWidth: 600))
        XCTAssertNil(d.pdfPage(-1, pixelWidth: 600))
    }

    func testPDFTextGeometryAndFind() throws {
        let url = dir.appendingPathComponent("text.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        for word in ["Hello World", "Second page here"] {
            ctx.beginPDFPage(nil)
            let font = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: word, attributes: [kCTFontAttributeName as NSAttributedString.Key: font]))
            ctx.textPosition = CGPoint(x: 50, y: 300)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        let d = try open(url)
        let t = try XCTUnwrap(d.pdfText(0))
        XCTAssertTrue(t.string.hasPrefix("Hello World"))
        XCTAssertGreaterThanOrEqual(t.rects.count, 11 * 4)
        // "H" is drawn with its baseline 300pt up a 400pt page: about 80-100pt from the top.
        XCTAssertEqual(t.rects[0], 50, accuracy: 3)
        XCTAssertGreaterThan(t.rects[1], 75)
        XCTAssertLessThan(t.rects[1] + t.rects[3], 110)
        // Characters advance left to right.
        XCTAssertGreaterThan(t.rects[6 * 4], t.rects[0] + 40)
        // Boxes must stay aligned with the string after a line break (PDFKit's
        // characterBounds(at:) does not, which once put highlights on the wrong word).
        let ns = t.string as NSString
        let w = ns.range(of: "W").location
        let width = CTLineGetOffsetForStringIndex(CTLineCreateWithAttributedString(NSAttributedString(
            string: "Hello ", attributes: [kCTFontAttributeName as NSAttributedString.Key: CTFontCreateWithName("Helvetica" as CFString, 20, nil)])), 6, nil)
        XCTAssertEqual(CGFloat(t.rects[w * 4]), 50 + width, accuracy: 2)

        let m = try XCTUnwrap(d.pdfFind("WORLD", page: 0, index: 0, backwards: false))
        XCTAssertEqual([m.page, m.index, m.length], [0, 6, 5])
        let next = try XCTUnwrap(d.pdfFind("page", page: 0, index: 7, backwards: false))
        XCTAssertEqual([next.page, next.index], [1, 7])
        // "Second": the only "o" on page 2 is at index 3.
        let back = try XCTUnwrap(d.pdfFind("o", page: 1, index: 4, backwards: true))
        XCTAssertEqual([back.page, back.index], [1, 3])
        // A match must end at or before the start index, so this falls back to "World" on page 1.
        let prev = try XCTUnwrap(d.pdfFind("o", page: 1, index: 3, backwards: true))
        XCTAssertEqual([prev.page, prev.index], [0, 7])
        XCTAssertNil(d.pdfFind("absent", page: 0, index: 0, backwards: false))
        XCTAssertNil(d.pdfText(5))
        XCTAssertNil(d.pdfText(-1))
    }

    func testGarbagePDFDoesNotCrash() throws {
        let d = try doc("bad.pdf", Data("%PDF-1.7\nthis is not really a pdf\n".utf8))
        XCTAssertNotEqual(d.info.kind, "pdf")
    }

    // MARK: ZIP

    func testZipListing() throws {
        let a = write("alpha.txt", Data(String(repeating: "hello ", count: 1000).utf8))
        _ = write("beta.txt", Data("b".utf8))
        let zip = dir.appendingPathComponent("z.zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.currentDirectoryURL = dir
        p.arguments = ["-q", zip.path, a.lastPathComponent, "beta.txt"]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let d = try open(zip)
        XCTAssertEqual(d.info.kind, "archive")
        let e = d.archiveEntries()
        XCTAssertEqual(e.map(\.name), ["alpha.txt", "beta.txt"])
        XCTAssertEqual(e[0].size, 6000)
        XCTAssertLessThan(e[0].compressedSize, 6000)

        // Truncated and hostile archives must list nothing rather than crash.
        let whole = try Data(contentsOf: zip)
        XCTAssertEqual(try doc("cut.zip", whole.prefix(whole.count / 2)).archiveEntries().count, 0)
        var evil = whole
        evil.replaceSubrange((evil.count - 6)..<(evil.count - 2), with: [0xF0, 0xFF, 0xFF, 0x7F])
        XCTAssertEqual(try doc("evil.zip", evil).archiveEntries().count, 0)
    }

    func testDirectoryIsRejected() {
        let fd = Darwin.open(dir.path, O_RDONLY)
        XCTAssertThrowsError(try Document(fd: fd, name: "dir"))
    }
}

final class HighlightTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("anything-hl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Returns, per row, the highlighted substrings with their token.
    func tokens(_ name: String, _ text: String, start: Int = 0, count: Int = 1000) throws -> [[String]] {
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        let d = try Document(fd: Darwin.open(url.path, O_RDONLY), name: name)
        let t = d.text
        while !t.status().done { usleep(1000) }
        let r = t.rows(start: start, count: count)
        var out: [[String]] = []
        var p = 0
        for row in r.rows {
            guard p < r.spans.count else { out.append([]); continue }
            let n = Int(r.spans[p])
            p += 1
            let units = Array(row.utf16)
            var found: [String] = []
            for k in 0..<n {
                let at = Int(r.spans[p + k * 3]), len = Int(r.spans[p + k * 3 + 1])
                let tok = Tok(rawValue: r.spans[p + k * 3 + 2])!
                found.append("\(tok):" + String(decoding: units[at..<(at + len)], as: UTF16.self))
            }
            p += n * 3
            out.append(found)
        }
        return out
    }

    func testSwiftTokens() throws {
        let rows = try tokens("a.swift", "let x = foo(\"hi\", 42) // done\nfinal class Thing: Base {}")
        XCTAssertEqual(rows[0], ["keyword:let", "function:foo", "string:\"hi\"", "number:42", "comment:// done"])
        XCTAssertEqual(rows[1], ["keyword:final", "keyword:class", "type:Thing", "type:Base"])
    }

    func testBlockCommentStateSurvivesCheckpoints() throws {
        // The comment spans more rows than one index checkpoint covers.
        let text = "/* start\n" + String(repeating: "let hidden = 1\n", count: 3000) + "end */ let shown = 2\n"
        let rows = try tokens("b.swift", text, start: 2500, count: 600)
        XCTAssertEqual(rows[0], ["comment:let hidden = 1"])
        XCTAssertEqual(rows[500], ["comment:let hidden = 1"])
        XCTAssertEqual(rows.last, ["comment:end */", "keyword:let", "number:2"])
    }

    func testMultilineStringAndEscapes() throws {
        let rows = try tokens("a.py", "x = \"\"\"doc\nstill # not comment\n\"\"\" + 'a\\'b' # real")
        XCTAssertEqual(rows[0], ["string:\"\"\"doc"])
        XCTAssertEqual(rows[1], ["string:still # not comment"])
        XCTAssertEqual(rows[2], ["string:\"\"\"", "string:'a\\'b'", "comment:# real"])
    }

    func testJSONKeysAndValues() throws {
        let rows = try tokens("a.json", "{\"name\": \"v\", \"n\": 1.5, \"ok\": true}")
        XCTAssertEqual(rows[0], ["key:\"name\"", "string:\"v\"", "key:\"n\"", "number:1.5", "key:\"ok\"", "number:true"])
    }

    func testMarkup() throws {
        let rows = try tokens("a.html", "<a href=\"x\">t &amp; u</a><!-- c\nstill --><br>")
        XCTAssertEqual(rows[0], ["tag:<a", "key:href", "string:\"x\"", "number:&amp;", "tag:</a", "comment:<!-- c"])
        XCTAssertEqual(rows[1], ["comment:still -->", "tag:<br"])
    }

    func testUnknownAndBinaryFilesGetNoSpans() throws {
        XCTAssertEqual(try tokens("notes.txt", "let x = 1"), [[]])
        XCTAssertEqual(try tokens("data.swift", "let x\u{0}= 1"), [[]])
    }

    func testNonASCIITextKeepsSpansAligned() throws {
        let rows = try tokens("u.swift", "let s = \"héllo 😀\" // ünï")
        XCTAssertEqual(rows[0], ["keyword:let", "string:\"héllo 😀\"", "comment:// ünï"])
    }
}

final class MarkdownTests: XCTestCase {
    func testRuns() throws {
        let md = """
        # Title

        Some **bold**, *soft* and `code` with a [link](https://example.com) and ![alt](https://tracker.example/p.png).

        - one
        - two

        ```swift
        let x = 1
        ```

        > quoted

        | a | b |
        |---|---|
        | 1 | 2 |
        """
        let runs = try XCTUnwrap(Markdown.runs(md))
        func run(_ text: String) -> MDRun? { runs.first { $0.text == text } }
        for r in runs { print("MD", r.text.debugDescription, r.blocks.map { "\($0.kind)\($0.n.map(String.init) ?? "")#\($0.id)" }, r.bold, r.italic, r.code, r.image, r.link ?? "") }
        XCTAssertEqual(run("Title")?.blocks.first?.kind, "h")
        XCTAssertEqual(run("Title")?.blocks.first?.n, 1)
        XCTAssertEqual(run("bold")?.bold, true)
        XCTAssertEqual(run("soft")?.italic, true)
        XCTAssertEqual(run("code")?.code, true)
        XCTAssertEqual(run("link")?.link, "https://example.com")
        XCTAssertEqual(run("alt")?.image, true)
        XCTAssertEqual(run("one")?.blocks.map(\.kind), ["p", "li", "ul"])
        XCTAssertEqual(run("two")?.blocks.first { $0.kind == "li" }?.n, 2)
        XCTAssertEqual(runs.first { $0.blocks.first?.kind == "code" }?.text, "let x = 1\n")
        XCTAssertEqual(run("quoted")?.blocks.map(\.kind), ["p", "quote"])
        XCTAssertEqual(runs.filter { $0.blocks.first?.kind == "td" }.map(\.text), ["a", "b", "1", "2"])
    }

    func testHostileInputDoesNotCrash() {
        _ = Markdown.runs(String(repeating: "[", count: 50_000))
        _ = Markdown.runs(String(repeating: "> ", count: 20_000) + "x")
        _ = Markdown.runs(String(repeating: "*a ", count: 50_000))
        _ = Markdown.runs("\u{0}\u{FFFD}| | |\n|-|\n" + String(repeating: "|", count: 10_000))
    }
}
