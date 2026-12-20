import AVFoundation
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

final class DataViewTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("anything-dv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func doc(_ name: String, _ text: String) throws -> Document {
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return try Document(fd: Darwin.open(url.path, O_RDONLY), name: name)
    }

    func table(_ d: Document) -> TableInfo {
        var info = d.tableInfo()!
        while !info.done { usleep(1000); info = d.tableInfo()! }
        return info
    }

    // MARK: CSV

    func testCSVQuotingAndEmbeddedNewlines() throws {
        let d = try doc("a.csv", "name,note,n\r\n\"Smith, J\",\"said \"\"hi\"\"\",1\n\"two\nlines\",plain,2\nlast,,3")
        XCTAssertEqual(d.info.preview, "table")
        let info = table(d)
        XCTAssertEqual(info.sheets[0].rows, 4)
        XCTAssertEqual(info.sheets[0].columns, 3)
        XCTAssertTrue(info.headerRow)
        XCTAssertEqual(d.tableRows(sheet: 0, start: 0, count: 10), [
            ["name", "note", "n"], ["Smith, J", "said \"hi\"", "1"], ["two lines", "plain", "2"], ["last", "", "3"],
        ])
        XCTAssertEqual(d.tableRows(sheet: 0, start: 3, count: 10), [["last", "", "3"]])
    }

    func testDelimiterIsSniffed() throws {
        // Indexing is asynchronous; wait for it as the app does before reading rows.
        let semicolons = try doc("s.csv", "a;b;c\n1;2,5;3\n")
        _ = table(semicolons)
        XCTAssertEqual(semicolons.tableRows(sheet: 0, start: 1, count: 1), [["1", "2,5", "3"]])
        let tabs = try doc("t.tsv", "a\tb\n1,2\t3\n")
        _ = table(tabs)
        XCTAssertEqual(tabs.tableRows(sheet: 0, start: 1, count: 1), [["1,2", "3"]])
    }

    func testLargeCSVRandomAccessAndFind() throws {
        var s = "id,name,value\n"
        for i in 0..<100_000 { s += "\(i),item \(i),\(i * 3)\n" }
        let d = try doc("big.csv", s)
        XCTAssertEqual(table(d).sheets[0].rows, 100_001)
        XCTAssertEqual(d.tableRows(sheet: 0, start: 99_999, count: 5), [["99998", "item 99998", "299994"], ["99999", "item 99999", "299997"]])
        let hit = try XCTUnwrap(d.tableFind(sheet: 0, query: "ITEM 54321", row: 0, column: 0, backwards: false))
        XCTAssertEqual([hit.row, hit.column], [54322, 1])
        let back = try XCTUnwrap(d.tableFind(sheet: 0, query: "item 7", row: 100_000, column: 2, backwards: true))
        XCTAssertEqual([back.row, back.column], [80_000, 1])
        XCTAssertNil(d.tableFind(sheet: 0, query: "absent", row: 0, column: 0, backwards: false))
    }

    func testUnbalancedQuoteDoesNotSwallowTheFile() throws {
        let d = try doc("q.csv", "a,b\n\"open,1\n" + String(repeating: "x,y\n", count: 600_000))
        XCTAssertGreaterThan(table(d).sheets[0].rows, 1000)
    }

    // MARK: Excel

    func makeWorkbook() throws -> URL {
        let root = dir.appendingPathComponent("book")
        let files: [String: String] = [
            "[Content_Types].xml": "<Types/>",
            "xl/workbook.xml": """
            <workbook xmlns:r="r"><sheets><sheet name="Sales" sheetId="1" r:id="rId1"/><sheet name="Notes &amp; more" sheetId="2" r:id="rId2"/></sheets></workbook>
            """,
            "xl/_rels/workbook.xml.rels": """
            <Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Target="worksheets/other.xml"/></Relationships>
            """,
            "xl/sharedStrings.xml": "<sst><si><t>Region</t></si><si><r><t>Rich</t></r><r><t> text</t></r></si><si><t>North</t><rPh><t>ignored</t></rPh></si></sst>",
            "xl/styles.xml": """
            <styleSheet><numFmts><numFmt numFmtId="164" formatCode="yyyy-mm-dd"/><numFmt numFmtId="165" formatCode="[Red]#,##0.00"/></numFmts>
            <cellStyleXfs><xf numFmtId="14"/></cellStyleXfs>
            <cellXfs><xf numFmtId="0"/><xf numFmtId="164"/><xf numFmtId="9"/><xf numFmtId="165"/><xf numFmtId="22"/></cellXfs></styleSheet>
            """,
            "xl/worksheets/sheet1.xml": """
            <worksheet><sheetData>
            <row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="D1" t="inlineStr"><is><t>Inline</t></is></c></row>
            <row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2"><v>1234.5</v></c><c r="C2" s="1"><v>45000</v></c><c r="D2" s="2"><v>0.25</v></c></row>
            <row r="4"><c r="A4" t="b"><v>1</v></c><c r="B4"><v>0.30000000000000004</v></c><c r="C4" s="4"><v>45000.5</v></c><c r="D4" s="3"><v>42</v></c><c r="E4" t="str"><f>A1&amp;"x"</f><v>formula result</v></c></row>
            </sheetData></worksheet>
            """,
            "xl/worksheets/other.xml": "<worksheet><sheetData><row><c t=\"s\"><v>99</v></c><c><v>7</v></c></row></sheetData></worksheet>",
        ]
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let out = dir.appendingPathComponent("book.xlsx")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.currentDirectoryURL = root
        p.arguments = ["-q", "-r", out.path, "."]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return out
    }

    func testWorkbookSheetsValuesDatesAndPercentages() throws {
        let url = try makeWorkbook()
        let d = try Document(fd: Darwin.open(url.path, O_RDONLY), name: "book.xlsx")
        XCTAssertEqual(d.info.preview, "table")
        let info = try XCTUnwrap(d.tableInfo())
        XCTAssertEqual(info.sheets.map(\.name), ["Sales", "Notes & more"])
        XCTAssertEqual(info.sheets[0].rows, 4)
        XCTAssertEqual(info.sheets[0].columns, 5)
        XCTAssertFalse(info.headerRow)
        let rows = d.tableRows(sheet: 0, start: 0, count: 10)
        XCTAssertEqual(rows[0], ["Region", "Rich text", "", "Inline"])
        XCTAssertEqual(rows[1], ["North", "1234.5", "2023-03-15", "25%"])
        XCTAssertEqual(rows[2], [], "a row missing from the file stays blank so numbering matches Excel")
        XCTAssertEqual(rows[3], ["TRUE", "0.3", "2023-03-15 12:00", "42", "formula result"])
        // A shared-string index that does not exist yields an empty cell, not a crash.
        XCTAssertEqual(d.tableRows(sheet: 1, start: 0, count: 5), [["", "7"]])
        XCTAssertEqual(d.tableRows(sheet: 9, start: 0, count: 5), [])
        let hit = try XCTUnwrap(d.tableFind(sheet: 0, query: "inline", row: 0, column: 0, backwards: false))
        XCTAssertEqual([hit.row, hit.column], [0, 3])
    }

    func testDateFormatDetection() {
        XCTAssertTrue(Workbook.isDateFormat(id: 14, code: nil))
        XCTAssertTrue(Workbook.isDateFormat(id: 164, code: "dd/mm/yyyy"))
        XCTAssertTrue(Workbook.isDateFormat(id: 164, code: "h:mm AM/PM"))
        XCTAssertFalse(Workbook.isDateFormat(id: 164, code: "[Red]#,##0.00"))
        XCTAssertFalse(Workbook.isDateFormat(id: 164, code: "0.00\" days\""))
        XCTAssertFalse(Workbook.isDateFormat(id: 0, code: "General"))
        XCTAssertFalse(Workbook.isDateFormat(id: 2, code: nil))
    }

    func testZipBombIsBounded() throws {
        // 300 MB of zeros compresses to a few hundred KB; extraction must refuse it.
        let big = dir.appendingPathComponent("zeros.bin")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let h = try FileHandle(forWritingTo: big)
        try h.truncate(atOffset: 300 << 20)
        try h.close()
        let out = dir.appendingPathComponent("bomb.zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.currentDirectoryURL = dir
        p.arguments = ["-q", out.path, "zeros.bin"]
        try p.run()
        p.waitUntilExit()
        let f = try MappedFile(fd: Darwin.open(out.path, O_RDONLY))
        let item = try XCTUnwrap(Zip.items(f).first)
        XCTAssertEqual(item.size, 300 << 20)
        XCTAssertNil(Zip.extract(f, item))
        XCTAssertNotNil(Zip.extract(f, item, limit: 400 << 20).map { $0.count == 300 << 20 ? true : nil } ?? nil)
    }

    // MARK: JSON

    func testJSONTree() throws {
        let d = try doc("a.json", "\u{FEFF} {\"name\": \"A\\u00e9\\n\", \"n\": -1.5e3, \"ok\": true, \"none\": null, \"list\": [1, [], {\"deep\": false}], \"empty\": {}} \n")
        XCTAssertEqual(d.info.preview, "json")
        let root = try XCTUnwrap(d.jsonNodes(parent: -1, skip: 0, count: 10))
        XCTAssertEqual(root.total, 1)
        XCTAssertEqual(root.items[0].kind, 0)
        XCTAssertEqual(root.items[0].count, 6)
        let top = try XCTUnwrap(d.jsonNodes(parent: root.items[0].id, skip: 0, count: 10)).items
        XCTAssertEqual(top.map(\.key), ["name", "n", "ok", "none", "list", "empty"])
        XCTAssertEqual(top.map(\.kind), [2, 3, 4, 6, 1, 0])
        XCTAssertEqual(top[0].value, "Aé\n")
        XCTAssertEqual(top[1].value, "-1.5e3")
        XCTAssertEqual(top[4].count, 3)
        let list = try XCTUnwrap(d.jsonNodes(parent: top[4].id, skip: 1, count: 10))
        XCTAssertEqual(list.total, 3)
        XCTAssertEqual(list.items.map(\.kind), [1, 0])
        XCTAssertNil(list.items[0].key)
        let deep = try XCTUnwrap(d.jsonNodes(parent: list.items[1].id, skip: 0, count: 10)).items
        XCTAssertEqual(deep.map(\.key), ["deep"])
        XCTAssertEqual(deep[0].kind, 5)
    }

    func testJSONPagingOverALargeArray() throws {
        let d = try doc("big.json", "[" + (0..<200_000).map(String.init).joined(separator: ",") + "]")
        let root = try XCTUnwrap(d.jsonNodes(parent: -1, skip: 0, count: 1)).items[0]
        XCTAssertEqual(root.count, 200_000)
        let page = try XCTUnwrap(d.jsonNodes(parent: root.id, skip: 199_998, count: 50))
        XCTAssertEqual(page.items.map(\.value), ["199998", "199999"])
    }

    func testInvalidAndHostileJSONIsRejectedSafely() throws {
        for (i, bad) in ["{\"a\": }", "[1, 2", "{\"a\" 1}", "nul", "[1] trailing", "\"unterminated", "{\"a\":1,}", ""].enumerated() {
            XCTAssertNil(try doc("bad\(i).json", bad).jsonNodes(parent: -1, skip: 0, count: 1), "should reject: \(bad)")
        }
        // Nesting far past the depth limit must fail cleanly rather than overflow the stack.
        XCTAssertNil(try doc("deep.json", String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)).jsonNodes(parent: -1, skip: 0, count: 1))
        // Asking for nodes that do not exist returns nothing.
        let ok = try doc("ok.json", "[1]")
        XCTAssertEqual(ok.jsonNodes(parent: 999, skip: 0, count: 5)?.items.count, 0)
        XCTAssertEqual(ok.jsonNodes(parent: 0, skip: -3, count: 5)?.items.count, 0)
    }
}

