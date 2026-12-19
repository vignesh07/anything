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

func makeScrollView(document: NSView) -> NSScrollView {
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
/// Develops camera RAW files for the viewer, one at a time for the whole app. Developing a file
/// holds about two gigabytes in the process that does it, whatever size is asked for, and for a
/// few seconds after: several at once, or one for every photo passed over, is how a folder of
/// RAW files once ran a 24 GB machine out of memory. So one runs at a time, in one process, and
/// of those waiting only the latest is kept: a photo already stepped past is not developed.
final class RawDeveloper {
    static let shared = RawDeveloper()
    /// `done` is given the picture, or nil and whether that was for being passed over (true) or for failing (false).
    private typealias Job = (url: URL, edge: Int, wanted: () -> Bool, done: (IOSurface?, Bool) -> Void)
    private var running = false
    private var waiting: Job?
    /// Test support: how many were developed, and the most that ever ran together.
    private(set) var testDeveloped = 0
    private(set) var testDropped = 0
    var testInstead: ((URL, Int, @escaping (IOSurface?) -> Void) -> Void)?

    /// Main thread. `wanted` is asked again when the job's turn comes; `done` is always called, with nil if it was not developed.
    func ask(_ url: URL, edge: Int, wanted: @escaping () -> Bool, done: @escaping (IOSurface?, Bool) -> Void) {
        if let passed = waiting {
            testDropped += 1
            passed.done(nil, true)
        }
        waiting = (url, edge, wanted, done)
        pump()
    }

    private func pump() {
        guard !running, let job = waiting else { return }
        waiting = nil
        guard job.wanted() else {
            testDropped += 1
            job.done(nil, true)
            return pump()
        }
        running = true
        let finish: (IOSurface?) -> Void = { [weak self] surface in
            DispatchQueue.main.async {
                self?.running = false
                if surface != nil { self?.testDeveloped += 1 }
                job.done(surface, false)
                self?.pump()
            }
        }
        if let testInstead { return testInstead(job.url, job.edge, finish) }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let handle = try? FileHandle(forReadingFrom: job.url) else { return finish(nil) }
            Renderer.shared.develop(handle, maxPixel: job.edge) { surface, _, _ in finish(surface) }
        }
    }
}

final class ImageContentView: NSView {
    /// Zero while the photo is being shown from a picture already in hand and its file has not
    /// been opened yet. Stepping through photos shows each from memory and opens only the one
    /// the user stops on.
    private var doc: Int
    private var pixels: CGSize
    /// Counts the photos this view has shown, so that an answer about an earlier one is not used for this one.
    private var turn = 0
    /// Called when something is wanted that only the opened document can give.
    var onNeedDocument: (() -> Void)?
    /// The file, when it is camera RAW and has a place on disk. What is shown of it first is the
    /// camera's stored preview; where that is too small for the window, the file is developed.
    private var rawFile: URL?
    private var developAsked = 0
    /// The size of the stored preview, once a request for more than it came back with only it.
    private var previewEnds = 0
    /// Whether what is on screen is the whole of the stored preview, from either source.
    private var previewIsAllThereIs: Bool {
        if previewEnds > 0, loaded >= previewEnds { return true }
        guard let photo, askedTier > 0, shownEdge > 0, case .image(let made) = ThumbnailLoader.shared.state(.init(file: photo, tier: askedTier)), made.sharp else { return false }
        return shownEdge * 100 < min(askedTier, Int(max(pixels.width, pixels.height))) * 97
    }
    private var developFailed = false
    private(set) var testDeveloped = false
    private let status: (String) -> Void
    private let canvas = NSView()
    private let scroll: NSScrollView
    private var loaded = 0
    private var requested = 0
    private var fitted = false
    private static let maxDecode = 8192

