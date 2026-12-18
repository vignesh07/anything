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

/// Holds the vectorised, parallel index to exact agreement with the plain
/// sequential definition of a row, on inputs built to hit every edge.
final class FastIndexTests: XCTestCase {
    func makeFile(_ bytes: [UInt8]) throws -> MappedFile {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("anything-fi-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try MappedFile(fd: Darwin.open(url.path, O_RDONLY))
    }

    /// Every row by the reference rule, walking the file once from the top.
    func reference(_ f: MappedFile) -> [TextIndex.Row] {
        var st = TextIndex.State(offset: 0, line: 1, cont: false)
        var rows: [TextIndex.Row] = []
        while st.offset < f.size { rows.append(TextIndex.nextRow(f.base, f.size, &st)) }
        return rows
    }

    func check(_ bytes: [UInt8], segmentBytes: Int, _ label: String) throws {
        let f = try makeFile(bytes)
        let expected = reference(f)
        let index = TextIndex(file: f, language: nil, segmentBytes: segmentBytes)
        while !index.status().done { usleep(500) }
        let s = index.status()
        XCTAssertEqual(s.rows, expected.count, "\(label): row count")
        XCTAssertEqual(s.lines, expected.last?.line ?? 0, "\(label): line count")
        guard s.rows == expected.count, !expected.isEmpty else { return }
        let all = index.rows(start: 0, count: s.rows)
        for (i, e) in expected.enumerated() {
            let text = TextIndex.decode(f.base + e.start, e.end - e.start)
            if all.rows[i] != text || all.lines[i] != (e.cont ? 0 : e.line) {
                return XCTFail("\(label): row \(i) differs from the reference")
            }
        }
        // Random access must agree with reading from the top, wherever it lands.
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let r = Int.random(in: 0..<expected.count, using: &rng)
            let got = index.rows(start: r, count: 3)
            let e = expected[r]
            XCTAssertEqual(got.rows.first, TextIndex.decode(f.base + e.start, e.end - e.start), "\(label): random row \(r)")
            XCTAssertEqual(got.lines.first, e.cont ? 0 : e.line, "\(label): random line \(r)")
            let offset = Int.random(in: 0..<f.size, using: &rng)
            let found = index.row(containing: offset)
            let want = expected.lastIndex { $0.start <= offset }
            XCTAssertEqual(found?.row, want, "\(label): row containing offset \(offset)")
            XCTAssertEqual(found?.start, want.map { expected[$0].start }, "\(label): row start for offset \(offset)")
        }
    }

    func testAgreesWithReferenceOnAdversarialInputs() throws {
        var rng = SystemRandomNumberGenerator()
        func randomText(_ target: Int, longLines: Bool, crlf: Bool, trailing: Bool) -> [UInt8] {
            var out: [UInt8] = []
            while out.count < target {
                let roll = Int.random(in: 0..<100, using: &rng)
                let length = roll < 15 ? 0 : roll < 80 ? Int.random(in: 1..<90, using: &rng)
                    : longLines && roll > 96 ? Int.random(in: 1990..<7000, using: &rng) : Int.random(in: 60..<130, using: &rng)
                var made = 0
                while made < length {
                    switch Int.random(in: 0..<20, using: &rng) {
                    case 0: out += Array("é".utf8); made += 2
                    case 1: out += Array("😀".utf8); made += 4
                    case 2: out += Array("漢".utf8); made += 3
                    case 3: out.append(0x80); made += 1 // stray continuation byte
                    default: out.append(UInt8.random(in: 0x20..<0x7F, using: &rng)); made += 1
                    }
                }
                if crlf { out.append(0x0D) }
                out.append(0x0A)
            }
            if !trailing { out.removeLast(crlf ? 2 : 1) }
            return out
        }
        for segmentBytes in [64, 1000, 4096, 200_000, 32 << 20] {
            for (k, bytes) in [
                randomText(400_000, longLines: true, crlf: false, trailing: true),
                randomText(400_000, longLines: true, crlf: true, trailing: false),
                randomText(900_000, longLines: false, crlf: false, trailing: false),
            ].enumerated() {
                try check(bytes, segmentBytes: segmentBytes, "seg \(segmentBytes) text \(k)")
            }
        }
    }

