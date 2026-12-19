import AppKit
import Shared

/// The universal fallback: every file, whatever it is, opens as hex instantly.
final class HexRowsView: RowsView, Findable {
    private static let chunkBytes = 4096
    private static let digits = Array("0123456789abcdef".utf8)

    private let doc: Int
    private let fileSize: Int64
    private let status: (String) -> Void
    private var chunks: [Int: Data] = [:]
    private var pending = Set<Int>()
    private var highlight: Range<Int64>?
    private var lastQuery = ""
    private var notice: String?
    private let offsetDigits: Int
    private let pad: CGFloat = 12

    init(doc: Int, fileSize: Int64, status: @escaping (String) -> Void) {
        self.doc = doc
        self.fileSize = fileSize
        self.status = status
        offsetDigits = max(8, (String(max(fileSize, 1), radix: 16).count + 1) / 2 * 2)
        super.init(frame: .zero)
        rowCount = Int((fileSize + 15) / 16)
        contentWidth = 0
        report()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A row as it would be read aloud: where it is in the file, then its bytes.
    override func accessibleText(row: Int) -> String? {
        guard let data = bytes(row: row) else { return nil }
        return String(format: "%08x: ", row * 16) + data.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
    override var accessibleName: String { "Bytes" }

    private func bytes(row r: Int) -> Data? {
        let offset = r * 16
        let c = offset / Self.chunkBytes, i = offset % Self.chunkBytes
        if let chunk = chunks[c], i < chunk.count {
            return chunk.subdata(in: i..<min(i + 16, chunk.count))
        }
        fetch(c)
        return nil
    }

    private func fetch(_ c: Int) {
        guard !pending.contains(c) else { return }
        pending.insert(c)
        Renderer.shared.proxy.bytes(doc, offset: Int64(c * Self.chunkBytes), count: Self.chunkBytes) { [weak self] data in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pending.remove(c)
                guard let data, !data.isEmpty else { return }
                self.chunks[c] = data
                if self.chunks.count > 64 {
                    let here = Int(self.top) * 16 / Self.chunkBytes
                    let far = self.chunks.keys.sorted { abs($0 - here) > abs($1 - here) }.prefix(24)
                    far.forEach { self.chunks[$0] = nil }
                }
                self.needsDisplay = true
            }
        }
    }

    private func report() {
        var parts: [String] = []
        if let notice { parts.append(notice) }
        let offset = min(Int64(top) * 16, max(fileSize - 1, 0))
        parts.append("Offset 0x" + String(offset, radix: 16, uppercase: true))
        parts.append("\(grouped(Int(fileSize))) bytes")
        status(parts.joined(separator: "  ·  "))
    }

    override func didScroll() { report() }

    // Columns: offset, two spaces, 16 hex cells with a gap after the eighth, a space, ASCII.
    private func hexColumn(_ i: Int) -> Int { offsetDigits + 2 + i * 3 + (i >= 8 ? 1 : 0) }
    private var asciiColumn: Int { offsetDigits + 2 + 49 + 1 }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        let originX = pad - xOffset
        contentWidth = pad * 2 + CGFloat(asciiColumn + 16) * charWidth
        let total = asciiColumn + 16
        let primary: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]

        forEachVisibleRow { r, y in
            guard let data = bytes(row: r) else { return }
            let rowStart = Int64(r) * 16

            if let h = highlight, h.lowerBound < rowStart + 16, h.upperBound > rowStart {
                let lo = Int(max(h.lowerBound, rowStart) - rowStart)
                let hi = Int(min(h.upperBound, rowStart + Int64(data.count)) - rowStart)
                if hi > lo {
                    NSColor.findHighlightColor.setFill()
                    let x0 = originX + CGFloat(hexColumn(lo)) * charWidth - 2
                    let x1 = originX + CGFloat(hexColumn(hi - 1) + 2) * charWidth + 2
                    NSBezierPath(roundedRect: NSRect(x: x0, y: y, width: x1 - x0, height: rowHeight), xRadius: 3, yRadius: 3).fill()
                    let a0 = originX + CGFloat(asciiColumn + lo) * charWidth
                    NSBezierPath(roundedRect: NSRect(x: a0, y: y, width: CGFloat(hi - lo) * charWidth, height: rowHeight), xRadius: 3, yRadius: 3).fill()
                }
            }

            var buf = [UInt8](repeating: 0x20, count: total)
            var o = rowStart
            for d in stride(from: offsetDigits - 1, through: 0, by: -1) {
                buf[d] = Self.digits[Int(o & 15)]
                o >>= 4
            }
            for (i, b) in data.enumerated() {
                let c = hexColumn(i)
                buf[c] = Self.digits[Int(b >> 4)]
                buf[c + 1] = Self.digits[Int(b & 15)]
                buf[asciiColumn + i] = (b >= 0x20 && b < 0x7F) ? b : 0x2E
            }
            let s = NSMutableAttributedString(string: String(decoding: buf, as: UTF8.self), attributes: primary)
            s.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: NSRange(location: 0, length: offsetDigits))
            s.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: asciiColumn, length: 16))
            s.draw(at: NSPoint(x: originX, y: y + 1))
        }
    }

    func find(_ query: String, backwards: Bool) {
        guard !query.isEmpty else { return }
        if query != lastQuery {
            lastQuery = query
            highlight = nil
        }
        search(query, backwards: backwards, wrapped: false)
    }

    private func search(_ query: String, backwards: Bool, wrapped: Bool) {
        let from: Int64
        if let h = highlight, !wrapped {
            from = h.lowerBound + (backwards ? -1 : 1)
        } else {
            from = backwards ? fileSize : 0
        }
        let needle = Data(query.utf8)
        Renderer.shared.proxy.find(doc, needle: needle, from: from, backwards: backwards, raw: true) { [weak self] offset, _, _, _ in
            DispatchQueue.main.async {
                guard let self, query == self.lastQuery else { return }
                if offset < 0 {
                    if !wrapped, self.highlight != nil { return self.search(query, backwards: backwards, wrapped: true) }
                    NSSound.beep()
                    self.notice = "No matches for “\(query)”"
                    return self.report()
                }
                self.notice = wrapped ? "Search wrapped" : nil
                self.highlight = offset..<(offset + Int64(needle.count))
                self.reveal(row: Int(offset / 16))
                self.report()
            }
        }
    }
}
