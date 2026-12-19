import AppKit
import Shared

/// Text of any size. Rows are fetched from the renderer in chunks as they
/// scroll into view; the app never holds more than a few thousand of them.
final class TextRowsView: RowsView, Findable, NSMenuItemValidation {
    struct Pos: Comparable {
        var row: Int
        var col: Int
        static func < (a: Pos, b: Pos) -> Bool { (a.row, a.col) < (b.row, b.col) }
    }

    private struct Chunk {
        var rows: [String]
        var lines: [Int]
        /// Per row: (start, length, token) in UTF-16 units.
        var spans: [[(Int, Int, Int)]]
    }

    /// Unpacks the renderer's span stream, discarding anything out of range.
    private static func unpack(_ data: Data, rows: [String]) -> [[(Int, Int, Int)]] {
        var raw = [UInt16](repeating: 0, count: data.count / 2)
        _ = raw.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        var out: [[(Int, Int, Int)]] = []
        var p = 0
        for text in rows {
            guard p < raw.count else { break }
            let n = Int(raw[p])
            p += 1
            guard p + n * 3 <= raw.count else { break }
            let length = text.utf16.count
            var spans: [(Int, Int, Int)] = []
            for k in 0..<n {
                let at = Int(raw[p + k * 3]), len = Int(raw[p + k * 3 + 1])
                if len > 0, at + len <= length { spans.append((at, len, Int(raw[p + k * 3 + 2]))) }
            }
            p += n * 3
            out.append(spans)
        }
        return out
    }

    private static let chunkRows = 256
    private static let tab = "    "

    private let doc: Int
    private let fileSize: Int64
    private let status: (String) -> Void
    private var chunks: [Int: Chunk] = [:]
    private var pending = Set<Int>()
    private var lineCount = 0
    private var indexed: Int64 = 0
    private var done = false
    private var anchor: Pos?
    private var head: Pos?
    private var maxColumns = 0
    private var lastQuery = ""
    private var lastMatch: Int64?
    private var notice: String?
    /// A match in rows the app has not been told about yet; shown once it has.
    private var pendingReveal: Int?
    /// Laid-out lines by row. Laying a line out costs far more than drawing it, and a scroll
    /// redraws the same rows many times, so each is laid out once and kept until it changes.
    private var laidOut: [Int: CTLine] = [:]
    private var laidOutNumbers: [Int: CTLine] = [:]
    private let pad: CGFloat = 10

    init(doc: Int, fileSize: Int64, status: @escaping (String) -> Void) {
        self.doc = doc
        self.fileSize = fileSize
        self.status = status
        super.init(frame: .zero)
        poll()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var gutter: CGFloat {
        CGFloat(max(3, String(max(lineCount, 1)).count)) * charWidth + pad * 2
    }

    // MARK: Data

    private func poll() {
        Renderer.shared.proxy.textStatus(doc) { [weak self] rows, lines, bytes, done in
            DispatchQueue.main.async {
                guard let self else { return }
                if rows != self.rowCount {
                    // Chunks fetched while indexing may be short; refetch those. The lines laid out
                    // from them go when the new text arrives, and nothing else has changed.
                    self.chunks = self.chunks.filter { $0.value.rows.count == Self.chunkRows }
                }
                self.lineCount = lines
                self.indexed = bytes
                self.done = done
                self.rowCount = rows
                if let row = self.pendingReveal, row < rows {
                    self.pendingReveal = nil
                    self.layoutSubtreeIfNeeded()
                    self.reveal(row: row)
                }
                self.needsDisplay = true
                self.report()
                if !done {
                    // Before the first rows exist, ask again almost at once: the first screen should not
                    // wait out the relaxed interval that is right for a long index in progress.
                    DispatchQueue.main.asyncAfter(deadline: .now() + (rows == 0 ? 0.003 : 0.1)) { [weak self] in self?.poll() }
                }
            }
        }
    }

    override func accessibleText(row: Int) -> String? { row < rowCount ? self.row(row)?.text : nil }
    override var accessibleName: String { "Text" }

    private func row(_ r: Int) -> (text: String, line: Int)? {
        let c = r / Self.chunkRows, i = r % Self.chunkRows
        if let chunk = chunks[c], i < chunk.rows.count { return (chunk.rows[i], chunk.lines[i]) }
        fetch(c)
        return nil
    }

    private func fetch(_ c: Int) {
        guard !pending.contains(c) else { return }
        pending.insert(c)
        Renderer.shared.proxy.textRows(doc, start: c * Self.chunkRows, count: Self.chunkRows) { [weak self] rows, lines, spans in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pending.remove(c)
                guard rows.count == lines.count, !rows.isEmpty else { return }
                self.take(c, Chunk(rows: rows, lines: lines, spans: Self.unpack(spans, rows: rows)))
            }
        }
    }