    func testEdgeShapes() throws {
        let big = TextIndex.maxRowBytes
        let shapes: [(String, [UInt8])] = [
            ("only newlines", [UInt8](repeating: 0x0A, count: 5000)),
            ("no newline at all", [UInt8](repeating: 0x61, count: 300_000)),
            ("single byte", [0x61]),
            ("single newline", [0x0A]),
            ("exact row then newline", [UInt8](repeating: 0x61, count: big) + [0x0A, 0x62]),
            ("row plus one", [UInt8](repeating: 0x61, count: big + 1) + [0x0A]),
            ("all continuation bytes", [UInt8](repeating: 0x80, count: 9000)),
            ("newline on every 64th byte", (0..<20_000).map { $0 % 64 == 63 ? 0x0A : 0x61 }),
            ("newline at 63 and 64", (0..<20_000).map { $0 % 128 == 63 || $0 % 128 == 64 ? 0x0A : 0x61 }),
            ("long line across segments", [0x61, 0x0A] + [UInt8](repeating: 0x62, count: 50_000) + [0x0A, 0x63]),
            ("exactly 1024 rows", [UInt8]((0..<1024).flatMap { _ in [UInt8(0x61), 0x0A] })),
            ("exactly 1025 rows", [UInt8]((0..<1025).flatMap { _ in [UInt8(0x61), 0x0A] })),
        ]
        for (label, bytes) in shapes {
            for segmentBytes in [64, 100, 4096, 32 << 20] { try check(bytes, segmentBytes: segmentBytes, "\(label) seg \(segmentBytes)") }
        }
    }

    func testSearchAgreesWithNaiveScan() throws {
        var rng = SystemRandomNumberGenerator()
        let alphabet = Array("abcABC xyz\n-_.09".utf8)
        let hay = (0..<200_000).map { _ in alphabet.randomElement(using: &rng)! }
        let f = try makeFile(hay)
        func naive(_ needle: [UInt8], from: Int, backwards: Bool) -> Int? {
            let n = needle.count
            guard n > 0, n <= hay.count else { return nil }
            func at(_ i: Int) -> Bool { (0..<n).allSatisfy { ByteSearch.fold(hay[i + $0]) == ByteSearch.fold(needle[$0]) } }
            if backwards { return stride(from: min(from, hay.count - n), through: 0, by: -1).first(where: at) }
            return from > hay.count - n ? nil : (max(0, from)...(hay.count - n)).first(where: at)
        }
        for _ in 0..<400 {
            let length = Int.random(in: 1...9, using: &rng)
            // Half the needles are lifted from the haystack so matches are common.
            let needle: [UInt8]
            if Bool.random(using: &rng) {
                let at = Int.random(in: 0..<(hay.count - length), using: &rng)
                needle = Array(hay[at..<(at + length)])
            } else {
                needle = (0..<length).map { _ in alphabet.randomElement(using: &rng)! }
            }
            let from = Int.random(in: -5..<(hay.count + 5), using: &rng)
            for backwards in [false, true] {
                let got = ByteSearch.find(f.base, f.size, needle: needle, from: from, backwards: backwards) { false }
                XCTAssertEqual(got, naive(needle, from: from, backwards: backwards),
                               "needle \(String(decoding: needle, as: UTF8.self).debugDescription) from \(from) backwards \(backwards)")
            }
        }
        // Needle at the very end, at the very start, longer than the file, and empty.
        XCTAssertEqual(ByteSearch.find(f.base, f.size, needle: Array(hay.suffix(7)), from: hay.count - 7, backwards: false) { false }, hay.count - 7)
        XCTAssertEqual(ByteSearch.find(f.base, f.size, needle: Array(hay.prefix(7)), from: 0, backwards: true) { false }, 0)
        XCTAssertNil(ByteSearch.find(f.base, f.size, needle: hay + [0x61], from: 0, backwards: false) { false })
        XCTAssertNil(ByteSearch.find(f.base, f.size, needle: [], from: 0, backwards: false) { false })
    }
}
