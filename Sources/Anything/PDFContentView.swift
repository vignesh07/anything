import AppKit
import Shared

/// Pages are rasterised in the renderer at exactly the resolution on screen and
/// re-rendered when you zoom. Text is selectable because the renderer also sends
/// each page's characters and their boxes; the app only hit-tests and highlights.
final class PDFContentView: NSView, Findable, NSMenuItemValidation {
    struct Pos: Comparable {
        var page: Int
        var index: Int
        static func < (a: Pos, b: Pos) -> Bool { (a.page, a.index) < (b.page, b.index) }
    }

    private struct PageText {
        let string: NSString
        /// One box per UTF-16 unit, top-left origin, in page points.
        let rects: [CGRect]
    }

    private final class PageView: NSView {
        var rendered = 0
        var requested = 0
        let highlight = CAShapeLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            layer?.backgroundColor = NSColor.white.cgColor
            layer?.contentsGravity = .resize
            layer?.borderWidth = 0.5
            layer?.borderColor = NSColor.black.withAlphaComponent(0.15).cgColor
            highlight.frame = bounds
            highlight.fillColor = NSColor.systemBlue.withAlphaComponent(0.32).cgColor
            layer?.addSublayer(highlight)
            let s = NSShadow()
            s.shadowColor = NSColor.black.withAlphaComponent(0.18)
            s.shadowBlurRadius = 8
            s.shadowOffset = NSSize(width: 0, height: -2)
            shadow = s
        }

