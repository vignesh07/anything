import AppKit
import Shared

/// A spreadsheet-style grid over rows the renderer parsed. Like the text view,
/// it holds only the rows near the viewport, so a million-row CSV scrolls the
/// same as a ten-row one.
final class GridRows: RowsView, NSMenuItemValidation {
    struct Cell: Equatable {
        var row: Int
        var col: Int
    }

    private static let chunkRows = 128
    private let doc: Int
    private var sheet = 0
    /// CSV keeps its column names in record 0; spreadsheets use letters instead.
    private var headerRow = false
    private var columns = 0
    private var widths: [CGFloat] = []
    private var edges: [CGFloat] = [0]
    private var chunks: [Int: [[String]]] = [:]
    private var pending = Set<Int>()
    private var generation = 0
    private var measured = false
    private var anchor: Cell?
    private var head: Cell?
    private var lastQuery = ""
    /// Column whose right edge is being dragged, and where the drag began.
    private var resizing: (col: Int, startX: CGFloat, startWidth: CGFloat)?
    /// A search asked for before any rows were known; run once they are.
    private var waitingFind: (query: String, backwards: Bool)?
    var selectionChanged: ((String?) -> Void)?
    var notice: ((String?) -> Void)?

    private let cellFont = NSFont.systemFont(ofSize: 12.5)
    private let headFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    private let left: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()
    private let right: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        p.alignment = .right
        return p
    }()

    init(doc: Int) {
        self.doc = doc
        super.init(frame: .zero)
        font = cellFont
        rowPadding = 9
        topInset = rowHeight
    }

    required init?(coder: NSCoder) { fatalError() }

    private var offset: Int { headerRow ? 1 : 0 }
    private var gutter: CGFloat { CGFloat(max(3, String(max(rowCount, 1)).count)) * 7.5 + 20 }

    /// Points the grid at a sheet. Called again as a file being indexed grows.
    func configure(sheet: Int, rows: Int, columns: Int, headerRow: Bool) {
        if sheet != self.sheet || headerRow != self.headerRow {
            generation += 1
            chunks = [:]
            pending = []
            measured = false
            anchor = nil
            head = nil
            scroll(toTop: 0, x: 0)
        }
        self.sheet = sheet
        self.headerRow = headerRow
        if columns != self.columns {
            self.columns = columns
            if !measured { layoutColumns(sample: []) }
        }
        // Rows fetched while the file was still being indexed may be incomplete.
        if rows - (headerRow ? 1 : 0) != rowCount { chunks = chunks.filter { $0.value.count == Self.chunkRows } }
        rowCount = max(0, rows - (headerRow ? 1 : 0))
        needsDisplay = true
        if rowCount > 0, let waiting = waitingFind {
            waitingFind = nil
            find(waiting.query, backwards: waiting.backwards)
        }
    }

    private func layoutColumns(sample: [[String]]) {
        let attrs: [NSAttributedString.Key: Any] = [.font: cellFont]
        widths = (0..<columns).map { c in
            guard c < 300 else { return 110 }
            var w = (title(c) as NSString).size(withAttributes: [.font: headFont]).width
            for row in sample.prefix(80) where c < row.count {
                w = max(w, (String(row[c].prefix(60)) as NSString).size(withAttributes: attrs).width)
            }
            return min(max(w + 22, 56), 340)
        }
        edges = widths.reduce(into: [0]) { $0.append($0.last! + $1) }
        contentWidth = gutter + (edges.last ?? 0)
    }

    static func letters(_ column: Int) -> String {
        var n = column + 1, s = ""
        while n > 0 {
            s = String(UnicodeScalar(UInt8(65 + (n - 1) % 26))) + s
            n = (n - 1) / 26
        }
        return s
    }

    private func title(_ c: Int) -> String {
        guard headerRow else { return Self.letters(c) }
        guard let names = chunks[0]?.first, c < names.count, !names[c].isEmpty else { return Self.letters(c) }
        return names[c]
    }

    // MARK: Data

    /// A row read across, cell by cell.
    override func accessibleText(row: Int) -> String? { record(row)?.joined(separator: ", ") }
    override var accessibleName: String { "Table" }

    private func record(_ i: Int) -> [String]? {
        let c = i / Self.chunkRows, k = i % Self.chunkRows
        if let chunk = chunks[c], k < chunk.count { return chunk[k] }
        fetch(c)
        return nil
    }

    private func fetch(_ c: Int) {
        guard !pending.contains(c) else { return }
        pending.insert(c)
        let gen = generation
        Renderer.shared.proxy.tableRows(doc, sheet: sheet, start: c * Self.chunkRows, count: Self.chunkRows) { [weak self] data in
            let rows = data.flatMap { try? JSONDecoder().decode([[String]].self, from: $0) } ?? []
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                self.pending.remove(c)
                guard !rows.isEmpty else { return }
                self.chunks[c] = rows
                if c == 0, !self.measured {
                    self.measured = true
                    self.layoutColumns(sample: rows)
                }
                if self.chunks.count > 80 {
                    let here = Int(self.top) / Self.chunkRows
                    // Chunk 0 holds the column names, so it is never dropped.
                    let far = self.chunks.keys.filter { $0 != 0 }.sorted { abs($0 - here) > abs($1 - here) }.prefix(30)
                    far.forEach { self.chunks[$0] = nil }
                }
                self.needsDisplay = true
            }
        }
    }

    // MARK: Drawing

    private static func isNumeric(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, s.utf8.count <= 24 else { return false }
        guard (first.value >= 48 && first.value <= 57) || "-+.$€£(".unicodeScalars.contains(first) else { return false }
        var t = s
        t.removeAll { ",$€£%() ".contains($0) }
        return Double(t) != nil
    }

    private var selection: (rows: ClosedRange<Int>, cols: ClosedRange<Int>)? {
        guard let a = anchor, let h = head else { return nil }
        return (min(a.row, h.row)...max(a.row, h.row), min(a.col, h.col)...max(a.col, h.col))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        guard columns > 0, edges.count == columns + 1 else { return }
        let g = gutter
        let x0 = g - xOffset
        let firstCol = max(0, (edges.firstIndex { $0 + x0 > g } ?? 1) - 1)
        let lastCol = min(columns - 1, (edges.firstIndex { $0 + x0 >= bounds.width } ?? columns) - 1)
        guard firstCol <= lastCol else { return }
        let sel = selection
        let line = NSColor.separatorColor.withAlphaComponent(0.35)
        let pad = (rowHeight - ceil(cellFont.ascender - cellFont.descender)) / 2
        var numbers: [(Int, CGFloat)] = []

        forEachVisibleRow { r, y in
            if r % 2 == 1 {
                NSColor.alternatingContentBackgroundColors[1].setFill()
                NSRect(x: g, y: y, width: bounds.width - g, height: rowHeight).fill()
            }
            if let sel, sel.rows.contains(r) {
                let a = max(sel.cols.lowerBound, firstCol), b = min(sel.cols.upperBound, lastCol)
                if a <= b {
                    NSColor.selectedContentBackgroundColor.withAlphaComponent(0.28).setFill()
                    NSRect(x: x0 + edges[a], y: y, width: edges[b + 1] - edges[a], height: rowHeight).fill()
                }
            }
            if let cells = record(r + offset) {
                for c in firstCol...lastCol where c < cells.count && !cells[c].isEmpty {
                    let text = cells[c].count > 300 ? String(cells[c].prefix(300)) : cells[c]
                    let numeric = Self.isNumeric(text)
                    (text as NSString).draw(
                        in: NSRect(x: x0 + edges[c] + 9, y: y + pad, width: widths[c] - 18, height: rowHeight - pad),
                        withAttributes: [.font: cellFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: numeric ? right : left])
                }
            }
            line.setFill()
            NSRect(x: g, y: y + rowHeight - 0.5, width: bounds.width - g, height: 0.5).fill()
            numbers.append((r + 1, y))
        }
        line.setFill()
        for c in firstCol...lastCol {
            NSRect(x: x0 + edges[c + 1] - 0.5, y: topInset, width: 0.5, height: bounds.height - topInset).fill()
        }

        // Pinned column header, then the row-number gutter, then the corner over both.
        let chrome = NSColor.windowBackgroundColor
        chrome.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: topInset).fill()
        let headPad = (topInset - ceil(headFont.ascender - headFont.descender)) / 2
        for c in firstCol...lastCol {
            let selected = sel?.cols.contains(c) ?? false
            (title(c) as NSString).draw(
                in: NSRect(x: x0 + edges[c] + 9, y: headPad, width: widths[c] - 18, height: topInset - headPad),
                withAttributes: [.font: headFont, .paragraphStyle: left,
                                 .foregroundColor: selected ? NSColor.labelColor : NSColor.secondaryLabelColor])
            line.setFill()
            NSRect(x: x0 + edges[c + 1] - 0.5, y: 0, width: 0.5, height: topInset).fill()
        }
        chrome.setFill()
        NSRect(x: 0, y: 0, width: g, height: bounds.height).fill()
        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        for (n, y) in numbers where y + rowHeight > topInset {
            let selected = sel?.rows.contains(n - 1) ?? false
            let s = NSAttributedString(string: String(n), attributes: [
                .font: numberFont, .foregroundColor: selected ? NSColor.labelColor : NSColor.tertiaryLabelColor])
            // Clip numbers scrolling up under the header.
            if y + pad >= topInset - 2 { s.draw(at: NSPoint(x: g - 9 - s.size().width, y: y + pad + 0.5)) }
        }
        chrome.setFill()
        NSRect(x: 0, y: 0, width: g, height: topInset).fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: topInset - 0.5, width: bounds.width, height: 0.5).fill()
        NSRect(x: g - 0.5, y: 0, width: 0.5, height: bounds.height).fill()
    }

    // MARK: Selection

    private func cell(at p: NSPoint) -> Cell? {
        guard rowCount > 0, columns > 0, p.y >= topInset else { return nil }
        let r = min(max(0, Int(top + Double((p.y - topInset) / rowHeight))), rowCount - 1)
        let x = p.x - gutter + xOffset
        let c = min(max(0, (edges.firstIndex { $0 > x } ?? columns) - 1), columns - 1)
        return Cell(row: r, col: c)
    }

    private func select(_ a: Cell?, _ h: Cell?) {
        anchor = a
        head = h
        needsDisplay = true
        guard let h, let cells = record(h.row + offset) else { return selectionChanged?(nil) ?? () }
        let value = h.col < cells.count ? cells[h.col] : ""
        selectionChanged?("\(Self.letters(h.col))\(h.row + 1): \(value.count > 200 ? String(value.prefix(200)) + "…" : value)")
    }

    /// The column whose right edge is within reach of `p`, if `p` is in the header.
    private func edge(at p: NSPoint) -> Int? {
        guard p.y < topInset, p.x > gutter, edges.count == columns + 1 else { return nil }
        let x = p.x - gutter + xOffset
        return (0..<columns).first { abs(edges[$0 + 1] - x) <= 4 }
    }

    private func setWidth(_ w: CGFloat, column c: Int) {
        widths[c] = min(max(w, 36), 1200)
        edges = widths.reduce(into: [0]) { $0.append($0.last! + $1) }
        contentWidth = gutter + (edges.last ?? 0)
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    /// Width that fits the column's title and the rows currently loaded around the viewport.
    private func fittedWidth(_ c: Int) -> CGFloat {
        var w = (title(c) as NSString).size(withAttributes: [.font: headFont]).width
        forEachVisibleRow { r, _ in
            if let cells = record(r + offset), c < cells.count {
                w = max(w, (String(cells[c].prefix(400)) as NSString).size(withAttributes: [.font: cellFont]).width)
            }
        }
        return w + 22
    }

    override func resetCursorRects() {
        guard edges.count == columns + 1 else { return }
        for c in 0..<columns {
            let x = gutter - xOffset + edges[c + 1]
            if x > gutter, x < bounds.width {
                addCursorRect(NSRect(x: x - 4, y: 0, width: 8, height: topInset), cursor: .resizeLeftRight)
            }
        }
    }

    override func didScroll() { window?.invalidateCursorRects(for: self) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if let c = edge(at: point) {
            // Double-click a column edge to fit its contents, as in any spreadsheet.
            if event.clickCount == 2 { return setWidth(fittedWidth(c), column: c) }
            resizing = (c, point.x, widths[c])
            return
        }
        let c = cell(at: convert(event.locationInWindow, from: nil))
        select(event.modifierFlags.contains(.shift) ? anchor ?? c : c, c)
    }

    override func mouseUp(with event: NSEvent) { resizing = nil }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let r = resizing { return setWidth(r.startWidth + p.x - r.startX, column: r.col) }
        if p.y < topInset { scroll(toTop: top - 1) }
        if p.y > bounds.height { scroll(toTop: top + 1) }
        if let c = cell(at: NSPoint(x: p.x, y: min(max(p.y, topInset), bounds.height - 1))) { select(anchor, c) }
    }

    private func show(_ c: Cell) {
        reveal(row: c.row)
        guard c.col < widths.count else { return }
        let visibleWidth = bounds.width - gutter
        if edges[c.col] < xOffset || edges[c.col + 1] > xOffset + visibleWidth {
            scroll(toTop: top, x: max(0, edges[c.col] - 40))
        }
    }

    override func keyDown(with event: NSEvent) {
        guard var h = head, !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 125: h.row = min(rowCount - 1, h.row + 1)
        case 126: h.row = max(0, h.row - 1)
        case 123: h.col = max(0, h.col - 1)
        case 124: h.col = min(columns - 1, h.col + 1)
        default: return super.keyDown(with: event)
        }
        select(event.modifierFlags.contains(.shift) ? anchor : h, h)
        show(h)
    }

    @objc override func selectAll(_ sender: Any?) {
        guard rowCount > 0, columns > 0 else { return }
        select(Cell(row: 0, col: 0), Cell(row: rowCount - 1, col: columns - 1))
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? selection != nil : true
    }

    /// Copies the selection as tab-separated text, which pastes into any spreadsheet.
    @objc func copy(_ sender: Any?) {
        guard let sel = selection else { return }
        guard sel.rows.count <= 500_000 else {
            NSSound.beep()
            notice?("Selection is too large to copy")
            return
        }
        var out = ""
        let gen = generation
        func step(_ from: Int) {
            let n = min(10_000, sel.rows.upperBound - from + 1)
            Renderer.shared.proxy.tableRows(doc, sheet: sheet, start: from + offset, count: n) { [weak self] data in
                let rows = data.flatMap { try? JSONDecoder().decode([[String]].self, from: $0) } ?? []
                DispatchQueue.main.async {
                    guard let self, gen == self.generation else { return }
                    for cells in rows {
                        let picked = sel.cols.map { $0 < cells.count ? cells[$0].replacingOccurrences(of: "\t", with: " ") : "" }
                        out += picked.joined(separator: "\t") + "\n"
                    }
                    if rows.isEmpty || from + rows.count > sel.rows.upperBound {
                        if sel.rows.count == 1, out.hasSuffix("\n") { out.removeLast() }
                        clipboard.clearContents()
                        clipboard.setString(out, forType: .string)
                    } else {
                        step(from + rows.count)
                    }
                }
            }
        }
        step(sel.rows.lowerBound)
    }

    // MARK: Test support

    var testReady: Bool { rowCount > 0 && measured }
    func testWidth(_ c: Int) -> CGFloat { widths[c] }

    func testPoint(row: Int, col: Int) -> NSPoint {
        NSPoint(x: gutter - xOffset + (edges[col] + edges[col + 1]) / 2,
                y: topInset + CGFloat(Double(row) - top) * rowHeight + rowHeight / 2)
    }

    func testEdgePoint(col: Int) -> NSPoint { NSPoint(x: gutter - xOffset + edges[col + 1], y: topInset / 2) }

    // MARK: Find

    func find(_ query: String, backwards: Bool) {
        guard !query.isEmpty else { return }
        guard rowCount > 0 else {
            waitingFind = (query, backwards)
            return
        }
        let fresh = query != lastQuery
        lastQuery = query
        var row = offset, col = 0
        if let h = head, !fresh {
            row = h.row + offset
            col = h.col + (backwards ? -1 : 1)
        } else if backwards {
            row = rowCount - 1 + offset
            col = Int.max / 2
        }
        if col < 0 {
            row -= 1
            col = Int.max / 2
        }
        search(query, row: row, col: col, backwards: backwards, wrapped: false)
    }

    private func search(_ query: String, row: Int, col: Int, backwards: Bool, wrapped: Bool) {
        guard row >= offset else { return finish(query, nil, backwards: backwards, wrapped: wrapped) }
        let gen = generation
        Renderer.shared.proxy.tableFind(doc, sheet: sheet, query: query, row: row, column: col, backwards: backwards) { [weak self] r, c in
            DispatchQueue.main.async {
                guard let self, gen == self.generation, query == self.lastQuery else { return }
                self.finish(query, r >= self.offset ? Cell(row: r - self.offset, col: c) : nil, backwards: backwards, wrapped: wrapped)
            }
        }
    }

    private func finish(_ query: String, _ found: Cell?, backwards: Bool, wrapped: Bool) {
        if let found {
            notice?(wrapped ? "Search wrapped" : nil)
            layoutSubtreeIfNeeded()
            select(found, found)
            return show(found)
        }
        if !wrapped, head != nil {
            let row = backwards ? rowCount - 1 + offset : offset
            return search(query, row: row, col: backwards ? Int.max / 2 : 0, backwards: backwards, wrapped: true)
        }
        NSSound.beep()
        notice?("No matches for “\(query)”")
    }
}