    private func take(_ c: Int, _ chunk: Chunk) {
        chunks[c] = chunk
        // Only these rows have new text. Every other line is still good, those on screen among
        // them; a line number is laid out by its number, which says the same thing for ever; and
        // the gutter's width is applied when a line is drawn, so no laid-out line depends on it.
        for r in (c * Self.chunkRows)..<((c + 1) * Self.chunkRows) { laidOut[r] = nil }
        if chunks.count > 64 {
            let here = Int(top) / Self.chunkRows
            let far = chunks.keys.sorted { abs($0 - here) > abs($1 - here) }.prefix(24)
            far.forEach { chunks[$0] = nil }
        }
        needsDisplay = true
        report()
    }

    private func report() {
        var parts: [String] = []
        if let notice { parts.append(notice) }
        if let line = chunks[Int(top) / Self.chunkRows]?.lines[safe: Int(top) % Self.chunkRows], line > 0 {
            parts.append("Line \(grouped(line))")
        }
        parts.append("\(grouped(lineCount)) \(lineCount == 1 ? "line" : "lines")")
        if !done, fileSize > 0 { parts.append("Indexing \(Int(indexed * 100 / fileSize))%") }
        status(parts.joined(separator: "  ·  "))
    }

    override func didScroll() { report() }

    // MARK: Drawing

    private func display(_ s: String) -> String {
        s.contains("\t") ? s.replacingOccurrences(of: "\t", with: Self.tab) : s
    }

