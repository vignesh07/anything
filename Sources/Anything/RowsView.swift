import AppKit

/// A virtual list of fixed-height monospaced rows. It owns its scroll position
/// instead of living in an NSScrollView, so a file with a billion rows scrolls
/// exactly like one with ten: only the visible rows ever exist.
class RowsView: NSView {
    var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) {
        didSet { updateMetrics() }
    }
    /// Extra height per row beyond the font's own line height.
    var rowPadding: CGFloat = 3 {
        didSet { updateMetrics() }
    }
    /// Space reserved at the top for a pinned header; rows start below it.
    var topInset: CGFloat = 0
    /// For rows that are not lines of text: their height, whatever the font.
    var rowHeightOverride: CGFloat? {
        didSet { updateMetrics() }
    }
    private(set) var rowHeight: CGFloat = 16
    private(set) var charWidth: CGFloat = 7
    var rowCount = 0 {
        didSet {
            guard rowCount != oldValue else { return }
            scroll(toTop: top)
        }
    }
    private(set) var top: Double = 0
    private(set) var xOffset: CGFloat = 0
    /// Width of the widest row seen so far; bounds horizontal scrolling.
    var contentWidth: CGFloat = 0
    private let scroller = NSScroller(frame: NSRect(x: 0, y: 0, width: 16, height: 200))

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroller.scrollerStyle = .overlay
        scroller.knobStyle = .default
        scroller.target = self
        scroller.action = #selector(scrollerMoved)
        addSubview(scroller)
        // Views stopped clipping by default in macOS 14; partial rows must not spill out.
        if #available(macOS 14, *) { clipsToBounds = true }
        updateMetrics()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateMetrics() {
        rowHeight = rowHeightOverride ?? ceil(font.ascender - font.descender + font.leading) + rowPadding
        charWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        metricsChanged()
        scroll(toTop: top)
    }

    var visibleRows: Int { max(1, Int((bounds.height - topInset) / rowHeight)) }

    // MARK: Accessibility

    // These views draw their own rows, so nothing is said of them unless they say it. To
    // VoiceOver each is a text area holding the rows on screen, one line to a row: it can be read
    // through, a line at a time, and scrolled like any other. What is off screen is not offered:
    // a file can run to a hundred million rows.

    /// What a row reads as. Nil for a row whose contents have not arrived.
    func accessibleText(row: Int) -> String? { nil }
    /// What kind of thing this is, said once when it is reached.
    var accessibleName: String { "Contents" }

    private var accessibleRows: Range<Int> {
        let first = max(0, Int(top))
        return first..<max(first, min(rowCount, first + visibleRows + 1))
    }

    private var accessibleLines: [String] { accessibleRows.map { accessibleText(row: $0) ?? "" } }

    /// Where each line starts in the text they make joined by newlines, counted as NSString counts.
    private func lineStarts(_ lines: [String]) -> [Int] {
        var starts: [Int] = [], at = 0
        for line in lines {
            starts.append(at)
            at += (line as NSString).length + 1
        }
        return starts
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityRoleDescription() -> String? { accessibleName.lowercased() }
    override func accessibilityLabel() -> String? { accessibleName }
    override func accessibilityValue() -> Any? { accessibleLines.joined(separator: "\n") }
    override func accessibilityNumberOfCharacters() -> Int { (accessibleLines.joined(separator: "\n") as NSString).length }
    override func accessibilityVisibleCharacterRange() -> NSRange { NSRange(location: 0, length: accessibilityNumberOfCharacters()) }
    override func accessibilitySelectedText() -> String? { "" }
    override func accessibilitySelectedTextRange() -> NSRange { NSRange(location: 0, length: 0) }
    override func accessibilityInsertionPointLineNumber() -> Int { 0 }

    override func accessibilityString(for range: NSRange) -> String? {
        let text = accessibleLines.joined(separator: "\n") as NSString
        guard range.location >= 0, range.length >= 0, range.location + range.length <= text.length else { return nil }
        return text.substring(with: range)
    }

    override func accessibilityLine(for index: Int) -> Int {
        let starts = lineStarts(accessibleLines)
        return max(0, (starts.lastIndex { $0 <= index }) ?? 0)
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        let lines = accessibleLines, starts = lineStarts(lines)
        guard lines.indices.contains(line) else { return NSRange(location: 0, length: 0) }
        return NSRange(location: starts[line], length: (lines[line] as NSString).length)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect {
        // The row the range begins in, across the whole view: enough for the cursor to follow the reading.
        let line = accessibilityLine(for: range.location)
        let local = NSRect(x: 0, y: topInset + (CGFloat(accessibleRows.lowerBound + line) - CGFloat(top)) * rowHeight, width: bounds.width, height: rowHeight)
        return window?.convertToScreen(convert(local, to: nil)) ?? .zero
    }

    var testAccessibleValue: String { accessibilityValue() as? String ?? "" }

    /// The furthest the list scrolls. Text stops two rows past its end, which shows that it has
    /// ended; rows that are much taller than a line choose their own stop.
    var maxTop: Double {
        rowCount <= visibleRows ? 0 : Double(rowCount - visibleRows + 2)
    }

    /// How far one notch of a mouse wheel moves. A row is right for text and too far for tall rows.
    var wheelStep: CGFloat { rowHeight }

    /// True inside `didScroll` when the scroll is the user's own, by wheel, scroller or key, and
    /// not a position the view put itself at.
    private(set) var isUserScroll = false

    func userScroll(toTop newTop: Double, x: CGFloat? = nil) {
        isUserScroll = true
        defer { isUserScroll = false }
        scroll(toTop: newTop, x: x)
    }

    func scroll(toTop newTop: Double, x: CGFloat? = nil) {
        top = min(max(0, newTop), maxTop)
        if let x { xOffset = min(max(0, x), max(0, contentWidth - bounds.width + 48)) }
        scroller.isHidden = maxTop == 0
        scroller.knobProportion = CGFloat(min(1, Double(visibleRows) / Double(max(rowCount, 1))))
        scroller.doubleValue = maxTop > 0 ? top / maxTop : 0
        needsDisplay = true
        didScroll()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// Hook for subclasses that cache anything depending on the font.
    func metricsChanged() {}

    /// Hook for subclasses to refresh their status text.
    func didScroll() {}

    func reveal(row: Int) {
        if Double(row) < top || Double(row) > top + Double(visibleRows) - 2 {
            scroll(toTop: Double(row) - Double(visibleRows) / 3)
        } else {
            needsDisplay = true
        }
    }

    override func layout() {
        super.layout()
        let w = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
        scroller.frame = NSRect(x: bounds.maxX - w, y: 0, width: w, height: bounds.height)
        scroll(toTop: top, x: xOffset)
    }

    override func scrollWheel(with event: NSEvent) {
        var dy = event.scrollingDeltaY, dx = event.scrollingDeltaX
        if !event.hasPreciseScrollingDeltas {
            dy *= wheelStep
            dx *= charWidth * 4
        }
        if event.modifierFlags.contains(.shift), dx == 0 {
            dx = dy
            dy = 0
        }
        userScroll(toTop: top - Double(dy / rowHeight), x: xOffset - dx)
    }

    @objc private func scrollerMoved() {
        let page = Double(visibleRows - 1)
        switch scroller.hitPart {
        case .knob, .knobSlot: userScroll(toTop: scroller.doubleValue * maxTop)
        case .decrementPage: userScroll(toTop: top - page)
        case .incrementPage: userScroll(toTop: top + page)
        default: break
        }
    }

    override func keyDown(with event: NSEvent) {
        let page = Double(visibleRows - 1)
        let command = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case 125: userScroll(toTop: command ? maxTop : top + 1)
        case 126: userScroll(toTop: command ? 0 : top - 1)
        case 123: userScroll(toTop: top, x: xOffset - charWidth * 8)
        case 124: userScroll(toTop: top, x: xOffset + charWidth * 8)
        case 121: userScroll(toTop: top + page)
        case 116: userScroll(toTop: top - page)
        case 115: userScroll(toTop: 0)
        case 119: userScroll(toTop: maxTop)
        case 49: userScroll(toTop: event.modifierFlags.contains(.shift) ? top - page : top + page)
        default: super.keyDown(with: event)
        }
    }

    /// Calls `body(row, y)` for each row intersecting the view.
    func forEachVisibleRow(_ body: (Int, CGFloat) -> Void) {
        let first = Int(top)
        let offset = topInset - CGFloat(top - Double(first)) * rowHeight
        let n = Int(ceil((bounds.height - topInset) / rowHeight)) + 1
        for i in 0..<n where first + i < rowCount {
            body(first + i, offset + CGFloat(i) * rowHeight)
        }
    }

    @objc func zoomIn(_ sender: Any?) { resize(by: 1) }
    @objc func zoomOut(_ sender: Any?) { resize(by: -1) }
    @objc func zoomActual(_ sender: Any?) { resize(by: 12 - font.pointSize) }

    private func resize(by delta: CGFloat) {
        let size = min(40, max(8, font.pointSize + delta))
        font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}