final class OfficeTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("anything-of-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Zips a set of members into a file and opens it.
    func package(_ name: String, _ files: [String: Data]) throws -> Document {
        let root = dir.appendingPathComponent(name + ".d")
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let out = dir.appendingPathComponent(name)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.currentDirectoryURL = root
        p.arguments = ["-q", "-r", out.path, "."]
        try p.run()
        p.waitUntilExit()
        return try Document(fd: Darwin.open(out.path, O_RDONLY), name: name)
    }

    func png(_ w: Int, _ h: Int) -> Data {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    func testWordDocument() throws {
        let document = """
        <w:document xmlns:w="w" xmlns:r="r" xmlns:a="a"><w:body>
        <w:p><w:pPr><w:pStyle w:val="H1"/></w:pPr><w:r><w:t>Report</w:t></w:r></w:p>
        <w:p><w:r><w:t xml:space="preserve">Plain </w:t></w:r><w:r><w:rPr><w:b/><w:i w:val="0"/></w:rPr><w:t>bold</w:t></w:r>
          <w:hyperlink r:id="rLink"><w:r><w:t>link</w:t></w:r></w:hyperlink></w:p>
        <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>first</w:t></w:r></w:p>
        <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>second</w:t></w:r></w:p>
        <w:p><w:pPr><w:numPr><w:ilvl w:val="1"/><w:numId w:val="2"/></w:numPr></w:pPr><w:r><w:t>nested bullet</w:t></w:r></w:p>
        <w:tbl><w:tr><w:tc><w:p><w:r><w:t>A1</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>B1</w:t></w:r></w:p></w:tc></w:tr>
               <w:tr><w:tc><w:p><w:r><w:t>A2</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>B2</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
        <w:p><w:r><w:drawing><a:blip r:embed="rImg"/></w:drawing></w:r></w:p>
        <w:p><w:r><w:drawing><a:blip r:embed="rEvil"/></w:drawing></w:r></w:p>
        </w:body></w:document>
        """
        let d = try package("r.docx", [
            "word/document.xml": Data(document.utf8),
            "word/_rels/document.xml.rels": Data("""
            <Relationships><Relationship Id="rLink" Target="https://example.com/x" TargetMode="External"/>
            <Relationship Id="rImg" Target="media/image1.png"/><Relationship Id="rEvil" Target="../../../etc/passwd"/></Relationships>
            """.utf8),
            "word/styles.xml": Data("<w:styles xmlns:w=\"w\"><w:style w:styleId=\"H1\"><w:name w:val=\"heading 1\"/></w:style></w:styles>".utf8),
            "word/numbering.xml": Data("""
            <w:numbering xmlns:w="w"><w:abstractNum w:abstractNumId="0"><w:lvl w:ilvl="0"><w:numFmt w:val="decimal"/></w:lvl></w:abstractNum>
            <w:abstractNum w:abstractNumId="5"><w:lvl w:ilvl="1"><w:numFmt w:val="bullet"/></w:lvl></w:abstractNum>
            <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num><w:num w:numId="2"><w:abstractNumId w:val="5"/></w:num></w:numbering>
            """.utf8),
            "word/media/image1.png": png(40, 20),
        ])
        XCTAssertEqual(d.info.preview, "docx")
        XCTAssertEqual(d.info.typeName, "Word document")
        let runs = try XCTUnwrap(d.richText())
        func run(_ text: String) -> MDRun? { runs.first { $0.text == text } }
        XCTAssertEqual(run("Report")?.blocks.first?.kind, "h")
        XCTAssertEqual(run("Report")?.blocks.first?.n, 1)
        XCTAssertEqual(run("bold")?.bold, true)
        XCTAssertEqual(run("bold")?.italic, false)
        XCTAssertEqual(run("Plain ")?.bold, false)
        XCTAssertEqual(run("link")?.link, "https://example.com/x")
        XCTAssertEqual(run("first")?.blocks.map(\.kind), ["p", "li", "ol"])
        XCTAssertEqual(run("first")?.blocks[1].n, 1)
        XCTAssertEqual(run("second")?.blocks[1].n, 2)
        XCTAssertEqual(run("nested bullet")?.blocks.map(\.kind), ["p", "li", "ul", "li", "ul"])
        XCTAssertEqual(run("B2")?.blocks.map(\.kind), ["td", "tr", "table"])
        XCTAssertEqual(run("B2")?.blocks[0].n, 1)
        XCTAssertEqual(run("B2")?.blocks[1].n, 1)
        XCTAssertNotEqual(run("A1")?.blocks[1].id, run("A2")?.blocks[1].id)
        let pictures = runs.filter { $0.image }.compactMap(\.media)
        XCTAssertEqual(pictures.first, "word/media/image1.png")
        let bitmap = try XCTUnwrap(d.media("word/media/image1.png", maxPixel: 100))
        XCTAssertEqual([bitmap.width, bitmap.height], [40, 20])
        // A relationship pointing outside the package must not be readable.
        for path in pictures.dropFirst() + ["../etc/passwd", "word/document.xml", "word/media/../document.xml", "/etc/passwd"] {
            XCTAssertNil(d.media(path, maxPixel: 100), "should refuse \(path)")
        }
    }

    func testPowerPoint() throws {
        func slide(_ title: String, _ body: [String], picture: Bool = false) -> Data {
            let bullets = body.enumerated().map { "<a:p><a:pPr lvl=\"\($0.offset)\"/><a:r><a:rPr b=\"1\"/><a:t>\($0.element)</a:t></a:r></a:p>" }.joined()
            return Data("""
            <p:sld xmlns:p="p" xmlns:a="a" xmlns:r="r"><p:cSld><p:spTree>
            <p:sp><p:nvSpPr><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr><p:txBody><a:p><a:r><a:t>\(title)</a:t></a:r></a:p></p:txBody></p:sp>
            <p:sp><p:nvSpPr><p:nvPr><p:ph type="body"/></p:nvPr></p:nvSpPr><p:txBody>\(bullets)</p:txBody></p:sp>
            \(picture ? "<p:pic><p:blipFill><a:blip r:embed=\"rId9\"/></p:blipFill></p:pic>" : "")
            </p:spTree></p:cSld></p:sld>
            """.utf8)
        }
        let d = try package("deck.pptx", [
            "ppt/presentation.xml": Data("<p:presentation xmlns:p=\"p\" xmlns:r=\"r\"><p:sldIdLst><p:sldId r:id=\"rB\"/><p:sldId r:id=\"rA\"/></p:sldIdLst></p:presentation>".utf8),
            "ppt/_rels/presentation.xml.rels": Data("<Relationships><Relationship Id=\"rA\" Target=\"slides/slide1.xml\"/><Relationship Id=\"rB\" Target=\"slides/slide2.xml\"/></Relationships>".utf8),
            "ppt/slides/slide1.xml": slide("Second in order", ["one"]),
            "ppt/slides/slide2.xml": slide("First in order", ["top", "nested"], picture: true),
            "ppt/slides/_rels/slide2.xml.rels": Data("<Relationships><Relationship Id=\"rId9\" Target=\"../media/pic.png\"/></Relationships>".utf8),
            "ppt/media/pic.png": png(30, 30),
        ])
        XCTAssertEqual(d.info.preview, "pptx")
        let runs = try XCTUnwrap(d.richText())
        let texts = runs.map(\.text).filter { !$0.isEmpty }
        // The slide list, not the file names, decides the order.
        XCTAssertEqual(texts, ["SLIDE 1", "First in order", "top", "nested", "SLIDE 2", "Second in order", "one"])
        XCTAssertEqual(runs.first { $0.text == "First in order" }?.blocks.first?.n, 2)
        XCTAssertEqual(runs.first { $0.text == "top" }?.blocks.map(\.kind), ["p", "li", "ul"])
        XCTAssertEqual(runs.first { $0.text == "nested" }?.blocks.map(\.kind), ["p", "li", "ul", "li", "ul"])
        XCTAssertEqual(runs.first { $0.text == "top" }?.bold, true)
        XCTAssertEqual(runs.first { $0.image }?.media, "ppt/media/pic.png")
        XCTAssertNotNil(d.media("ppt/media/pic.png", maxPixel: 64))
        XCTAssertEqual(runs.filter { $0.blocks.first?.kind == "hr" }.count, 1)
    }

    func testIWorkFilesShowTheirEmbeddedPreview() throws {
        let pdfURL = dir.appendingPathComponent("p.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let ctx = CGContext(pdfURL as CFURL, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        ctx.textPosition = CGPoint(x: 20, y: 50)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Embedded preview", attributes: [
            kCTFontAttributeName as NSAttributedString.Key: CTFontCreateWithName("Helvetica" as CFString, 14, nil)])), ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        let pages = try package("doc.pages", ["Index/Document.iwa": Data([1, 2, 3]), "QuickLook/Preview.pdf": try Data(contentsOf: pdfURL)])
        XCTAssertEqual(pages.info.kind, "pdf")
        XCTAssertEqual(pages.info.pageSizes?.first, [200, 100])
        XCTAssertEqual(pages.info.typeName, "Pages document (ZIP container)")
        XCTAssertNotNil(pages.info.note)
        XCTAssertNotNil(pages.pdfPage(0, pixelWidth: 100))
        XCTAssertEqual(pages.pdfText(0)?.string.hasPrefix("Embedded preview"), true)

        let keynote = try package("deck.key", ["Index/x.iwa": Data([1]), "preview.jpg": png(64, 48)])
        XCTAssertEqual(keynote.info.kind, "image")
        XCTAssertEqual(keynote.info.pixelWidth, 64)
        XCTAssertNotNil(keynote.image(maxPixel: 32))

        // No preview inside, or a broken one: fall back to listing the package.
        XCTAssertEqual(try package("bare.numbers", ["Index/x.iwa": Data([1])]).info.kind, "archive")
        XCTAssertEqual(try package("bad.pages", ["QuickLook/Preview.pdf": Data("not a pdf".utf8)]).info.kind, "archive")
    }

    func testMalformedOfficeFilesDoNotCrash() throws {
        let broken = try package("x.docx", ["word/document.xml": Data("<w:document><w:body><w:p><w:r><w:t>cut off".utf8)])
        XCTAssertEqual(broken.richText()?.map(\.text), ["cut off"])
        let deep = String(repeating: "<w:tbl><w:tr><w:tc>", count: 3000) + "<w:p><w:r><w:t>x</w:t></w:r></w:p>"
        _ = try package("deep.docx", ["word/document.xml": Data(("<w:document xmlns:w=\"w\">" + deep).utf8)]).richText()
        XCTAssertEqual(try package("empty.pptx", ["ppt/presentation.xml": Data("<p/>".utf8)]).richText()?.count, 0)
    }
}