    private func line(_ s: String) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: display(s), attributes: [.font: font]))
    }

    /// Tabs draw as four cells, so display and source columns differ.
    private func displayIndex(_ s: String, _ col: Int) -> Int {
        var d = 0
        for (i, u) in s.utf16.enumerated() {
            if i >= col { break }
            d += u == 9 ? 4 : 1
        }
        return d
    }

    private func sourceIndex(_ s: String, _ display: Int) -> Int {
        var d = 0
        for (i, u) in s.utf16.enumerated() {
            let w = u == 9 ? 4 : 1
            if d + w > display { return i }
            d += w
        }
        return s.utf16.count
    }

    private func x(_ s: String, _ col: Int) -> CGFloat {
        CTLineGetOffsetForStringIndex(line(s), displayIndex(s, col), nil)
    }

    private var selection: (Pos, Pos)? {
        guard let a = anchor, let h = head, a != h else { return nil }
        return a < h ? (a, h) : (h, a)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        let textX = gutter + pad - xOffset
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        // The view is flipped, so text needs its own flip to stand upright.
        let context = NSGraphicsContext.current?.cgContext
        context?.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let baseline = ceil(font.ascender)
        let sel = selection
        var numbers: [(Int, CGFloat)] = []

        forEachVisibleRow { r, y in
            guard let (text, lineNumber) = row(r) else { return }
            let shown = display(text)
            maxColumns = max(maxColumns, shown.utf16.count)
            if let (a, b) = sel, r >= a.row, r <= b.row {
                let x0 = r == a.row ? x(text, a.col) : 0
                let x1 = r == b.row ? x(text, b.col) : CGFloat(shown.utf16.count + 1) * charWidth
                NSColor.selectedTextBackgroundColor.setFill()
                NSRect(x: textX + x0, y: y, width: max(x1 - x0, 0), height: rowHeight).fill()
            }
            let laid: CTLine
            if let cached = laidOut[r] {
                laid = cached
            } else {
                let styled = NSMutableAttributedString(string: shown, attributes: attrs)
                if let spans = chunks[r / Self.chunkRows]?.spans[safe: r % Self.chunkRows], !spans.isEmpty {
                    let hasTabs = shown.utf16.count != text.utf16.count
                    for (at, length, token) in spans {
                        guard let color = Theme.color(token) else { continue }
                        let lo = hasTabs ? displayIndex(text, at) : at
                        let hi = hasTabs ? displayIndex(text, at + length) : at + length
                        styled.addAttribute(.foregroundColor, value: color, range: NSRange(location: lo, length: hi - lo))
                    }
                }
                laid = CTLineCreateWithAttributedString(styled)
                testLayouts += 1
                if laidOut.count > 3000 { laidOut.removeAll(keepingCapacity: true) }
                laidOut[r] = laid
            }
            context?.textPosition = CGPoint(x: textX, y: y + 1 + baseline)
            if let context { CTLineDraw(laid, context) }
            if lineNumber > 0 { numbers.append((lineNumber, y)) }
        }
        contentWidth = gutter + pad * 2 + CGFloat(maxColumns) * charWidth

        // The gutter is painted last so horizontally scrolled text slides under it.
        NSColor.textBackgroundColor.setFill()
        NSRect(x: 0, y: 0, width: gutter, height: bounds.height).fill()
        NSColor.separatorColor.setFill()
        NSRect(x: gutter - 1, y: 0, width: 1, height: bounds.height).fill()
        let numberAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize - 1, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let numberBaseline = ceil(font.ascender)
        for (n, y) in numbers {
            let laid: CTLine
            if let cached = laidOutNumbers[n] {
                laid = cached
            } else {
                laid = CTLineCreateWithAttributedString(NSAttributedString(string: String(n), attributes: numberAttrs))
                if laidOutNumbers.count > 3000 { laidOutNumbers.removeAll(keepingCapacity: true) }
                laidOutNumbers[n] = laid
            }
            let width = CGFloat(CTLineGetTypographicBounds(laid, nil, nil, nil))
            context?.textPosition = CGPoint(x: gutter - pad - width, y: y + 1.5 + numberBaseline)
            if let context { CTLineDraw(laid, context) }
        }
    }

    /// Colours are resolved when a line is laid out, so a change of text, font or appearance starts over.
    private func forgetLayout() {
        laidOut.removeAll(keepingCapacity: true)
        laidOutNumbers.removeAll(keepingCapacity: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        forgetLayout()
        super.viewDidChangeEffectiveAppearance()
    }

    override func metricsChanged() { forgetLayout() }

    // MARK: Selection

    private func position(at p: NSPoint) -> Pos {
        guard rowCount > 0 else { return Pos(row: 0, col: 0) }
        let r = min(max(0, Int(top + Double(p.y / rowHeight))), rowCount - 1)
        guard let (text, _) = row(r) else { return Pos(row: r, col: 0) }
        let shown = CTLineGetStringIndexForPosition(line(text), CGPoint(x: p.x - gutter - pad + xOffset, y: 0))
        return Pos(row: r, col: sourceIndex(text, max(0, shown)))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = position(at: convert(event.locationInWindow, from: nil))
        if event.modifierFlags.contains(.shift), anchor != nil {
            head = p
        } else {
            anchor = p
            head = p
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if point.y < 0 { scroll(toTop: top - 1) }
        if point.y > bounds.height { scroll(toTop: top + 1) }
        head = position(at: point)
        needsDisplay = true
    }

    @objc override func selectAll(_ sender: Any?) {
        guard rowCount > 0 else { return }
        anchor = Pos(row: 0, col: 0)
        head = Pos(row: rowCount - 1, col: Int.max / 2)
        needsDisplay = true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? selection != nil : true
    }

    /// Copies the selection by streaming rows from the renderer; rows that
    /// continue a long line are rejoined so the clipboard matches the file.
    @objc func copy(_ sender: Any?) {
        guard let (a, b) = selection else { return }
        guard b.row - a.row < 2_000_000 else {
            NSSound.beep()
            notice = "Selection is too large to copy"
            return report()
        }
        var out = ""
        func step(_ from: Int) {
            let n = min(20_000, b.row - from + 1)
            Renderer.shared.proxy.textRows(doc, start: from, count: n) { [weak self] rows, lines, _ in
                DispatchQueue.main.async {
                    guard self != nil, rows.count == lines.count else { return }
                    for (i, text) in rows.enumerated() {
                        let r = from + i
                        if r > a.row, lines[i] != 0 { out += "\n" }
                        let ns = text as NSString
                        let lo = r == a.row ? min(a.col, ns.length) : 0
                        let hi = r == b.row ? min(b.col, ns.length) : ns.length
                        out += ns.substring(with: NSRange(location: lo, length: max(0, hi - lo)))
                    }
                    if rows.isEmpty || from + rows.count > b.row {
                        clipboard.clearContents()
                        clipboard.setString(out, forType: .string)
                    } else {
                        step(from + rows.count)
                    }
                }
            }
        }
        step(a.row)
    }

    // MARK: Test support

    var testReady: Bool { rowCount > 0 && chunks[0] != nil }
    var testLoadedThrough: Int { (chunks.keys.max() ?? -1) * Self.chunkRows }
    /// Whether the rows from `row` to the end of its chunk have arrived.
    func testHasRows(from row: Int) -> Bool { chunks[row / Self.chunkRows] != nil }
    /// How many lines of text have been laid out, as against drawn from the ones kept.
    private(set) var testLayouts = 0
    /// How many rows one frame draws, the partly hidden ones included.
    var testRowsDrawn: Int {
        var n = 0
        forEachVisibleRow { _, _ in n += 1 }
        return n
    }
    /// The length of the line kept for a row, in UTF-16 units, or nil if none is kept.
    func testKeptLine(_ row: Int) -> Int? { laidOut[row].map { CTLineGetStringRange($0).length } }
    /// Puts rows in place of a chunk the way an answer from the renderer does.
    func testTake(chunk: Int, rows: [String]) {
        take(chunk, Chunk(rows: rows, lines: rows.indices.map { chunk * Self.chunkRows + $0 + 1 }, spans: rows.map { _ in [] }))
    }

    /// A point inside the given character cell, for synthesised mouse events.
    func testPoint(row: Int, col: Int) -> NSPoint {
        NSPoint(x: gutter + pad - xOffset + (CGFloat(col) + 0.3) * charWidth,
                y: CGFloat(Double(row) - top) * rowHeight + rowHeight / 2)
    }

    // MARK: Find

    func find(_ query: String, backwards: Bool) {
        guard !query.isEmpty else { return }
        // A new term continues from the previous match rather than jumping back to the top.
        let fresh = query != lastQuery
        lastQuery = query
        search(query, backwards: backwards, wrapped: false, fresh: fresh)
    }

    private func search(_ query: String, backwards: Bool, wrapped: Bool, fresh: Bool = false) {
        let from: Int64
        if wrapped || lastMatch == nil {
            from = backwards ? fileSize : 0
        } else if fresh, !backwards {
            from = lastMatch!
        } else {
            from = lastMatch! + (backwards ? -1 : 1)
        }
        Renderer.shared.proxy.find(doc, needle: Data(query.utf8), from: from, backwards: backwards, raw: false) { [weak self] offset, row, col, length in
            DispatchQueue.main.async {
                guard let self, query == self.lastQuery else { return }
                if offset < 0 {
                    if !wrapped, self.lastMatch != nil { return self.search(query, backwards: backwards, wrapped: true) }
                    NSSound.beep()
                    self.notice = "No matches for “\(query)”"
                    return self.report()
                }
                self.notice = wrapped ? "Search wrapped" : nil
                self.lastMatch = offset
                self.anchor = Pos(row: row, col: col)
                self.head = Pos(row: row, col: col + length)
                // Search can outrun the row count the app last heard about.
                self.pendingReveal = row >= self.rowCount ? row : nil
                self.layoutSubtreeIfNeeded()
                self.reveal(row: row)
                self.report()
            }
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
