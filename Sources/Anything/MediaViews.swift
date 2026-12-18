import AppKit
import Shared

/// Keeps content centred when it is smaller than the viewport.
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposed)
        guard let doc = documentView else { return r }
        if r.width > doc.frame.width { r.origin.x = (doc.frame.width - r.width) / 2 }
        if r.height > doc.frame.height { r.origin.y = (doc.frame.height - r.height) / 2 }
        return r
    }
}

private func makeScrollView(document: NSView) -> NSScrollView {
    let scroll = NSScrollView()
    let clip = CenteringClipView()
    clip.drawsBackground = false
    scroll.contentView = clip
    scroll.documentView = document
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    scroll.allowsMagnification = true
    scroll.autoresizingMask = [.width, .height]
    clip.postsBoundsChangedNotifications = true
    return scroll
}

// MARK: - Image

/// Shows pixels decoded by the renderer. Starts with a screen-sized decode so
/// even huge images appear at once, then asks for more detail as you zoom in.
final class ImageContentView: NSView {
    private let doc: Int
    private let pixels: CGSize
    private let status: (String) -> Void
    private let canvas = NSView()
    private let scroll: NSScrollView
    private var loaded = 0
    private var requested = 0
    private var fitted = false
    private static let maxDecode = 8192

    init(doc: Int, width: Int, height: Int, status: @escaping (String) -> Void) {
        self.doc = doc
        self.status = status
        pixels = CGSize(width: width, height: height)
        canvas.frame = NSRect(origin: .zero, size: pixels)
        canvas.wantsLayer = true
        canvas.layerContentsRedrawPolicy = .never
        scroll = makeScrollView(document: canvas)
        super.init(frame: .zero)
        addSubview(scroll)
        NotificationCenter.default.addObserver(
            self, selector: #selector(viewChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    private var fit: CGFloat {
        guard bounds.width > 0, bounds.height > 0 else { return 1 }
        return min(bounds.width / pixels.width, bounds.height / pixels.height)
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let wasFit = abs(scroll.magnification - scroll.minMagnification) < 0.0001
        scroll.minMagnification = min(fit, 1)
        scroll.maxMagnification = max(64, fit * 4)
        if !fitted || wasFit {
            fitted = true
            scroll.magnification = min(fit, 1)
        }
        viewChanged()
    }

    @objc private func viewChanged() {
        let m = scroll.magnification
        canvas.layer?.magnificationFilter = m >= 4 ? .nearest : .linear
        status("\(Int(pixels.width)) × \(Int(pixels.height))  ·  \(Int((m * 100).rounded()))%")

        let longest = max(pixels.width, pixels.height)
        let cap = min(Int(longest), Self.maxDecode)
        let needed = min(cap, Int(longest * m * (window?.backingScaleFactor ?? 2)))
        guard needed > max(loaded, requested) else { return }
        // Overshoot so a small further zoom does not trigger another decode.
        let target = min(cap, max(needed * 3 / 2, 512))
        requested = target
        Renderer.shared.proxy.image(doc, maxPixel: target) { [weak self] data, w, h, bytesPerRow in
            DispatchQueue.main.async {
                guard let self, let data, let image = makeImage(data, w, h, bytesPerRow) else { return }
                guard max(w, h) >= self.loaded else { return }
                self.loaded = max(w, h)
                self.canvas.layer?.contentsGravity = .resize
                self.canvas.layer?.contents = image
                self.viewChanged()
            }
        }
    }

    private func zoom(to m: CGFloat) {
        let visible = scroll.documentVisibleRect
        let clamped = min(max(m, scroll.minMagnification), scroll.maxMagnification)
        scroll.setMagnification(clamped, centeredAt: NSPoint(x: visible.midX, y: visible.midY))
        viewChanged()
    }

    @objc func zoomIn(_ sender: Any?) { zoom(to: scroll.magnification * 1.5) }
    @objc func zoomOut(_ sender: Any?) { zoom(to: scroll.magnification / 1.5) }
    @objc func zoomActual(_ sender: Any?) { zoom(to: 1) }
    @objc func zoomFit(_ sender: Any?) { zoom(to: min(fit, 1)) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard event.clickCount == 2 else { return }
        let atFit = abs(scroll.magnification - min(fit, 1)) < 0.001
        zoom(to: atFit ? max(1, fit) : min(fit, 1))
    }
}

// MARK: - PDF

/// Pages are rasterised in the renderer at exactly the resolution on screen and
/// re-rendered when you zoom. Only pages near the viewport hold any memory.
final class PDFContentView: NSView {
    private final class PageView: NSView {
        var rendered = 0
        var requested = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            layer?.backgroundColor = NSColor.white.cgColor
            layer?.contentsGravity = .resize
            layer?.borderWidth = 0.5
            layer?.borderColor = NSColor.black.withAlphaComponent(0.15).cgColor
            shadow = {
                let s = NSShadow()
                s.shadowColor = NSColor.black.withAlphaComponent(0.18)
                s.shadowBlurRadius = 8
                s.shadowOffset = NSSize(width: 0, height: -2)
                return s
            }()
        }