final class MediaTests: XCTestCase {
    /// Writes a short H.264 movie of solid-colour frames.
    static func makeMovie(_ url: URL, width: Int = 320, height: Int = 240, frames: Int = 30) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { usleep(2000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            memset(CVPixelBufferGetBaseAddress(buffer!), Int32(40 + i * 6), CVPixelBufferGetDataSize(buffer!))
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        // A machine with no H.264 encoder, as a virtual one may be, writes no movie. That is said,
        // so that a test of playing a movie is not mistaken for failing when it had none to play.
        guard writer.status == .completed, ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) ?? 0 > 1000 else {
            throw NoEncoder(reason: writer.error.map { "\($0)" } ?? "the writer ended in state \(writer.status.rawValue)")
        }
    }

    struct NoEncoder: Error { let reason: String }

    func load(_ d: Document) -> Bool {
        guard let player = d.media() else { return false }
        let done = DispatchSemaphore(value: 0)
        var ok = false
        player.load { ok = $0; done.signal() }
        return done.wait(timeout: .now() + 10) == .success && ok
    }

    func testAudioIsRecognisedAndLoads() throws {
        let d = try Document(fd: Darwin.open("/System/Library/Sounds/Glass.aiff", O_RDONLY), name: "Glass.aiff")
        XCTAssertEqual(d.info.kind, "media")
        XCTAssertEqual(d.info.typeName, "AIFF audio")
        XCTAssertTrue(load(d))
        let player = try XCTUnwrap(d.media())
        XCTAssertGreaterThan(player.duration, 0.2)
        XCTAssertEqual(player.width, 0, "audio has no picture")
        XCTAssertNil(player.frame().surface)
    }

    func testVideoDecodesToSurfacesAndSeeks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("anything-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try Self.makeMovie(url)
        } catch let missing as NoEncoder {
            throw XCTSkip("this machine cannot encode the movie the test plays: \(missing.reason)")
        }
        let d = try Document(fd: Darwin.open(url.path, O_RDONLY), name: "clip.mp4")
        XCTAssertEqual(d.info.kind, "media")
        let loaded = load(d)
        XCTAssertTrue(loaded, "the movie was written (\(((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) ?? 0) bytes), so not being able to load it is a failure of playing it: "
                      + (d.media()?.loadFailure ?? "no answer in ten seconds"))
        let player = try XCTUnwrap(d.media())
        XCTAssertEqual([player.width, player.height], [320, 240])
        XCTAssertEqual(player.duration, 1.0, accuracy: 0.1)

        func nextSurface() -> IOSurface? {
            for _ in 0..<300 {
                if let s = player.frame().surface { return s }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01)) // AVFoundation needs the main run loop
            }
            return nil
        }
        // A frame is available before playback starts, so the view is never blank.
        let first = try XCTUnwrap(nextSurface(), "no first frame")
        XCTAssertEqual([first.width, first.height], [320, 240])
        player.seek(to: 0.8)
        XCTAssertNotNil(nextSurface(), "no frame after seeking")
        XCTAssertEqual(player.frame().time, 0.8, accuracy: 0.1)
        player.setPlaying(true)
        var ended = false
        for _ in 0..<300 where !ended {
            ended = player.frame().ended
            RunLoop.main.run(until: Date().addingTimeInterval(0.01)) // AVFoundation needs the main run loop
        }
        XCTAssertTrue(ended, "playback should reach the end")
        XCTAssertFalse(player.frame().playing)
    }

    func testUnplayableAndNonMediaFiles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("anything-\(UUID().uuidString).mp3")
        defer { try? FileManager.default.removeItem(at: url) }
        // An MP3 header followed by junk: recognised as media, refused by the decoder.
        try Data([0x49, 0x44, 0x33] + (0..<4000).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        let d = try Document(fd: Darwin.open(url.path, O_RDONLY), name: "bad.mp3")
        XCTAssertEqual(d.info.kind, "media")
        XCTAssertFalse(load(d))
        XCTAssertNil(try Document(fd: Darwin.open("/bin/ls", O_RDONLY), name: "ls").media())
    }
}

final class ConversionTests: XCTestCase {
    func doc(_ name: String, _ data: Data) throws -> Document {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("anything-cv-\(UUID().uuidString)-\(name)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try Document(fd: Darwin.open(url.path, O_RDONLY), name: name)
    }

    func rows(_ d: Document) -> [String] {
        let t = d.text
        while !t.status().done { usleep(1000) }
        return t.rows(start: 0, count: 100).rows
    }

    func testUTF16TextIsReadableAndSearchable() throws {
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let bom: [UInt8] = encoding == .utf16LittleEndian ? [0xFF, 0xFE] : [0xFE, 0xFF]
            let d = try doc("u.txt", Data(bom) + "héllo wörld\nsecond 😀 line\n".data(using: encoding)!)
            XCTAssertEqual(d.info.kind, "text")
            XCTAssertEqual(rows(d), ["héllo wörld", "second 😀 line"])
            let m = try XCTUnwrap(d.find(Array("LINE".utf8), from: 0, backwards: false))
            XCTAssertEqual([m.row, m.column], [1, 10])
            // The hex view still searches the file's real bytes, where this text is not UTF-8.
            XCTAssertNil(d.find(Array("line".utf8), from: 0, backwards: false, raw: true))
            XCTAssertEqual(d.file.data(offset: 0, count: 2), Data(bom))
        }
    }

    func testClassicMacLineEndings() throws {
        let d = try doc("old.txt", Data("one\rtwo\rthree".utf8))
        XCTAssertEqual(rows(d), ["one", "two", "three"])
        XCTAssertNotNil(d.info.note)
        // Windows line endings are not mistaken for it.
        let crlf = try doc("win.txt", Data("one\r\ntwo".utf8))
        XCTAssertEqual(rows(crlf), ["one", "two"])
        XCTAssertNil(crlf.info.note)
    }