    /// The photo as its folder listed it, and the photos likely to be stepped to next, nearest
    /// first. With these the picture comes from the thumbnail renderers, which may already hold
    /// it: the one showing appears at once, and those beside it are made before they are asked for.
    private var photo: ThumbnailLoader.File?
    private var neighbours: [ThumbnailLoader.File]
    /// Called with -1 or 1 to show the photo before or after this one.
    var onStep: ((Int) -> Void)?
    /// The longest edge of the loader's picture on show, and the size it was asked for at.
    private var shownEdge = 0
    private var askedTier = 0
    /// Set if the thumbnail renderers have not produced the picture in good time.
    private var loaderLate = false
    private var lateCheck: DispatchWorkItem?

    /// The panel of facts about the picture, shown or not by a preference that every photo follows.
    private let facts = PhotoInfoView()
    private var fileBytes: Int64
    static var showsInfo: Bool {
        get { UserDefaults.standard.bool(forKey: "ShowPhotoInfo") }
        set { UserDefaults.standard.set(newValue, forKey: "ShowPhotoInfo") }
    }

    init(doc: Int, width: Int, height: Int, bytes: Int64 = 0, photo: ThumbnailLoader.File? = nil, neighbours: [ThumbnailLoader.File] = [],
         status: @escaping (String) -> Void) {
        self.doc = doc
        fileBytes = bytes
        self.status = status
        self.photo = photo
        self.neighbours = neighbours
        pixels = CGSize(width: width, height: height)
        canvas.frame = NSRect(origin: .zero, size: pixels)
        canvas.wantsLayer = true
        canvas.layerContentsRedrawPolicy = .never
        scroll = makeScrollView(document: canvas)
        super.init(frame: .zero)
        addSubview(scroll)
        addSubview(facts)
        facts.isHidden = !Self.showsInfo
        NotificationCenter.default.addObserver(
            self, selector: #selector(viewChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        if Self.showsInfo { loadFacts() }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        describe()
    }

    /// What the picture is, for someone who cannot see it: there is nothing to read in it but its size.
    private func describe() {
        setAccessibilityLabel("Picture, \(Int(pixels.width)) by \(Int(pixels.height)) pixels" + (rawFile == nil ? "" : ", camera RAW"))
    }

    /// Asked for once, and only when the panel is to be seen. The picture never waits for it.
    private var factsAsked = false
    private func loadFacts() {
        guard !factsAsked else { return }
        // The facts are in the file, which has to be opened for them.
        guard doc != 0 else { onNeedDocument?(); return }
        factsAsked = true
        let width = Int(pixels.width), height = Int(pixels.height), bytes = fileBytes, asked = turn
        Renderer.shared.proxy.photoInfo(doc) { [weak self] data in
            let info = data.flatMap { try? JSONDecoder().decode(PhotoInfo.self, from: $0) } ?? PhotoInfo()
            let rows = PhotoFacts.rows(info, width: width, height: height, bytes: bytes)
            DispatchQueue.main.async {
                guard let self, self.turn == asked else { return }
                self.facts.pending = false
                self.facts.rows = rows
            }
        }
    }

    /// Puts a point of the picture, in its own pixels, at the middle of what is visible, as nearly
    /// as the picture's edges allow.
    private func centre(on point: NSPoint) {
        let clip = scroll.contentView
        let seen = clip.bounds.size
        let origin = NSPoint(x: min(max(0, point.x - seen.width / 2), max(0, pixels.width - seen.width)),
                             y: min(max(0, point.y - seen.height / 2), max(0, pixels.height - seen.height)))
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
    }

    func isShowing(_ file: ThumbnailLoader.File) -> Bool { photo == file }

    /// Turns to another photo at once, from the picture of it already in hand. Its file is not
    /// opened: `attach` gives this view the document when the controller has opened it.
    func turn(to file: ThumbnailLoader.File, neighbours around: [ThumbnailLoader.File], width: Int, height: Int, bytes: Int64) {
        // Zoomed in, the next photo is shown at the same zoom and the same place in the frame:
        // how one checks focus across a burst. At fit, it is fitted like any other.
        let visible = scroll.documentVisibleRect
        let held: (zoom: CGFloat, x: CGFloat, y: CGFloat)? = abs(scroll.magnification - min(fit, 1)) > 0.001 && pixels.width > 0 && pixels.height > 0
            ? (scroll.magnification, visible.midX / pixels.width, visible.midY / pixels.height) : nil
        defer {
            if let held {
                let zoom = min(max(held.zoom, scroll.minMagnification), scroll.maxMagnification)
                scroll.magnification = zoom
                centre(on: NSPoint(x: held.x * pixels.width, y: held.y * pixels.height))
                viewChanged()
            }
        }
        turn += 1
        doc = 0
        photo = file
        neighbours = around
        fileBytes = bytes
        pixels = CGSize(width: max(1, width), height: max(1, height))
        loaded = 0
        requested = 0
        shownEdge = 0
        askedTier = 0
        loaderLate = false
        lateCheck?.cancel()
        fitted = false
        rawFile = nil
        previewEnds = 0
        developAsked = 0
        developFailed = false
        testDeveloped = false
        factsAsked = false
        facts.pending = true
        facts.rows = []
        testShown = nil
        testFirstAt = nil
        testSharpAt = nil
        canvas.frame = NSRect(origin: .zero, size: pixels)
        describe()
        needsLayout = true
        // Laid out now, which puts the picture up now: the old photo is replaced within this turn of the run loop.
        layoutSubtreeIfNeeded()
    }

    /// The photo's file has been opened. What only the document can give is asked for now.
    func attach(doc id: Int, width: Int, height: Int, bytes: Int64, raw: URL? = nil) {
        doc = id
        rawFile = raw
        fileBytes = bytes
        let stated = CGSize(width: max(1, width), height: max(1, height))
        if stated != pixels {
            // The picture in hand was a preview that did not know the photo's real size.
            pixels = stated
            canvas.frame = NSRect(origin: .zero, size: pixels)
            fitted = false
            askedTier = 0
            needsLayout = true
        }
        if !facts.isHidden { loadFacts() }
        viewChanged()
    }

    /// For a view made with its document already open.
    func setRaw(_ url: URL?) { rawFile = url }

    var testHasDocument: Bool { doc != 0 }
    var testZoom: (magnification: CGFloat, x: CGFloat, y: CGFloat) {
        let visible = scroll.documentVisibleRect
        return (scroll.magnification, visible.midX / max(pixels.width, 1), visible.midY / max(pixels.height, 1))
    }
    func testZoom(to magnification: CGFloat, x: CGFloat, y: CGFloat) {
        scroll.magnification = magnification
        centre(on: NSPoint(x: x * pixels.width, y: y * pixels.height))
        viewChanged()
    }

    func setInfoShown(_ shown: Bool) {
        facts.isHidden = !shown
        if shown { loadFacts() }
        needsLayout = true
    }

    var testFacts: [PhotoFacts.Row] { facts.rows }
    var testInfoShown: Bool { !facts.isHidden }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    deinit {
        lateCheck?.cancel()
        ThumbnailLoader.shared.forget(self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { ThumbnailLoader.shared.forget(self) }
    }

    // MARK: Pictures from the thumbnail renderers

    /// The size that fills this view, as one of the few sizes pictures are made at.
    private var tier: Int {
        let longest = max(pixels.width, pixels.height)
        let needed = Int(longest * min(fit, 1) * (window?.backingScaleFactor ?? 2))
        let sizes = [ThumbnailLoader.tiers[ThumbnailLoader.tiers.count - 1]] + ThumbnailLoader.viewerTiers
        return sizes.first { $0 >= needed } ?? sizes[sizes.count - 1]
    }

    /// Whether the thumbnail renderers are expected to supply the picture at this size.
    private var loaderServes: Bool {
        guard let photo, !loaderLate, !ThumbnailLoader.shared.isPaused else { return false }
        if case .failed = ThumbnailLoader.shared.state(.init(file: photo, tier: tier)) { return false }
        return true
    }

    private func askLoader() {
        guard let photo, window != nil, bounds.width > 0, bounds.height > 0, tier != askedTier else { return }
        askedTier = tier
        let key = ThumbnailLoader.Key(file: photo, tier: tier)
        let ahead = neighbours.map { ThumbnailLoader.Key(file: $0, tier: tier) }
        ThumbnailLoader.shared.keepLarge(Set(ahead + [key]), for: self)
        ThumbnailLoader.shared.want(self, visible: [key], ahead: ahead, resting: true, decodeAhead: ahead.count) { [weak self] in
            self?.showFromLoader()
        }
        showFromLoader()
        // A picture the thumbnail renderers cannot make, or are slow to, is asked of the document instead.
        lateCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.shownEdge < self.askedTier * 9 / 10, self.shownEdge < Int(max(self.pixels.width, self.pixels.height)) else { return }
            self.loaderLate = true
            self.viewChanged()
        }
        lateCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: check)
    }