/// CSV, TSV and Excel workbooks. Owns the grid, the sheet switcher, and the
/// polling that lets a huge CSV be read while it is still being indexed.
final class TableContentView: NSView, Findable {
    private let doc: Int
    private let status: (String) -> Void
    private let grid: GridRows
    var testRows: GridRows? { grid }
    private let sheets = NSPopUpButton()
    private let bar = NSView()
    private var info: TableInfo?
    private var cellText: String?
    private var noticeText: String?
    private var failed = false

    init(doc: Int, status: @escaping (String) -> Void) {
        self.doc = doc
        self.status = status
        grid = GridRows(doc: doc)
        super.init(frame: .zero)
        addSubview(grid)
        sheets.target = self
        sheets.action = #selector(sheetChanged)
        sheets.controlSize = .small
        sheets.font = .systemFont(ofSize: 11.5)
        sheets.isBordered = false
        bar.addSubview(sheets)
        bar.isHidden = true
        addSubview(bar)
        grid.selectionChanged = { [weak self] text in
            self?.cellText = text
            self?.report()
        }
        grid.notice = { [weak self] text in
            self?.noticeText = text
            self?.report()
        }
        status("Reading…")
        poll()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { window?.makeFirstResponder(grid) ?? false }

    override func layout() {
        super.layout()
        let barHeight: CGFloat = bar.isHidden ? 0 : 28
        // AppKit's origin is bottom-left: the sheet bar sits under the grid.
        bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        grid.frame = NSRect(x: 0, y: barHeight, width: bounds.width, height: bounds.height - barHeight)
        sheets.sizeToFit()
        sheets.frame.origin = NSPoint(x: 8, y: (barHeight - sheets.frame.height) / 2)
    }

    private func poll() {
        let proxy = Renderer.shared.proxy { [weak self] in self?.fail() }
        proxy.tableInfo(doc) { [weak self] data in
            let info = data.flatMap { try? JSONDecoder().decode(TableInfo.self, from: $0) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard let info, !info.sheets.isEmpty else { return self.fail() }
                let first = self.info == nil
                self.info = info
                if first, info.sheets.count > 1 {
                    self.sheets.addItems(withTitles: info.sheets.map { $0.name.isEmpty ? "Sheet" : $0.name })
                    self.bar.isHidden = false
                    self.needsLayout = true
                }
                self.apply()
                if !info.done {
                    let empty = (info.sheets.first?.rows ?? 0) == 0
                    DispatchQueue.main.asyncAfter(deadline: .now() + (empty ? 0.003 : 0.12)) { [weak self] in self?.poll() }
                }
            }
        }
    }

    private func apply() {
        guard let info else { return }
        let i = min(max(sheets.indexOfSelectedItem, 0), info.sheets.count - 1)
        let s = info.sheets[i]
        grid.configure(sheet: i, rows: s.rows, columns: s.columns, headerRow: info.headerRow)
        report()
    }

    @objc private func sheetChanged() {
        cellText = nil
        noticeText = nil
        apply()
        window?.makeFirstResponder(grid)
    }

    private func report() {
        guard let info, !failed else { return }
        let s = info.sheets[min(max(sheets.indexOfSelectedItem, 0), info.sheets.count - 1)]
        let rows = max(0, s.rows - (info.headerRow ? 1 : 0))
        var parts: [String] = []
        if let noticeText { parts.append(noticeText) }
        if let cellText { parts.append(cellText) }
        parts.append("\(grouped(rows)) \(rows == 1 ? "row" : "rows") × \(grouped(s.columns)) \(s.columns == 1 ? "column" : "columns")")
        if !info.done { parts.append("Indexing…") }
        if let note = info.note { parts.append(note) }
        status(parts.joined(separator: "  ·  "))
    }

    private func fail() {
        guard !failed else { return }
        failed = true
        grid.isHidden = true
        let message = MessageView(symbol: "tablecells", title: "This table could not be read",
                                  detail: "The file may be damaged or in an unsupported variant. Text and Hex still work.")
        message.frame = bounds
        message.autoresizingMask = [.width, .height]
        addSubview(message)
        status("")
    }

    func find(_ query: String, backwards: Bool) { grid.find(query, backwards: backwards) }

    var testGrid: GridRows { grid }
}