        required init?(coder: NSCoder) { fatalError() }
    }

    private final class Canvas: NSView {
        override var isFlipped: Bool { true }
    }

    private let doc: Int
    private let status: (String) -> Void
    private let canvas = Canvas()
    private let scroll: NSScrollView
    private var frames: [CGRect] = []
    private var pages: [Int: PageView] = [:]
    private var inflight = 0
    private var fitted = false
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
        NotificationCenter.default.addObserver(
            self, selector: #selector(update), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    private var fit: CGFloat { bounds.width > 0 ? bounds.width / canvas.frame.width : 1 }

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
        for i in wanted where pages[i] == nil {
            let view = PageView(frame: frames[i])
            canvas.addSubview(view)
            pages[i] = view
        }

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

        let current = frames.firstIndex { $0.maxY >= mid } ?? max(frames.count - 1, 0)
        status("Page \(grouped(current + 1)) of \(grouped(frames.count))  ·  \(Int((scroll.magnification * 100).rounded()))%")
    }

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

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }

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

// MARK: - Archive

/// Lists what is inside a ZIP-based file without extracting anything.
final class ArchiveContentView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private var entries: [ArchiveEntry] = []
    private let table = NSTableView()
    private let scroll = NSScrollView()

    init(doc: Int, status: @escaping (String) -> Void) {
        super.init(frame: .zero)
        let columns: [(String, String, CGFloat)] = [
            ("name", "Name", 460), ("size", "Size", 100), ("packed", "Compressed", 100), ("modified", "Modified", 150),
        ]
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 60
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.style = .inset
        table.rowHeight = 24
        table.allowsMultipleSelection = true
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
        status("Reading archive…")
        Renderer.shared.proxy.archive(doc) { [weak self] data in
            let list = data.flatMap { try? JSONDecoder().decode([ArchiveEntry].self, from: $0) } ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                self.entries = list
                self.table.reloadData()
                let files = list.filter { !$0.isDirectory }
                let total = files.reduce(Int64(0)) { $0 + $1.size }
                status("\(grouped(files.count)) \(files.count == 1 ? "file" : "files")  ·  \(byteString(total)) uncompressed")
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = bounds
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, row < entries.count else { return nil }
        let id = column.identifier
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = id
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        let e = entries[row]
        let numeric = id.rawValue != "name"
        cell.textField?.font = numeric ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 13)
        cell.textField?.textColor = numeric || e.isDirectory ? .secondaryLabelColor : .labelColor
        switch id.rawValue {
        case "name": cell.textField?.stringValue = e.name
        case "size": cell.textField?.stringValue = e.isDirectory ? "—" : byteString(e.size)
        case "packed": cell.textField?.stringValue = e.isDirectory ? "—" : byteString(e.compressedSize)
        default: cell.textField?.stringValue = e.modified
        }
        return cell
    }
}