        required init?(coder: NSCoder) { fatalError() }
    }

    private final class Canvas: NSView {
        var onMouse: ((NSEvent, Bool) -> Void)?
        override var isFlipped: Bool { true }
        override func mouseDown(with event: NSEvent) { onMouse?(event, true) }
        override func mouseDragged(with event: NSEvent) { onMouse?(event, false) }
    }

    private let doc: Int
    private let status: (String) -> Void
    private let canvas = Canvas()
    private let scroll: NSScrollView
    private var frames: [CGRect] = []
    private var pages: [Int: PageView] = [:]
    private var inflight = 0
    private var fitted = false
    private var texts: [Int: PageText] = [:]
    private var textWaiters: [Int: [() -> Void]] = [:]
    private var anchor: Pos?
    private var head: Pos?
    private var lastQuery = ""
    private var lastMatch: Pos?
    private var notice: String?
    private static let margin: CGFloat = 20
    private static let gap: CGFloat = 14

    init(doc: Int, pageSizes: [[Double]], status: @escaping (String) -> Void) {
        self.doc = doc
        self.status = status
        let sizes = pageSizes.map { CGSize(width: max(1, $0[safe: 0] ?? 612), height: max(1, $0[safe: 1] ?? 792)) }
        let widest = sizes.map(\.width).max() ?? 612
        var y = Self.margin
        for s in sizes {
            frames.append(CGRect(x: Self.margin + (widest - s.width) / 2, y: y, width: s.width, height: s.height))
            y += s.height + Self.gap
        }
        canvas.frame = NSRect(x: 0, y: 0, width: widest + Self.margin * 2, height: y - Self.gap + Self.margin)
        canvas.wantsLayer = true
        scroll = makeScrollView(document: canvas)
        scroll.minMagnification = 0.1
        scroll.maxMagnification = 8
        super.init(frame: .zero)
        addSubview(scroll)
        canvas.onMouse = { [weak self] event, down in self?.mouse(event, down: down) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(update), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    private var fit: CGFloat { bounds.width > 0 ? bounds.width / canvas.frame.width : 1 }

    // MARK: Accessibility

    // The pages are pictures. What can be read of them is their text, which the renderer gives a
    // page at a time: VoiceOver is given the text of the page in the middle of the view.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityRoleDescription() -> String? { "PDF page" }
    override func accessibilityLabel() -> String? { "Page \(currentPage + 1) of \(frames.count)" }

    override func accessibilityValue() -> Any? {
        let page = currentPage
        if let text = texts[page] { return text.string }
        // Asked for now, and there the next time it is read.
        loadText(page) { [weak self] in
            guard let self else { return }
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
        return ""
    }

    var testAccessible: (label: String, value: String) { (accessibilityLabel() ?? "", accessibilityValue() as? String ?? "") }

    private var currentPage: Int {
        let mid = scroll.documentVisibleRect.midY
        return frames.firstIndex { $0.maxY >= mid } ?? max(frames.count - 1, 0)
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        guard bounds.width > 0 else { return }
        if !fitted {
            fitted = true
            scroll.magnification = min(fit, 1.6)
            canvas.scroll(.zero)
        }
        update()
    }

    // MARK: Pages

    @objc private func update() {
        let visible = scroll.documentVisibleRect
        let keep = visible.insetBy(dx: 0, dy: -visible.height)
        var wanted: [Int] = []
        for (i, f) in frames.enumerated() {
            if f.maxY < keep.minY { continue }
            if f.minY > keep.maxY { break }
            wanted.append(i)
        }
        for (i, view) in pages where !wanted.contains(i) {
            view.removeFromSuperview()
            pages[i] = nil
        }
        var added = false
        for i in wanted where pages[i] == nil {
            let view = PageView(frame: frames[i])
            canvas.addSubview(view)
            pages[i] = view
            added = true
            loadText(i)
        }
        if added { refreshHighlights() }

        let scale = (window?.backingScaleFactor ?? 2) * scroll.magnification
        let mid = visible.midY
        // Render the pages closest to the centre first, two at a time.
        for i in wanted.sorted(by: { abs(frames[$0].midY - mid) < abs(frames[$1].midY - mid) }) {
            guard inflight < 2 else { break }
            guard let view = pages[i] else { continue }
            let target = min(4096, max(64, Int((frames[i].width * scale).rounded(.up))))
            guard Double(max(view.rendered, view.requested)) < Double(target) * 0.95 else { continue }
            view.requested = target
            inflight += 1
            let proxy = Renderer.shared.proxy { [weak self] in self?.inflight -= 1 }
            proxy.pdfPage(doc, page: i, pixelWidth: target) { [weak self] data, w, h, bytesPerRow in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.inflight -= 1
                    if let view = self.pages[i], let data, w >= view.rendered,
                       let image = makeImage(data, w, h, bytesPerRow) {
                        view.layer?.contents = image
                        view.rendered = w
                    }
                    self.update()
                }
            }
        }
        report()
    }

    private func report() {
        var parts: [String] = []
        if let notice { parts.append(notice) }
        parts.append("Page \(grouped(currentPage + 1)) of \(grouped(frames.count))")
        parts.append("\(Int((scroll.magnification * 100).rounded()))%")
        status(parts.joined(separator: "  ·  "))
    }

    // MARK: Text

    private func loadText(_ i: Int, then: (() -> Void)? = nil) {
        if texts[i] != nil {
            then?()
            return
        }
        let first = textWaiters[i] == nil
        textWaiters[i, default: []].append(then ?? {})
        guard first else { return }
        fetchText(i) { [weak self] text in
            guard let self else { return }
            let waiters = self.textWaiters.removeValue(forKey: i) ?? []
            guard let text else { return }
            self.texts[i] = text
            if self.texts.count > 80 {
                let here = self.currentPage
                let pinned = [self.anchor?.page, self.head?.page]
                let far = self.texts.keys.filter { !pinned.contains($0) }.sorted { abs($0 - here) > abs($1 - here) }
                far.prefix(30).forEach { self.texts[$0] = nil }
            }
            self.refreshHighlights()
            waiters.forEach { $0() }
        }
    }

    private func fetchText(_ i: Int, _ done: @escaping (PageText?) -> Void) {
        let proxy = Renderer.shared.proxy { done(nil) }
        proxy.pdfText(doc, page: i) { string, data in
            var result: PageText?
            if let string, let data {
                let ns = string as NSString
                var f = [Float](repeating: 0, count: data.count / 4)
                _ = f.withUnsafeMutableBytes { data.copyBytes(to: $0) }
                // Geometry must cover every character, or the page is treated as having no text.
                if f.count >= ns.length * 4 {
                    let rects = (0..<ns.length).map {
                        CGRect(x: CGFloat(f[$0 * 4]), y: CGFloat(f[$0 * 4 + 1]),
                               width: CGFloat(f[$0 * 4 + 2]), height: CGFloat(f[$0 * 4 + 3]))
                    }
                    result = PageText(string: ns, rects: rects)
                }
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    private var selection: (Pos, Pos)? {
        guard let a = anchor, let h = head, a != h else { return nil }
        return a < h ? (a, h) : (h, a)
    }

    /// The character nearest a point in canvas coordinates.
    private func position(at p: NSPoint) -> Pos? {
        guard !frames.isEmpty else { return nil }
        let page = frames.firstIndex { p.y <= $0.maxY + Self.gap / 2 } ?? frames.count - 1
        guard let text = texts[page] else { return nil }
        let x = p.x - frames[page].minX, y = p.y - frames[page].minY
        var best = -1
        var bestCost = CGFloat.greatestFiniteMagnitude
        for (k, r) in text.rects.enumerated() where r.width > 0 && r.height > 0 {
            let dx = max(r.minX - x, 0, x - r.maxX), dy = max(r.minY - y, 0, y - r.maxY)
            let cost = dx + dy * 4
            if cost < bestCost {
                bestCost = cost
                best = k
            }
        }
        guard best >= 0 else { return nil }
        return Pos(page: page, index: x > text.rects[best].midX ? best + 1 : best)
    }

    // Test support
    func testHasText(_ page: Int) -> Bool { texts[page] != nil }

    /// Window coordinates of the middle of a character, for synthesised mouse events.
    func testWindowPoint(page: Int, index: Int) -> NSPoint? {
        guard let r = texts[page]?.rects[safe: index] else { return nil }
        return canvas.convert(NSPoint(x: frames[page].minX + r.midX - 0.5, y: frames[page].minY + r.midY), to: nil)
    }

    func mouse(_ event: NSEvent, down: Bool) {
        let pos = position(at: canvas.convert(event.locationInWindow, from: nil))
        if down {
            window?.makeFirstResponder(self)
            if let pos, event.clickCount == 2, let text = texts[pos.page] {
                // Double-click selects the word under the pointer.
                let letters = CharacterSet.alphanumerics
                func isWord(_ k: Int) -> Bool {
                    k >= 0 && k < text.string.length && UnicodeScalar(text.string.character(at: k)).map(letters.contains) ?? true
                }
                var lo = min(pos.index, text.string.length - 1), hi = lo
                if isWord(lo) {
                    while isWord(lo - 1) { lo -= 1 }
                    while isWord(hi) { hi += 1 }
                    anchor = Pos(page: pos.page, index: lo)
                    head = Pos(page: pos.page, index: hi)
                }
            } else if event.modifierFlags.contains(.shift), anchor != nil, let pos {
                head = pos
            } else {
                anchor = pos
                head = pos
            }
        } else if let pos, anchor != nil {
            head = pos
            canvas.autoscroll(with: event)
        }
        refreshHighlights()
    }

    private func refreshHighlights() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let sel = selection
        for (i, view) in pages {
            let path = CGMutablePath()
            if let (a, b) = sel, i >= a.page, i <= b.page, let text = texts[i] {
                let length = text.rects.count
                let lo = i == a.page ? min(a.index, length) : 0
                let hi = i == b.page ? min(b.index, length) : length
                let height = frames[i].height
                var run: CGRect?
                func flush() {
                    guard let r = run else { return }
                    path.addRect(CGRect(x: r.minX, y: height - r.maxY - 1, width: r.width, height: r.height + 2))
                }
                if lo < hi {
                    for k in lo..<hi {
                        let r = text.rects[k]
                        guard r.width > 0, r.height > 0 else { continue }
                        // Characters on one line merge into a single band.
                        if let cur = run, abs(cur.midY - r.midY) < cur.height * 0.5, r.minX >= cur.minX - 1 {
                            run = cur.union(r)
                        } else {
                            flush()
                            run = r
                        }
                    }
                }
                flush()
            }
            view.highlight.path = path
        }
        CATransaction.commit()
    }

    @objc override func selectAll(_ sender: Any?) {
        guard !frames.isEmpty else { return }
        anchor = Pos(page: 0, index: 0)
        head = Pos(page: frames.count - 1, index: Int.max / 2)
        refreshHighlights()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? selection != nil : true
    }

    @objc func copy(_ sender: Any?) {
        guard let (a, b) = selection else { return }
        var out = ""
        func step(_ page: Int) {
            let take: (PageText?) -> Void = { [weak self] text in
                guard self != nil else { return }
                if let s = text?.string {
                    let lo = page == a.page ? min(a.index, s.length) : 0
                    let hi = page == b.page ? min(b.index, s.length) : s.length
                    out += s.substring(with: NSRange(location: lo, length: max(0, hi - lo)))
                }
                if page < b.page {
                    out += "\n"
                    step(page + 1)
                } else {
                    clipboard.clearContents()
                    clipboard.setString(out, forType: .string)
                }
            }
            if let cached = texts[page] { take(cached) } else { fetchText(page, take) }
        }
        step(a.page)
    }

    // MARK: Find

    func find(_ query: String, backwards: Bool) {
        guard !query.isEmpty else { return }
        if query != lastQuery {
            lastQuery = query
            lastMatch = nil
        }
        let start = lastMatch.map { backwards ? $0 : Pos(page: $0.page, index: $0.index + 1) }
            ?? Pos(page: currentPage, index: backwards ? Int.max / 2 : 0)
        search(query, from: start, backwards: backwards, wrapped: false)
    }

    private func search(_ query: String, from: Pos, backwards: Bool, wrapped: Bool) {
        Renderer.shared.proxy.pdfFind(doc, query: query, page: from.page, index: from.index, backwards: backwards) { [weak self] page, index, length in
            DispatchQueue.main.async {
                guard let self, query == self.lastQuery else { return }
                guard page >= 0, page < self.frames.count else {
                    if !wrapped {
                        let restart = backwards ? Pos(page: self.frames.count - 1, index: Int.max / 2) : Pos(page: 0, index: 0)
                        return self.search(query, from: restart, backwards: backwards, wrapped: true)
                    }
                    NSSound.beep()
                    self.notice = "No matches for “\(query)”"
                    return self.report()
                }
                self.notice = wrapped ? "Search wrapped" : nil
                let match = Pos(page: page, index: index)
                self.lastMatch = match
                self.anchor = match
                self.head = Pos(page: page, index: index + length)
                self.loadText(page) { [weak self] in
                    guard let self else { return }
                    // A search can finish before the first layout pass, which would undo the scroll.
                    self.layoutSubtreeIfNeeded()
                    let visible = self.scroll.documentVisibleRect
                    var target = self.frames[page].minY
                    if let r = self.texts[page]?.rects[safe: index] { target += r.midY - visible.height / 2 }
                    let y = min(max(0, target), max(0, self.canvas.frame.height - visible.height))
                    self.canvas.scroll(NSPoint(x: visible.minX, y: y))
                    self.refreshHighlights()
                    self.report()
                }
            }
        }
    }

    // MARK: Zoom and keys

    private func zoom(to m: CGFloat) {
        let visible = scroll.documentVisibleRect
        let clamped = min(max(m, scroll.minMagnification), scroll.maxMagnification)
        scroll.setMagnification(clamped, centeredAt: NSPoint(x: visible.midX, y: visible.midY))
        update()
    }

    @objc func zoomIn(_ sender: Any?) { zoom(to: scroll.magnification * 1.25) }
    @objc func zoomOut(_ sender: Any?) { zoom(to: scroll.magnification / 1.25) }
    @objc func zoomActual(_ sender: Any?) { zoom(to: 1) }
    @objc func zoomFit(_ sender: Any?) { zoom(to: fit) }

    override func keyDown(with event: NSEvent) {
        let visible = scroll.documentVisibleRect
        var y = visible.minY
        switch event.keyCode {
        case 125: y += 60
        case 126: y -= 60
        case 121: y += visible.height * 0.9
        case 116: y -= visible.height * 0.9
        case 49: y += visible.height * 0.9 * (event.modifierFlags.contains(.shift) ? -1 : 1)
        case 115: y = 0
        case 119: y = canvas.frame.height
        default: return super.keyDown(with: event)
        }
        y = min(max(0, y), max(0, canvas.frame.height - visible.height))
        canvas.scroll(NSPoint(x: visible.minX, y: y))
    }
}