    func testPropertyListsOpenAsATree() throws {
        let plist: [String: Any] = ["name": "Anything", "enabled": true, "count": 3, "tags": ["a", "b"],
                                    "blob": Data([1, 2, 3]), "when": Date(timeIntervalSince1970: 0)]
        for format in [PropertyListSerialization.PropertyListFormat.binary, .xml] {
            let d = try doc("x.plist", try PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0))
            XCTAssertEqual(d.info.preview, "json")
            let root = try XCTUnwrap(d.jsonNodes(parent: -1, skip: 0, count: 1)).items[0]
            let items = try XCTUnwrap(d.jsonNodes(parent: root.id, skip: 0, count: 20)).items
            XCTAssertEqual(items.map { $0.key ?? "" }, ["blob", "count", "enabled", "name", "tags", "when"])
            XCTAssertEqual(items[0].value, "<3 bytes> 010203")
            XCTAssertEqual(items[1].value, "3")
            XCTAssertEqual(items[2].kind, 4, "booleans stay booleans")
            XCTAssertEqual(items[5].value, "1970-01-01T00:00:00Z")
        }
        // Not a plist despite the name: no tree, and no crash.
        XCTAssertNotEqual(try doc("fake.plist", Data("not a plist at all".utf8)).info.preview, "json")
    }

    func testTarListing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("anything-tar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(repeating: 7, count: 1500).write(to: dir.appendingPathComponent("src/a.bin"))
        let long = String(repeating: "n", count: 140) + ".txt"
        try Data("x".utf8).write(to: dir.appendingPathComponent("src/deep/" + long))
        let out = dir.appendingPathComponent("t.tar")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.currentDirectoryURL = dir
        p.arguments = ["-cf", out.path, "src"]
        try p.run()
        p.waitUntilExit()
        let d = try Document(fd: Darwin.open(out.path, O_RDONLY), name: "t.tar")
        XCTAssertEqual(d.info.kind, "archive")
        let entries = d.archiveEntries()
        XCTAssertEqual(entries.first { $0.name.hasSuffix("a.bin") }?.size, 1500)
        XCTAssertTrue(entries.contains { $0.name.hasSuffix(long) }, "long names survive")
        XCTAssertTrue(entries.contains { $0.isDirectory })
        // Truncated mid-entry: lists what is intact and stops.
        let whole = try Data(contentsOf: out)
        _ = try doc("cut.tar", whole.prefix(700)).archiveEntries()
    }
}

final class FontTests: XCTestCase {
    func testFontOpensAsASpecimenSheet() throws {
        let path = ["/System/Library/Fonts/Supplemental/Arial.ttf", "/System/Library/Fonts/Helvetica.ttc", "/System/Library/Fonts/Monaco.ttf"]
            .first { FileManager.default.fileExists(atPath: $0) }
        let d = try Document(fd: Darwin.open(try XCTUnwrap(path), O_RDONLY), name: (path! as NSString).lastPathComponent)
        XCTAssertEqual(d.info.kind, "image")
        XCTAssertTrue(d.info.typeName.hasSuffix("font"))
        XCTAssertEqual(d.info.note?.hasSuffix("glyphs"), true)
        let b = try XCTUnwrap(d.image(maxPixel: 800))
        XCTAssertEqual(b.width, 800)
        // The sheet is white paper with dark ink on it.
        var dark = 0, light = 0
        b.data.withUnsafeBytes { p in
            for i in stride(from: 0, to: p.count, by: 4) {
                if p[i] < 80 { dark += 1 } else if p[i] > 240 { light += 1 }
            }
        }
        XCTAssertGreaterThan(dark, 2000)
        XCTAssertGreaterThan(light, dark)
    }

    func testCorruptFontIsNotTreatedAsOne() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("anything-\(UUID().uuidString).otf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([0x4F, 0x54, 0x54, 0x4F] + (0..<3000).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        let d = try Document(fd: Darwin.open(url.path, O_RDONLY), name: "bad.otf")
        XCTAssertEqual(d.info.kind, "binary")
        XCTAssertNil(d.image(maxPixel: 100))
    }
}