    /// Shows the best picture the loader holds: the one asked for, or until it comes whatever the
    /// grid already had, so that a photo opened from the grid is never a blank frame.
    private func showFromLoader() {
        guard let photo else { return }
        let key = ThumbnailLoader.Key(file: photo, tier: askedTier)
        func edge(_ t: ThumbnailLoader.Thumbnail) -> Int { max(t.surface.width, t.surface.height) }
        var best: ThumbnailLoader.Thumbnail?
        if case .image(let made) = ThumbnailLoader.shared.state(key) { best = made }
        if best?.sharp != true, let other = ThumbnailLoader.shared.standIn(for: key), edge(other) > best.map(edge) ?? 0 { best = other }
        guard let best, edge(best) > max(shownEdge, loaded) else { return }
        shownEdge = edge(best)
        canvas.layer?.contentsGravity = .resize
        canvas.layer?.contents = best.surface
        testShown = (shownEdge, best.sharp)
        if testFirstAt == nil { testFirstAt = CACurrentMediaTime() }
        if best.sharp, shownEdge >= min(askedTier, Int(max(pixels.width, pixels.height))) * 9 / 10, testSharpAt == nil { testSharpAt = CACurrentMediaTime() }
        viewChanged()
    }

    /// Test support: the longest edge of the loader's picture on show, and whether it is the sharp one.
    private(set) var testShown: (edge: Int, sharp: Bool)?
    var testLoaded: Int { loaded }
    /// When a picture was first put up, and when the one that fills the window was.
    private(set) var testFirstAt: Double?
    private(set) var testSharpAt: Double?

    override func keyDown(with event: NSEvent) {
        guard let onStep, !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 123: onStep(-1)
        case 124: onStep(1)
        case 49: onStep(event.modifierFlags.contains(.shift) ? -1 : 1)
        default: super.keyDown(with: event)
        }
    }

    /// The part of the view the picture has to itself.
    private var stage: NSRect {
        facts.isHidden || bounds.width < PhotoInfoView.width * 2 ? bounds
            : NSRect(x: 0, y: 0, width: bounds.width - PhotoInfoView.width, height: bounds.height)
    }

    private var fit: CGFloat {
        guard stage.width > 0, stage.height > 0 else { return 1 }
        return min(stage.width / pixels.width, stage.height / pixels.height)
    }

    override func layout() {
        super.layout()
        scroll.frame = stage
        facts.frame = NSRect(x: stage.maxX, y: 0, width: bounds.width - stage.maxX, height: bounds.height)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let wasFit = abs(scroll.magnification - scroll.minMagnification) < 0.0001
        scroll.minMagnification = min(fit, 1)
        scroll.maxMagnification = max(64, fit * 4)
        if !fitted || wasFit {
            fitted = true
            scroll.magnification = min(fit, 1)
        }
        askLoader()
        viewChanged()
    }

    @objc private func viewChanged() {
        let m = scroll.magnification
        canvas.layer?.magnificationFilter = m >= 4 ? .nearest : .linear
        let source = rawFile == nil ? "" : testDeveloped ? "  ·  developed from RAW" : "  ·  camera’s preview"
        status("\(Int(pixels.width)) × \(Int(pixels.height))  ·  \(Int((m * 100).rounded()))%\(source)")

        let longest = max(pixels.width, pixels.height)
        let cap = min(Int(longest), Self.maxDecode)
        let needed = min(cap, Int(longest * m * (window?.backingScaleFactor ?? 2)))
        if let rawFile, doc != 0, previewIsAllThereIs {
            // The stored preview is up at its full size, which is all there is to ask of the
            // document or the thumbnail renderers; anything sharper has to be developed. A
            // preview that was only asked for small is asked for larger first, further down.
            let have = max(loaded, shownEdge)
            guard have * 100 < min(needed, Int(longest)) * 97, needed > developAsked, !developFailed else { return }
            let target = min(cap, max(needed * 3 / 2, 512)), asked = turn
            developAsked = target
            RawDeveloper.shared.ask(rawFile, edge: target, wanted: { [weak self] in self?.turn == asked && self?.window != nil }) { [weak self] surface, passedOver in
                guard let self, self.turn == asked else { return }
                guard let surface else {
                    // Passed over for a later request, or could not be developed: the preview stays.
                    // A file that could not be developed is not tried again each time the view moves.
                    if passedOver { self.developAsked = 0 } else { self.developFailed = true }
                    return
                }
                let edge = max(surface.width, surface.height)
                guard edge > max(self.loaded, self.shownEdge) else { return }
                self.loaded = edge
                self.testDeveloped = true
                self.canvas.layer?.contentsGravity = .resize
                self.canvas.layer?.contents = surface
                self.viewChanged()
            }
            return
        }
        guard needed > max(loaded, requested) else { return }
        // At the size that fills the window the thumbnail renderers supply the picture; the
        // document is only asked when zooming in needs more than they were asked for.
        if loaderServes, needed <= max(tier, shownEdge) { return }
        // Overshoot so a small further zoom does not trigger another decode.
        let target = min(cap, max(needed * 3 / 2, 512))
        guard doc != 0 else { onNeedDocument?(); return }
        requested = target
        let asked = turn
        Renderer.shared.proxy.image(doc, maxPixel: target) { [weak self] data, w, h, bytesPerRow in
            DispatchQueue.main.async {
                guard let self, self.turn == asked, let data, let image = makeImage(data, w, h, bytesPerRow) else { return }
                // Smaller than was asked for, and smaller than the picture: that is as large as the stored preview gets.
                if max(w, h) * 100 < min(target, Int(max(self.pixels.width, self.pixels.height))) * 97 { self.previewEnds = max(w, h) }
                guard max(w, h) >= max(self.loaded, self.shownEdge) else { return }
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

// MARK: - Archive

/// Lists what is inside a ZIP-based file without extracting anything.
final class ArchiveContentView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private var entries: [ArchiveEntry] = []
    /// Called with a member's name when it is double-clicked or opened with Return.
    var onOpen: ((String) -> Void)?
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
        table.target = self
        table.doubleAction = #selector(openSelected)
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
                status("\(grouped(files.count)) \(files.count == 1 ? "file" : "files")  ·  \(byteString(total)) uncompressed  ·  Double-click to look inside")
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = bounds
    }

    @objc private func openSelected() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0, row < entries.count, !entries[row].isDirectory else { return }
        onOpen?(entries[row].name)
    }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { window?.makeFirstResponder(table) ?? false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { openSelected() } else { super.keyDown(with: event) }
    }

    var testNames: [String] { entries.map(\.name) }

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