final class ArchiveMemberTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("anything-am-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src/docs"), withIntermediateDirectories: true)
        try Data("# Title\n\nhello from inside\n".utf8).write(to: dir.appendingPathComponent("src/docs/readme.md"))
        try Data("a,b\n1,2\n".utf8).write(to: dir.appendingPathComponent("src/data.csv"))
        try Data(repeating: 0x41, count: 200_000).write(to: dir.appendingPathComponent("src/big.txt"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.currentDirectoryURL = dir
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    func open(_ name: String) throws -> Document {
        try Document(fd: Darwin.open(dir.appendingPathComponent(name).path, O_RDONLY), name: name)
    }

    func text(_ d: Document) -> [String] {
        let t = d.text
        while !t.status().done { usleep(1000) }
        return t.rows(start: 0, count: 10).rows
    }

    func testMembersOfZipAndTarOpenLikeFiles() throws {
        try run("/usr/bin/zip", ["-q", "-r", "a.zip", "src"])
        try run("/usr/bin/tar", ["-cf", "a.tar", "src"])
        for archive in ["a.zip", "a.tar"] {
            let d = try open(archive)
            let readme = try d.member("src/docs/readme.md")
            XCTAssertEqual(readme.info.preview, "markdown", archive)
            XCTAssertEqual(text(readme), ["# Title", "", "hello from inside"], archive)
            let csv = try d.member("src/data.csv")
            XCTAssertEqual(csv.info.preview, "table", archive)
            // A compressed member comes back whole and exact.
            let big = try d.member("src/big.txt")
            XCTAssertEqual(big.file.size, 200_000, archive)
            XCTAssertEqual(big.file.data(offset: 199_990, count: 10), Data(repeating: 0x41, count: 10), archive)
            XCTAssertThrowsError(try d.member("src/missing.txt"), archive)
            XCTAssertThrowsError(try d.member("src/docs"), "a folder is not a file")
            XCTAssertThrowsError(try d.member("../../etc/passwd"), "names are looked up in the archive, never on disk")
            XCTAssertThrowsError(try readme.member("anything"), "a text file has no members")
        }
    }

    func testArchivesNestWithoutTouchingDisk() throws {
        try run("/usr/bin/zip", ["-q", "-r", "inner.zip", "src/docs"])
        try run("/usr/bin/tar", ["-cf", "mid.tar", "inner.zip", "src/data.csv"])
        try run("/usr/bin/zip", ["-q", "outer.zip", "mid.tar"])
        let mid = try open("outer.zip").member("mid.tar")
        XCTAssertEqual(mid.info.kind, "archive")
        XCTAssertEqual(mid.archiveEntries().map(\.name).sorted(), ["inner.zip", "src/data.csv"])
        let inner = try mid.member("inner.zip")
        XCTAssertEqual(inner.info.kind, "archive")
        XCTAssertEqual(text(try inner.member("src/docs/readme.md")).last, "hello from inside")
    }

    func testOversizedMemberIsRefused() throws {
        let big = dir.appendingPathComponent("zeros.bin")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let h = try FileHandle(forWritingTo: big)
        try h.truncate(atOffset: UInt64(Document.memberLimit) + 1024)
        try h.close()
        try run("/usr/bin/zip", ["-q", "bomb.zip", "zeros.bin"])
        XCTAssertThrowsError(try open("bomb.zip").member("zeros.bin")) { error in
            XCTAssertTrue("\(error)".contains("MB"), "the refusal should say why")
        }
    }
}

final class ThumbnailTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("anything-th-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Blue, with the top-left quarter red as the pixels are stored, so a turn can be told from a stretch.
    func picture(_ type: String, _ w: Int, _ h: Int, _ properties: [CFString: Any] = [:]) throws -> Data {
        let ctx = try XCTUnwrap(Raster.context(w, h))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: h - h / 4, width: w / 4, height: h / 4))
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, type as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    func make(_ data: Data, _ maxPixel: Int, embeddedOnly: Bool = false) throws -> Thumbnailer.Result {
        let url = dir.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        let fd = Darwin.open(url.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        return Thumbnailer.make(fd: fd, maxPixel: maxPixel, embeddedOnly: embeddedOnly)
    }

    /// BGRA at (x, y) counted from the top-left, as the app will show it.
    func pixel(_ surface: IOSurface, _ x: Int, _ y: Int) -> [UInt8] {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        return [UInt8](UnsafeRawBufferPointer(start: surface.baseAddress + y * surface.bytesPerRow + x * 4, count: 4))
    }

    func isRed(_ p: [UInt8]) -> Bool { p[2] > 200 && p[0] < 80 && p[1] < 80 }
    func isBlue(_ p: [UInt8]) -> Bool { p[0] > 200 && p[2] < 80 && p[1] < 80 }

    func openDescriptors() -> Int { (0..<getdtablesize()).filter { fcntl($0, F_GETFD) != -1 }.count }

    func testSurfaceHoldsTheSamePixelsAsABitmap() throws {
        // An odd size, so the surface's padded rows differ from the bitmap's tight ones.
        let w = 61, h = 37
        let ctx = try XCTUnwrap(Raster.context(w, h))
        let colors = [CGColor(srgbRed: 1, green: 0.2, blue: 0, alpha: 1), CGColor(srgbRed: 0, green: 0.4, blue: 1, alpha: 0.3)] as CFArray
        ctx.drawLinearGradient(try XCTUnwrap(CGGradient(colorsSpace: nil, colors: colors, locations: nil)),
                               start: .zero, end: CGPoint(x: w, y: h), options: [])
        let bitmap = try XCTUnwrap(Raster.bitmap(ctx))
        let surface = try XCTUnwrap(Raster.surface(try XCTUnwrap(ctx.makeImage())))
        XCTAssertEqual([surface.width, surface.height, surface.bytesPerElement, surface.planeCount], [w, h, 4, 0])
        XCTAssertEqual(surface.pixelFormat, 0x4247_5241)
        XCTAssertGreaterThanOrEqual(surface.bytesPerRow, w * 4)
        XCTAssertNotNil(surface.attachment(forKey: kIOSurfaceColorSpace as String), "untagged pixels are shown in the wrong colours")
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        for y in 0..<h {
            let row = Data(bytes: surface.baseAddress + y * surface.bytesPerRow, count: w * 4)
            XCTAssertEqual(row, bitmap.data.subdata(in: y * bitmap.bytesPerRow..<y * bitmap.bytesPerRow + w * 4), "row \(y)")
        }
    }

    func testTurnedPhotoComesBackUprightAtTheAskedSize() throws {
        // Orientation 6: stored on its side, to be turned a quarter clockwise for display. The
        // stored top-left corner is then the top-right one.
        let jpeg = try picture("public.jpeg", 2000, 1000, [kCGImagePropertyOrientation: 6, kCGImageDestinationEmbedThumbnail: true])
        for embeddedOnly in [false, true] {
            let t = try make(jpeg, 100, embeddedOnly: embeddedOnly)
            XCTAssertEqual(t.status, embeddedOnly ? .embedded : .decoded)
            XCTAssertEqual([t.width, t.height], [1000, 2000], "the size is the upright one")
            let s = try XCTUnwrap(t.surface)
            XCTAssertEqual([s.width, s.height], [50, 100])
            XCTAssertTrue(isRed(pixel(s, 44, 5)), "top right, embedded \(embeddedOnly): \(pixel(s, 44, 5))")
            XCTAssertTrue(isBlue(pixel(s, 5, 5)), "top left")
            XCTAssertTrue(isBlue(pixel(s, 44, 94)), "bottom right")
        }
    }

    func testEmbeddedPassNeverDecodesThePicture() throws {
        let with = try picture("public.jpeg", 2000, 1000, [kCGImageDestinationEmbedThumbnail: true])
        let carried = try make(with, 320, embeddedOnly: true)
        XCTAssertEqual(carried.status, .embedded)
        XCTAssertEqual([carried.width, carried.height], [2000, 1000])
        // What the file carries is 160 wide; it is handed over as it is, never enlarged.
        let s = try XCTUnwrap(carried.surface)
        XCTAssertEqual([s.width, s.height], [160, 80])
        XCTAssertTrue(isRed(pixel(s, 5, 5)))
        let smaller = try XCTUnwrap(try make(with, 64, embeddedOnly: true).surface)
        XCTAssertEqual([smaller.width, smaller.height], [64, 32])

        for plain in [try picture("public.jpeg", 2000, 1000), try picture("public.png", 300, 200), try picture("public.heic", 640, 480)] {
            let none = try make(plain, 320, embeddedOnly: true)
            XCTAssertEqual(none.status, .noEmbedded)
            XCTAssertNil(none.surface)
            XCTAssertGreaterThan(none.width, 0, "the size is still reported")
        }
        let heic = try make(try picture("public.heic", 2000, 1000, [kCGImageDestinationEmbedThumbnail: true]), 160, embeddedOnly: true)
        XCTAssertEqual(heic.status, .embedded)
        XCTAssertEqual(heic.surface.map { [$0.width, $0.height] }, [160, 80])
    }

    func testFullDecodeIsExactAndTheSizeIsClamped() throws {
        for type in ["public.jpeg", "public.png", "public.heic", "public.tiff"] {
            let t = try make(try picture(type, 2000, 1000), 320)
            XCTAssertEqual(t.status, .decoded, type)
            XCTAssertEqual([t.width, t.height], [2000, 1000], type)
            let s = try XCTUnwrap(t.surface, type)
            XCTAssertEqual([s.width, s.height], [320, 160], type)
            XCTAssertTrue(isRed(pixel(s, 10, 10)), type)
            XCTAssertTrue(isBlue(pixel(s, 300, 150)), type)
        }
        let png = try picture("public.png", 9000, 90)
        XCTAssertEqual(try make(png, 1).surface.map(\.width), 16, "nothing smaller than 16")
        XCTAssertEqual(try make(png, -5).surface.map(\.width), 16)
        XCTAssertEqual(try make(png, .max).surface.map(\.width), 8192, "nothing larger than 8192")
        XCTAssertEqual(try make(try picture("public.png", 300, 200), 100_000).surface.map(\.width), 300, "never enlarged")
    }

    func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
        let typed = Array(type.utf8) + body
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in typed {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        crc ^= 0xFFFF_FFFF
        func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        return be(UInt32(body.count)) + typed + be(crc)
    }

    func testHostileInputFailsSafely() throws {
        let jpeg = try picture("public.jpeg", 2000, 1000)
        // Counted once a decoder has been loaded, so that only what the calls below leave open shows.
        XCTAssertEqual(try make(jpeg, 64).status, .decoded)
        // Documents opened by earlier tests may still be indexing in the background and close their
        // files while this one runs, so the count is taken once it has stopped moving.
        var before = openDescriptors()
        for _ in 0..<50 {
            Thread.sleep(forTimeInterval: 0.1)
            let now = openDescriptors()
            if now == before { break }
            before = now
        }
        func expect(_ data: Data, _ statuses: [ThumbStatus], _ what: String, embeddedOnly: Bool = false) throws {
            let t = try make(data, 320, embeddedOnly: embeddedOnly)
            XCTAssertTrue(statuses.contains(t.status), "\(what): \(t.status)")
            if t.status != .decoded && t.status != .embedded { XCTAssertNil(t.surface, what) }
        }
        // Cut off inside the header there is no size to go by; cut off in the pixels, the decoder
        // may fill in what is missing. Either is fine. Neither may crash.
        try expect(jpeg.prefix(300), [.failed], "JPEG cut off in its header")
        try expect(jpeg.prefix(jpeg.count / 2), [.decoded, .failed], "JPEG cut off half way")
        try expect(Data([0xFF, 0xD8, 0xFF, 0xE0] + (0..<4000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }), [.failed], "JPEG magic, then garbage")
        try expect(Data(), [.notAnImage], "zero bytes")
        try expect(Data("Just some words.\n".utf8), [.notAnImage], "text")
        try expect(Data("%PDF-1.4\n1 0 obj\n<< >>\nendobj\n".utf8), [.notAnImage], "PDF")
        // Real pictures, but not of a kind a camera writes: the decoder for them is never run.
        try expect(try picture("com.adobe.photoshop-image", 200, 100), [.notAnImage], "PSD")
        try expect(try picture("com.microsoft.bmp", 200, 100), [.notAnImage], "BMP")
        try expect(try picture("public.jpeg-2000", 200, 100), [.notAnImage], "JPEG 2000")

        // A few dozen bytes that claim 3.6 billion pixels. ImageIO will not even report a size for
        // a header this implausible, so it ends as a failure before the cap is reached.
        func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        let claim = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            + chunk("IHDR", be(60_000) + be(60_000) + [8, 2, 0, 0, 0])
            + chunk("IDAT", [0x78, 0x9C, 0x63, 0x60, 0x00, 0x00, 0x00, 0x04, 0x00, 0x01])
            + chunk("IEND", []))
        try expect(claim, [.failed, .tooLarge], "PNG claiming 60,000 × 60,000")
        try expect(claim, [.failed, .noEmbedded], "PNG claiming 60,000 × 60,000, embedded pass", embeddedOnly: true)

        // A real picture over the cap is refused from its header, without being decoded; one just under still is.
        func grey(_ side: Int) throws -> Data {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            let out = NSMutableData()
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return out as Data
        }
        let over = try grey(11_000)
        let refused = try make(over, 320)
        XCTAssertEqual(refused.status, .tooLarge)
        XCTAssertNil(refused.surface)
        XCTAssertEqual([refused.width, refused.height], [11_000, 11_000])
        try expect(over, [.noEmbedded], "121 megapixels, embedded pass", embeddedOnly: true)
        let under = try make(try grey(10_900), 320)
        XCTAssertEqual(under.status, .decoded)
        XCTAssertEqual(under.surface.map { [$0.width, $0.height] }, [320, 320])

        // Descriptors that are not files at all. A pipe must not be read from: nothing would ever arrive.
        let folder = Thumbnailer.make(fd: Darwin.open(dir.path, O_RDONLY), maxPixel: 320, embeddedOnly: false)
        XCTAssertEqual(folder.status, .notAnImage)
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&ends), 0)
        let piped = Thumbnailer.make(fd: ends[0], maxPixel: 320, embeddedOnly: false)
        XCTAssertEqual(piped.status, .notAnImage)
        Darwin.close(ends[1])
        let null = Thumbnailer.make(fd: Darwin.open("/dev/zero", O_RDONLY), maxPixel: 320, embeddedOnly: true)
        XCTAssertEqual(null.status, .notAnImage)
        XCTAssertEqual(Thumbnailer.make(fd: -1, maxPixel: 320, embeddedOnly: false).status, .failed)
        XCTAssertEqual(openDescriptors(), before, "every path closes the descriptor it was given")
    }

    /// A TIFF header with one directory: the maker's name and, optionally, the two marks of a RAW layout.
    func tiffHeader(maker: String, reduced: Bool, nested: Bool, little: Bool = true) -> [UInt8] {
        func u16(_ v: Int) -> [UInt8] { little ? [UInt8(v & 255), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 255)] }
        func u32(_ v: Int) -> [UInt8] { little ? u16(v & 0xFFFF) + u16(v >> 16) : u16(v >> 16) + u16(v & 0xFFFF) }
        var entries: [[UInt8]] = []
        if reduced { entries.append(u16(0xFE) + u16(4) + u32(1) + u32(1)) }
        let name = Array(maker.utf8) + [0]
        let count = entries.count + 1 + (nested ? 1 : 0)
        let text = 8 + 2 + count * 12 + 4
        entries.append(u16(0x10F) + u16(2) + u32(name.count) + (name.count <= 4 ? name + [UInt8](repeating: 0, count: 4 - name.count) : u32(text)))
        if nested { entries.append(u16(0x14A) + u16(4) + u32(1) + u32(text)) }
        return (little ? [0x49, 0x49] : [0x4D, 0x4D]) + u16(42) + u32(8) + u16(count) + entries.flatMap { $0 } + u32(0) + name
    }

    func testRAWMakerIsReadFromTheTIFFHeader() {
        func hint(_ bytes: [UInt8], readable: Bool) -> String? { bytes.withUnsafeBytes { ImageSource.rawHint($0, readable: readable) } }
        // Files ImageIO cannot read as TIFF at all: the maker is enough.
        XCTAssertEqual(hint(tiffHeader(maker: "SONY", reduced: false, nested: false), readable: false), "com.sony.arw-raw-image")
        XCTAssertEqual(hint(tiffHeader(maker: "PENTAX", reduced: false, nested: false), readable: false), "com.pentax.raw-image")
        XCTAssertEqual(hint(tiffHeader(maker: "RICOH IMAGING COMPANY, LTD.", reduced: false, nested: false), readable: false), "com.pentax.raw-image")
        XCTAssertEqual(hint(tiffHeader(maker: "SAMSUNG", reduced: false, nested: false, little: false), readable: false), "com.samsung.raw-image")
        // A Nikon file reads as TIFF, as its thumbnail, so the layout has to say RAW as well.
        XCTAssertEqual(hint(tiffHeader(maker: "NIKON CORPORATION", reduced: true, nested: true), readable: true), "com.nikon.raw-image")
        XCTAssertEqual(hint(tiffHeader(maker: "nikon", reduced: true, nested: true, little: false), readable: true), "com.nikon.raw-image")
        // A camera's real TIFF carries its name too and must stay a TIFF.
        XCTAssertNil(hint(tiffHeader(maker: "NIKON CORPORATION", reduced: false, nested: false), readable: true))
        XCTAssertNil(hint(tiffHeader(maker: "NIKON CORPORATION", reduced: true, nested: false), readable: true))
        XCTAssertNil(hint(tiffHeader(maker: "NIKON CORPORATION", reduced: false, nested: true), readable: true))
        // Makers whose RAW ImageIO knows from the bytes, or that it does not know at all.
        XCTAssertNil(hint(tiffHeader(maker: "Canon", reduced: true, nested: true), readable: false))
        XCTAssertNil(hint(tiffHeader(maker: "Acme", reduced: true, nested: true), readable: false))
        XCTAssertNil(hint(tiffHeader(maker: "", reduced: true, nested: true), readable: false))

        // Anything short, cut off, or pointing outside itself is not guessed at.
        let whole = tiffHeader(maker: "NIKON CORPORATION", reduced: true, nested: true)
        for length in 0..<whole.count { XCTAssertNil(hint(Array(whole.prefix(length)), readable: false), "cut at \(length)") }
        var far = whole
        far.replaceSubrange(4..<8, with: [0xFF, 0xFF, 0xFF, 0x7F])
        XCTAssertNil(hint(far, readable: false), "directory beyond the end")
        var many = whole
        many.replaceSubrange(8..<10, with: [0xFF, 0xFF])
        XCTAssertNil(hint(many, readable: false), "more entries than a header holds")
        XCTAssertNil(hint(Array("II*".utf8), readable: false))
        XCTAssertNil(hint([UInt8](repeating: 0x49, count: 64), readable: false))
    }

    /// A TIFF that names a camera maker is still shown as the TIFF it is.
    func testATIFFNamingACameraStaysATIFF() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "NIKON CORPORATION", kCGImagePropertyTIFFModel: "NIKON D3"],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let source = try XCTUnwrap(ImageSource.make(out as CFData))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.tiff")
        let t = try make(out as Data, 320)
        XCTAssertEqual(t.status, .decoded)
        XCTAssertEqual([t.width, t.height], [640, 400])
        XCTAssertEqual(t.surface.map { [$0.width, $0.height] }, [320, 200])
    }

    /// Real camera files are tens of megabytes each and not ours to redistribute, so they are not
    /// in the repository. With ANYTHING_RAW_SAMPLES naming a folder of them, every one is checked;
    /// JPEGs from a camera may sit beside them.
    func testRealCameraFiles() throws {
        guard let path = ProcessInfo.processInfo.environment["ANYTHING_RAW_SAMPLES"] else {
            throw XCTSkip("set ANYTHING_RAW_SAMPLES to a folder of camera RAW files")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: path).filter { !$0.hasPrefix(".") }.sorted()
        XCTAssertFalse(names.isEmpty)
        for name in names {
            let url = URL(fileURLWithPath: path).appendingPathComponent(name)
            // No name is given: the bytes alone must be enough, as they are for a thumbnail.
            let preview = Thumbnailer.make(fd: Darwin.open(url.path, O_RDONLY), maxPixel: 320, embeddedOnly: true)
            XCTAssertEqual(preview.status, .embedded, name)
            let camera = !["jpg", "jpeg", "heic"].contains((name as NSString).pathExtension.lowercased())
            if camera {
                // The quick answer may be the camera's small thumbnail; the sharp one below may not.
                XCTAssertGreaterThanOrEqual(preview.surface.map { max($0.width, $0.height) } ?? 0, 120, name)
            }
            if let s = preview.surface, preview.width > 0 {
                let shape = Double(s.width) / Double(s.height), real = Double(preview.width) / Double(preview.height)
                XCTAssertEqual(shape, real, accuracy: real * 0.03, "\(name): the preview has the picture's shape, with no bars")
            }
            let sharp = Thumbnailer.make(fd: Darwin.open(url.path, O_RDONLY), maxPixel: 1024, embeddedOnly: false)
            XCTAssertEqual(sharp.status, .decoded, name)
            for made in [preview, sharp] {
                XCTAssertTrue(made.width > 0 && made.height > 0, "\(name): a picture that is shown has a size")
            }
            XCTAssertGreaterThan(sharp.surface.map { max($0.width, $0.height) } ?? 0, 600, name)
            let doc = try Document(file: try MappedFile(fd: Darwin.open(url.path, O_RDONLY)), name: "")
            XCTAssertEqual(doc.info.kind, "image", name)
            if camera { XCTAssertEqual(doc.info.typeName, "Camera RAW image", name) }
            XCTAssertGreaterThan(max(doc.info.pixelWidth ?? 0, doc.info.pixelHeight ?? 0), 600, name)
            // A thumbnail of a RAW file is its stored preview and is never developed, however large
            // it is asked for: developing takes gigabytes, and thumbnails are made by the dozen.
            let asked = Thumbnailer.make(fd: Darwin.open(url.path, O_RDONLY), maxPixel: 8192, embeddedOnly: false)
            XCTAssertEqual(asked.status, .decoded, name)
            if name == "iphone.dng" {
                let edge = asked.surface.map { max($0.width, $0.height) } ?? 0
                XCTAssertEqual(edge, 852, "\(name): the preview it stores, not its 4032 pixels developed")
                let developed = Thumbnailer.make(fd: Darwin.open(url.path, O_RDONLY), maxPixel: 8192, embeddedOnly: false, develop: true)
                XCTAssertEqual(developed.status, .decoded, name)
                XCTAssertEqual(developed.surface.map { max($0.width, $0.height) }, 4032, "\(name): developed when that is what was asked")
                // An open document shows the preview too; the app asks for developing separately.
                let whole = try XCTUnwrap(try Document(file: try MappedFile(fd: Darwin.open(url.path, O_RDONLY)), name: "").image(maxPixel: 8192), name)
                XCTAssertEqual(max(whole.width, whole.height), 852, name)
            }
            let facts = try XCTUnwrap(doc.photoInfo(), name)
            XCTAssertNotNil(facts.model, "\(name): a camera file names its camera")
            let shown = try XCTUnwrap(doc.image(maxPixel: 2048), name)
            XCTAssertGreaterThan(max(shown.width, shown.height), 600, name)
        }
    }

    /// A camera's thumbnail: `inner` of red in the middle of a frame filled with `fill`.
    func framed(_ w: Int, _ h: Int, inner: CGRect, fill: CGFloat) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: fill, green: fill, blue: fill, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(inner)
        return try XCTUnwrap(ctx.makeImage())
    }

    func testBarsAreCutFromStoredPreviewsOnlyWhenBlack() throws {
        func size(_ image: CGImage) -> [Int] { [image.width, image.height] }
        // 3:2 in a 4:3 frame, as nearly every camera stores it.
        let letterboxed = try framed(160, 120, inner: CGRect(x: 0, y: 7, width: 160, height: 106), fill: 0)
        let cut = ImageSource.withoutBars(letterboxed, width: 6000, height: 4000)
        XCTAssertEqual(size(cut), [160, 107])
        let s = try XCTUnwrap(Raster.surface(cut))
        XCTAssertTrue(isRed(pixel(s, 80, 1)) && isRed(pixel(s, 80, 105)), "no black row is left")
        // Portrait, bars at the sides.
        let pillarboxed = try framed(120, 160, inner: CGRect(x: 7, y: 0, width: 106, height: 160), fill: 0)
        XCTAssertEqual(size(ImageSource.withoutBars(pillarboxed, width: 4000, height: 6000)), [107, 160])
        // JPEG leaves black a little grey.
        let noisy = try framed(160, 120, inner: CGRect(x: 0, y: 7, width: 160, height: 106), fill: 0.06)
        XCTAssertEqual(size(ImageSource.withoutBars(noisy, width: 6000, height: 4000)), [160, 107])
        // A preview of another shape that is all picture is a crop, not a frame, and is left alone.
        let cropped = try framed(160, 120, inner: CGRect(x: 0, y: 0, width: 160, height: 120), fill: 0)
        XCTAssertEqual(size(ImageSource.withoutBars(cropped, width: 6000, height: 4000)), [160, 120])
        let white = try framed(160, 120, inner: CGRect(x: 0, y: 7, width: 160, height: 106), fill: 1)
        XCTAssertEqual(size(ImageSource.withoutBars(white, width: 6000, height: 4000)), [160, 120])
        let oneBar = try framed(160, 120, inner: CGRect(x: 0, y: 0, width: 160, height: 113), fill: 0)
        XCTAssertEqual(size(ImageSource.withoutBars(oneBar, width: 6000, height: 4000)), [160, 120], "black on one side only is part of the picture")
        // The same shape, or no known shape: nothing to do.
        let same = try framed(160, 120, inner: CGRect(x: 0, y: 0, width: 160, height: 120), fill: 0)
        XCTAssertEqual(size(ImageSource.withoutBars(same, width: 4000, height: 3000)), [160, 120])
        XCTAssertEqual(size(ImageSource.withoutBars(letterboxed, width: 0, height: 0)), [160, 120])
        XCTAssertEqual(size(ImageSource.withoutBars(letterboxed, width: 6000, height: 1)), [160, 120], "a sliver is not cut down to")
    }

    /// A JPEG that is red in its top-left quarter and blue elsewhere, so that a turn shows.
    func cornered(_ w: Int, _ h: Int, orientation: Int? = nil) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: h / 2, width: w / 2, height: h / 2))
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil))
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    /// A RAW-shaped TIFF: an orientation in the first directory and a JPEG thumbnail in the second.
    func tiffWithThumbnail(_ jpeg: Data, orientation: Int, claimedLength: Int? = nil) -> Data {
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }
        func u32(_ v: Int) -> [UInt8] { u16(v & 0xFFFF) + u16(v >> 16 & 0xFFFF) }
        let second = 8 + 2 + 12 + 4, body = second + 2 + 24 + 4
        var bytes: [UInt8] = [0x49, 0x49] + u16(42) + u32(8)
        bytes += u16(1) + u16(0x0112) + u16(3) + u32(1) + u16(orientation) + u16(0) + u32(second)
        bytes += u16(2) + u16(0x0201) + u16(4) + u32(1) + u32(body) + u16(0x0202) + u16(4) + u32(1) + u32(claimedLength ?? jpeg.count) + u32(0)
        return Data(bytes) + jpeg
    }

    func testTheSmallThumbnailInARAWFileIsReadUpright() throws {
        let small = try cornered(160, 120)
        func colours(_ image: CGImage) throws -> [String] {
            let s = try XCTUnwrap(Raster.surface(image))
            return [(8, 8), (s.width - 8, 8), (8, s.height - 8), (s.width - 8, s.height - 8)].map {
                let p = pixel(s, $0.0, $0.1)
                return isRed(p) ? "red" : isBlue(p) ? "blue" : "other"
            }
        }
        // Every turn is checked against what ImageIO itself makes of a JPEG tagged the same way.
        for orientation in [1, 3, 6, 8] {
            let stub = try XCTUnwrap(ImageSource.stub(tiffWithThumbnail(small, orientation: orientation) as CFData, noLargerThan: 320), "orientation \(orientation)")
            let tagged = try cornered(160, 120, orientation: orientation)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(tagged as CFData, nil))
            let reference = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 160,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary))
            XCTAssertEqual([stub.width, stub.height], [reference.width, reference.height], "orientation \(orientation)")
            XCTAssertEqual(try colours(stub), try colours(reference), "orientation \(orientation)")
            XCTAssertTrue(try colours(stub).contains("red"))
        }
        // Mirrored thumbnails are rare and left to ImageIO.
        for orientation in [2, 4, 5, 7, 0, 9] {
            XCTAssertNil(ImageSource.stub(tiffWithThumbnail(small, orientation: orientation) as CFData, noLargerThan: 320), "orientation \(orientation)")
        }
        // Larger than was asked for, it is scaled down as it is decoded, and still stands the right way up.
        let scaled = try XCTUnwrap(ImageSource.stub(tiffWithThumbnail(small, orientation: 6) as CFData, noLargerThan: 100))
        XCTAssertEqual([scaled.width, scaled.height], [75, 100])
        XCTAssertEqual(try colours(scaled), try colours(try XCTUnwrap(ImageSource.stub(tiffWithThumbnail(small, orientation: 6) as CFData, noLargerThan: 320))))
        // A length that runs past the end, or bytes that are not a JPEG, are not followed.
        XCTAssertNil(ImageSource.stub(tiffWithThumbnail(small, orientation: 1, claimedLength: small.count + 1) as CFData, noLargerThan: 320))
        XCTAssertNil(ImageSource.stub(tiffWithThumbnail(Data(repeating: 0x41, count: 4000), orientation: 1) as CFData, noLargerThan: 320))
        XCTAssertNil(ImageSource.stub(tiffWithThumbnail(try picture("public.png", 160, 120), orientation: 1) as CFData, noLargerThan: 320), "a PNG where a JPEG belongs")
        let whole = tiffWithThumbnail(small, orientation: 6)
        for length in stride(from: 0, to: whole.count, by: 7) { XCTAssertNil(ImageSource.stub(whole.prefix(length) as CFData, noLargerThan: 320), "cut at \(length)") }
        XCTAssertNil(ImageSource.stub(small as CFData, noLargerThan: 320), "a plain JPEG has no directories to read")
    }

    func testAPhotosMetadataIsReadWithoutDecodingIt() throws {
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "ACME", kCGImagePropertyTIFFModel: "ACME Mark II", kCGImagePropertyTIFFSoftware: "Firmware 1.2"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "35mm F1.8", kCGImagePropertyExifDateTimeOriginal: "2026:03:04 05:06:07",
                kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifISOSpeedRatings: [400],
                kCGImagePropertyExifFocalLength: 35.0, kCGImagePropertyExifFocalLenIn35mmFilm: 52, kCGImagePropertyExifFlash: 1,
            ] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 33.5, kCGImagePropertyGPSLatitudeRef: "S", kCGImagePropertyGPSLongitude: 70.25,
                kCGImagePropertyGPSLongitudeRef: "W", kCGImagePropertyGPSAltitude: 520.0, kCGImagePropertyGPSAltitudeRef: 0,
            ] as [CFString: Any],
        ]
        let doc = try Document(file: MappedFile(copying: try picture("public.jpeg", 800, 600, properties)), name: "shot.jpg")
        let info = try XCTUnwrap(doc.photoInfo())
        XCTAssertEqual([info.maker, info.model, info.lens, info.software, info.taken], ["ACME", "ACME Mark II", "35mm F1.8", "Firmware 1.2", "2026:03:04 05:06:07"])
        XCTAssertEqual(info.exposure ?? 0, 0.004, accuracy: 0.0001)
        XCTAssertEqual(info.aperture ?? 0, 2.8, accuracy: 0.01)
        XCTAssertEqual(info.iso, 400)
        XCTAssertEqual(info.focalLength ?? 0, 35, accuracy: 0.01)
        XCTAssertEqual(info.focalLength35 ?? 0, 52, accuracy: 0.01)
        XCTAssertEqual(info.flashFired, true)
        XCTAssertEqual(info.latitude ?? 0, -33.5, accuracy: 0.0001, "south is negative")
        XCTAssertEqual(info.longitude ?? 0, -70.25, accuracy: 0.0001, "west is negative")
        XCTAssertEqual(info.altitude ?? 0, 520, accuracy: 0.01)
        // A rational with nothing under the line is infinity or not a number, and neither can be
        // encoded: left in, one such field would cost the whole answer. ImageIO will not write
        // one into a test file, so the filter is asked directly.
        XCTAssertNil(Document.finite(NSNumber(value: Double.nan)))
        XCTAssertNil(Document.finite(NSNumber(value: Double.infinity)))
        XCTAssertNil(Document.finite(NSNumber(value: -Double.infinity)))
        XCTAssertNil(Document.finite("12"))
        XCTAssertNil(Document.finite(nil))
        XCTAssertEqual(Document.finite(NSNumber(value: 2.8)), 2.8)
        var unsendable = PhotoInfo()
        unsendable.aperture = .nan
        XCTAssertNil(try? JSONEncoder().encode(unsendable), "which is why it matters")
        // A picture that says nothing has an answer with nothing in it; a file that is no picture has no answer.
        let bare = try XCTUnwrap(Document(file: MappedFile(copying: try picture("public.png", 64, 64)), name: "bare.png").photoInfo())
        XCTAssertNil(bare.model)
        XCTAssertNil(bare.exposure)
        XCTAssertNil(bare.latitude)
        XCTAssertNil(try Document(file: MappedFile(copying: Data("just text\n".utf8)), name: "notes.txt").photoInfo())
    }

    func testTextIsFoundInAFileWithItsLineAndLeftAloneInOthers() throws {
        func search(_ data: Data, _ needle: String, limit: Int = 5) throws -> FileMatches {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("anything-search-\(UUID().uuidString)")
            try data.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            return FileSearch.search(fd: Darwin.open(url.path, O_RDONLY), needle: needle, limit: limit)
        }
        let before = openDescriptors()
        let text = Data("alpha\n  The Needle is here\nnothing\nneedle again, and a NEEDLE more\n".utf8)
        let found = try search(text, "needle")
        XCTAssertEqual(found.count, 3, "every occurrence, whatever its case")
        XCTAssertEqual(found.matches.map(\.line), [2, 4, 4])
        XCTAssertEqual(found.matches.first?.text, "The Needle is here", "the line it is on, without the space around it")
        XCTAssertEqual(try search(text, "needle", limit: 1).matches.count, 1)
        XCTAssertEqual(try search(text, "needle", limit: 1).count, 3, "counted past what is described")
        XCTAssertEqual(try search(text, "absent"), FileMatches())
        XCTAssertEqual(try search(text, ""), FileMatches())
        XCTAssertEqual(try search(Data(), "needle"), FileMatches())
        // A long line is cut to something that can be shown, around the match.
        let long = Data((String(repeating: "x", count: 5000) + "needle" + String(repeating: "y", count: 5000) + "\n").utf8)
        let cut = try XCTUnwrap(try search(long, "needle").matches.first)
        XCTAssertTrue(cut.text.contains("needle") && cut.text.count <= 240, "\(cut.text.count) characters")
        // Bytes that are not text are not searched: a match in them would mean nothing.
        var binary = Data([0, 1, 2, 3, 0xFF, 0xFE, 0, 0])
        binary.append(Data("needle".utf8))
        binary.append(Data(repeating: 0, count: 64))
        XCTAssertEqual(try search(binary, "needle"), FileMatches())
        XCTAssertEqual(try search(try picture("public.png", 64, 64), "IHDR"), FileMatches(), "a picture is not text, though it has words in it")
        XCTAssertEqual(FileSearch.search(fd: -1, needle: "needle", limit: 5), FileMatches())
        XCTAssertEqual(openDescriptors(), before, "the file is closed again")
    }

    func testOnlyCameraFormatsAreDecoded() {
        for type in ["public.jpeg", "public.heic", "public.heif", "public.png", "public.tiff", "com.compuserve.gif", "org.webmproject.webp",
                     "public.avif", "com.adobe.raw-image", "com.canon.cr2-raw-image", "com.canon.cr3-raw-image", "com.nikon.raw-image",
                     "com.sony.arw-raw-image", "com.fuji.raw-image", "com.panasonic.rw2-raw-image", "com.olympus.or-raw-image"] {
            XCTAssertTrue(Thumbnailer.decodes(type), type)
        }
        for type in ["com.adobe.photoshop-image", "com.adobe.pdf", "com.microsoft.bmp", "com.microsoft.ico", "com.apple.icns",
                     "public.jpeg-2000", "com.ilm.openexr-image", "public.svg-image", "com.truevision.tga-image", "public.image", ""] {
            XCTAssertFalse(Thumbnailer.decodes(type), type)
        }
    }

    func testCameraRawMagicsAreImagesAndHeaderOnlyFilesFallBack() throws {
        let headers: [(String, [UInt8])] = [
            ("x.cr3", [0, 0, 0, 24] + Array("ftypcrx ".utf8) + [0, 0, 0, 1] + Array("crx isom".utf8)),
            ("x.raf", Array("FUJIFILMCCD-RAW 0201FF129502X-T2".utf8)),
            ("x.rw2", [0x49, 0x49, 0x55, 0x00, 0x18, 0x00, 0x00, 0x00]),
            ("x.orf", Array("IIRO".utf8) + [0x08, 0x00, 0x00, 0x00]),
            ("x.orf", Array("IIRS".utf8) + [0x08, 0x00, 0x00, 0x00]),
            ("x.orf", Array("MMOR".utf8) + [0x00, 0x00, 0x00, 0x08]),
        ]
        for (name, header) in headers {
            let data = Data(header + [UInt8](repeating: 0, count: 64))
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            let file = try MappedFile(fd: Darwin.open(url.path, O_RDONLY))
            let sniffed = Sniffer.sniff(file, name: "")
            XCTAssertEqual(sniffed.kind, "image", name)
            XCTAssertEqual(sniffed.typeName, "Camera RAW image", name)
            // Only a header: opened as a file it becomes hex with a note, and it gets no thumbnail.
            let d = try Document(fd: Darwin.open(url.path, O_RDONLY), name: name)
            XCTAssertEqual(d.info.kind, "binary", name)
            XCTAssertNotNil(d.info.note, name)
            XCTAssertNil(d.image(maxPixel: 100), name)
            for embeddedOnly in [true, false] {
                let t = try make(data, 320, embeddedOnly: embeddedOnly)
                XCTAssertTrue([.notAnImage, .failed, .noEmbedded].contains(t.status), "\(name): \(t.status)")
                XCTAssertNil(t.surface, name)
            }
        }
        // Prose that happens to open with an Olympus signature is still prose.
        let prose = try Document(fd: Darwin.open(try { () -> String in
            let url = dir.appendingPathComponent("notes.txt")
            try Data("MMORPG notes\nIIRS filing\n".utf8).write(to: url)
            return url.path
        }(), O_RDONLY), name: "notes.txt")
        XCTAssertEqual(prose.info.kind, "text")
        XCTAssertNil(prose.info.note)
    }

    func testDecodeGateNeverAdmitsMoreThanItsBudget() {
        let gate = DecodeGate(budget: 100)
        let lock = NSLock()
        var held = 0, running = 0, worst = 0, alone = true, entered = 0
        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for i in 0..<300 {
                // Mostly small, sometimes the whole budget, sometimes more than all of it.
                let cost = [7, 30, 55, 100, 250][(thread + i) % 5]
                gate.enter(cost)
                lock.lock()
                held += cost
                running += 1
                entered += 1
                if cost <= 100 { worst = max(worst, held) }
                if held > 100, running != 1 { alone = false }
                lock.unlock()
                if i % 16 == 0 { usleep(200) }
                lock.lock()
                held -= cost
                running -= 1
                lock.unlock()
                gate.leave(cost)
            }
        }
        XCTAssertEqual(entered, 2400, "nothing waits for ever")
        XCTAssertLessThanOrEqual(worst, 100)
        XCTAssertTrue(alone, "a decode larger than the budget runs only by itself")
    }

    func testDecodeGateAdmitsInArrivalOrder() {
        // A large decode waiting behind a running one must not be overtaken by small ones that would fit.
        let gate = DecodeGate(budget: 100)
        gate.enter(60)
        let lock = NSLock()
        var order: [Int] = []
        let done = DispatchGroup()
        for (i, cost) in [90, 10, 10].enumerated() {
            done.enter()
            Thread.detachNewThread {
                gate.enter(cost)
                lock.lock()
                order.append(cost)
                lock.unlock()
                usleep(20_000)
                gate.leave(cost)
                done.leave()
            }
            // Let each reach the gate before the next sets out.
            usleep(50_000)
            lock.lock()
            XCTAssertTrue(order.isEmpty, "arrival \(i) got past a gate with no room")
            lock.unlock()
        }
        gate.leave(60)
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(order, [90, 10, 10])
    }

    func testDecodeWatchFiresExactlyOnce() {
        let lock = NSLock()
        var overdue = 0, expired: [Int] = []
        let watch = DecodeWatch(limit: 0.1) {
            lock.lock()
            overdue += 1
            lock.unlock()
        }
        func begin(_ n: Int) -> Int {
            watch.begin {
                lock.lock()
                expired.append(n)
                lock.unlock()
            }
        }
        // Work that finishes in time is never reported, however much of it there is.
        for n in 0..<200 { watch.end(begin(n)) }
        let quick = begin(1000)
        usleep(30_000)
        watch.end(quick)
        usleep(200_000)
        lock.lock()
        XCTAssertEqual(overdue, 0)
        XCTAssertEqual(expired, [])
        lock.unlock()
        // Three run past the limit, staggered. All three are answered for; the process is told once.
        let slow = [begin(1), begin(2)]
        usleep(150_000)
        let late = begin(3)
        usleep(400_000)
        lock.lock()
        XCTAssertEqual(overdue, 1)
        XCTAssertEqual(expired.sorted().prefix(2), [1, 2])
        lock.unlock()
        (slow + [late]).forEach(watch.end)
    }
}
