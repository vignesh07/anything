import AppKit
import CoreText
import IOSurface

/// Holds the thumbnail layers. It takes no clicks, so they land on the grid beneath.
private final class TileHost: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A folder as a grid of pictures. It shows the same entries as the list, from the same
/// `FolderModel`: folders and other files as symbols, photos as thumbnails.
///
/// The app still parses nothing. It opens each photo that is on screen or about to be and hands
/// the descriptor to a thumbnail renderer; what comes back is a surface of pixels, which is put on
/// a layer as it is. Files kept in the cloud are never opened this way. Only the rows on screen
/// exist, so a folder of fifty thousand photos scrolls like one of fifty.
final class PhotoGridView: RowsView, NSMenuItemValidation, NSDraggingSource {
    /// The widths a tile can have, in points; zooming steps through them.
    static let sizes: [CGFloat] = [64, 96, 128, 160, 208, 256, 384, 512]
    private static let defaultSize: CGFloat = 160
    private static let margin: CGFloat = 10
    /// Space between a tile's edge and its picture.
    private static let inset: CGFloat = 6
    private static let nameFont = NSFont.systemFont(ofSize: 11)

    private struct Tile {
        let layer: CALayer
        let surface: IOSurface
        var size: CGSize
        /// Nothing better is coming: it was made for this size and is not a stand-in preview.
        var settled: Bool
    }

    private enum Glyph {
        case folder, file, cloud, warning
    }

    /// What decides which pictures are wanted. Asking again is skipped while none of it has changed.
    private struct Span: Equatable {
        var firstRow = -1, rows = 0, columns = 0, epoch = 0
        var forward = true, resting = false
    }

    private let model: FolderModel
    private let status: (String) -> Void
    private let loader = ThumbnailLoader.shared
    /// Set when this grid is part of a browser: opening an item shows it in the same window.
    var onOpen: ((URL) -> Void)?
    private var entries: [DirEntry] = []
    private let folder: String
    private var cell: CGFloat
    private var columns = 1
    /// The distance from one tile to the next. Tiles keep their size; spare width goes between them.
    private var pitch: CGFloat = PhotoGridView.defaultSize
    private var tier = 320
    private var scale: CGFloat = 2
    private var ready = false

    private let host = TileHost()
    private var shown: [Int: Tile] = [:]
    private var spare: [CALayer] = []
    /// Photos that will get no thumbnail, by index: true when the file is not a picture at all.
    private var failed: [Int: Bool] = [:]
    private var keys: [Int: ThumbnailLoader.Key] = [:]
    private var names: [Int: (line: CTLine, width: CGFloat)] = [:]
    private var glyphs: [Glyph: NSImage] = [:]
    /// A hairline round each picture, so a white one does not dissolve into a white window.
    private var edge = NSColor.separatorColor.cgColor
    private var epoch = 0
    private var asked = Span()
    private var lastTop = 0.0
    private var forward = true
    /// Still for a moment, or never moved: pictures are decoded only then, not while scrolling past.
    private var resting = true
    private var rest: DispatchWorkItem?
    /// Every photo on screen has its thumbnail, or never will.
    private var filled = false
    /// The status bar says thumbnails are loading: at first, and whenever the view comes to rest unfilled.
    private var awaiting = true
    private var lastStatus: String?
    private var notice: String?

    private var selected = IndexSet()
    /// Where a shift-click or shift-arrow extends from, and the item the arrow keys move from.
    private var anchor: Int?
    private var head: Int?
    private var pinch: CGFloat = 0
    private var restorePending = false
    private var empty: MessageView?

    init(model: FolderModel, status: @escaping (String) -> Void) {
        self.model = model
        self.status = status
        let path = model.url.path
        folder = path.hasSuffix("/") ? path : path + "/"
        // The size last chosen, or the nearest size there is to whatever the setting holds.
        let saved = CGFloat(UserDefaults.standard.double(forKey: "GridCellSize"))
        cell = saved > 0 ? Self.sizes.min { abs($0 - saved) < abs($1 - saved) } ?? Self.defaultSize : Self.defaultSize
        super.init(frame: .zero)
        host.wantsLayer = true
        host.autoresizingMask = [.width, .height]
        // Beneath the scroller, above what this view draws: selection and names are drawn so
        // that they show around the pictures, never through them.
        addSubview(host, positioned: .below, relativeTo: nil)
        rowHeightOverride = cell + nameHeight
        ready = true
        loader.resume()
        model.onChange = { [weak self] in self?.reload() }
        if model.isLoaded { reload() } else { status("Reading…") }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Geometry

    private var side: CGFloat { cell - Self.inset * 2 }
    /// Names need room: the smallest tiles go without.
    private var nameHeight: CGFloat { cell >= 96 ? 20 : 0 }
    private var fits: Double { Double(bounds.height / rowHeight) }

    /// The last row comes to rest a little above the bottom edge, not two rows above it.
    override var maxTop: Double { max(0, Double(rowCount) - fits + Double(Self.inset / rowHeight)) }
    override var wheelStep: CGFloat { 40 }

    private func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }

    /// The square a tile's picture fits in, for the tile in `column` of a row drawn at `y`.
    private func box(column: Int, y: CGFloat) -> NSRect {
        NSRect(x: snap(Self.margin + CGFloat(column) * pitch + (pitch - side) / 2), y: snap(y + Self.inset), width: side, height: side)
    }

    /// A picture's size inside its square: as large as fits, but never more than a point for each
    /// of its own pixels, so an icon is not blown up into a blur.
    private func fitted(_ thumbnail: ThumbnailLoader.Thumbnail) -> CGSize {
        let width = CGFloat(thumbnail.width), height = CGFloat(thumbnail.height)
        let ratio = min(side / width, side / height, 1)
        return CGSize(width: max(1, snap(width * ratio)), height: max(1, snap(height * ratio)))
    }

    private func frame(of size: CGSize, in box: NSRect) -> NSRect {
        NSRect(x: box.minX + snap((box.width - size.width) / 2), y: box.minY + snap((box.height - size.height) / 2),
               width: size.width, height: size.height)
    }

    /// Works out how many tiles fit across, keeping the same pictures at the top when that changes.
    private func arrange() {
        let usable = max(cell, bounds.width - Self.margin * 2)
        let across = max(1, Int(usable / cell))
        pitch = usable / CGFloat(across)
        let rows = (entries.count + across - 1) / across
        guard across != columns || rows != rowCount else { return }
        let topItem = floor(top) * Double(columns), within = top - floor(top)
        columns = across
        rowCount = rows
        scroll(toTop: floor(topItem / Double(columns)) + within)
    }

    override func layout() {
        host.frame = bounds
        arrange()
        super.layout()
        if restorePending, bounds.height > 0 {
            restorePending = false
            scroll(toTop: model.top / Double(columns))
        }
        if model.revealsSelection, bounds.height > 0 {
            model.revealsSelection = false
            // Put there, not scrolled to: nothing waits for it to come to rest.
            if let head {
                let row = Double(head / columns)
                if row < top { scroll(toTop: row) } else if row + 1 > top + fits { scroll(toTop: row + 1 - fits) }
            }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        retune()
    }

    /// Picks the thumbnail size for the tile size and the screen: the smallest that covers a
    /// tile's pixels. True if that changed anything.
    private func tune() -> Bool {
        let now = window?.backingScaleFactor ?? scale
        let pixels = Int((side * now).rounded())
        let wanted = ThumbnailLoader.tiers.first { $0 >= pixels } ?? ThumbnailLoader.tiers[ThumbnailLoader.tiers.count - 1]
        guard wanted != tier || now != scale else { return false }
        scale = now
        tier = wanted
        return true
    }

    private func retune() {
        guard tune() else { return }
        forgetTiles()
        scroll(toTop: top)
    }

    // MARK: Model

    private func reload() {
        let chosen = selectedNames, headName = head.flatMap { entries[safe: $0]?.name }
        entries = model.gridEntries
        forgetTiles()
        names.removeAll(keepingCapacity: true)
        select(named: chosen, head: headName)
        empty?.removeFromSuperview()
        empty = nil
        if entries.isEmpty {
            let query = model.query
            let message = query.isEmpty
                ? MessageView(symbol: "folder", title: "This folder is empty", detail: "Files put here will appear by themselves.")
                : MessageView(symbol: "magnifyingglass", title: "No matches", detail: "Nothing in this folder has “\(query)” in its name.")
            message.frame = bounds
            message.autoresizingMask = [.width, .height]
            addSubview(message)
            empty = message
        }
        arrange()
        scroll(toTop: top)
    }

    /// Everything known about the tiles is by index, so it goes when the indices change meaning.
    private func forgetTiles() {
        for tile in shown.values { retire(tile.layer) }
        shown.removeAll(keepingCapacity: true)
        failed.removeAll(keepingCapacity: true)
        keys.removeAll(keepingCapacity: true)
        epoch += 1
        awaiting = true
    }

    private func key(_ i: Int) -> ThumbnailLoader.Key {
        if let known = keys[i] { return known }
        let entry = entries[i]
        let made = ThumbnailLoader.Key(
            file: .init(path: folder + entry.name, size: entry.size, modified: entry.modified?.timeIntervalSinceReferenceDate ?? 0), tier: tier)
        if keys.count > 20_000 { keys.removeAll(keepingCapacity: true) }
        keys[i] = made
        return made
    }

    /// Whether a thumbnail is ever asked for. A photo by name, and on this Mac: a file kept in the
    /// cloud would be downloaded by being opened, and nobody asked for that.
    private func wantsThumbnail(_ entry: DirEntry) -> Bool { entry.isPhoto && !entry.isCloudOnly && !entry.isFolder }

    // MARK: Tiles

    private func retire(_ layer: CALayer) {
        layer.isHidden = true
        layer.contents = nil
        spare.append(layer)
    }

    private func attach(_ thumbnail: ThumbnailLoader.Thumbnail, to tile: Tile?, settled: Bool) -> Tile {
        // The same picture as before, perhaps now known to be the last word.
        if let tile, tile.surface === thumbnail.surface {
            return Tile(layer: tile.layer, surface: tile.surface, size: tile.size, settled: settled)
        }
        let layer = tile?.layer ?? spare.popLast() ?? {
            let made = CALayer()
            made.contentsGravity = .resize
            // Tiles are placed, never animated: a scroll must land where the finger put it.
            made.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
            made.borderWidth = 0.5
            host.layer?.addSublayer(made)
            return made
        }()
        let size = fitted(thumbnail)
        if testTimes.first == nil { testTimes.first = CACurrentMediaTime() - testBegan }
        layer.isHidden = false
        layer.borderColor = edge
        layer.contents = thumbnail.surface
        layer.bounds = CGRect(origin: .zero, size: size)
        return Tile(layer: layer, surface: thumbnail.surface, size: size, settled: settled)
    }

    /// Puts a layer over every photo on screen that has a picture, and takes away the layers of
    /// those that scrolled off. With `recheck` it also asks whether better pictures have arrived.
    /// True if a tile gained or lost its picture, which changes what is drawn beneath it.
    @discardableResult
    private func syncTiles(recheck: Bool) -> Bool {
        let first = Int(top) * columns
        let last = min(entries.count, first + (Int(ceil(bounds.height / rowHeight)) + 1) * columns)
        for i in shown.keys.filter({ $0 < first || $0 >= last }) {
            if let tile = shown.removeValue(forKey: i) { retire(tile.layer) }
        }
        let height = host.bounds.height
        var complete = true, redraw = false, sharp = true
        forEachVisibleRow { row, y in
            for column in 0..<columns {
                let i = row * columns + column
                guard i < entries.count else { break }
                guard wantsThumbnail(entries[i]) else { continue }
                var tile = shown[i]
                if tile == nil ? (failed[i] == nil || recheck) : (recheck && !tile!.settled) {
                    let had = tile != nil, hadFailed = failed[i]
                    switch loader.state(key(i)) {
                    case .image(let thumbnail):
                        tile = attach(thumbnail, to: tile, settled: thumbnail.sharp)
                        failed[i] = nil
                    case .failed(let notAnImage):
                        if let tile { retire(tile.layer) }
                        tile = nil
                        failed[i] = notAnImage
                    case .unknown:
                        failed[i] = nil
                        if tile == nil, let other = loader.standIn(for: key(i)) { tile = attach(other, to: nil, settled: false) }
                    }
                    shown[i] = tile
                    if had != (tile != nil) || hadFailed != failed[i] { redraw = true }
                }
                guard let tile else {
                    if failed[i] == nil { complete = false }
                    continue
                }
                if !tile.settled { sharp = false }
                let place = frame(of: tile.size, in: box(column: column, y: y))
                // The host is not flipped, so that pictures stand the right way up.
                tile.layer.position = CGPoint(x: place.midX, y: height - place.midY)
            }
        }
        filled = complete
        if complete {
            awaiting = false
            if testTimes.filled == nil { testTimes.filled = CACurrentMediaTime() - testBegan }
            if sharp, testTimes.sharp == nil { testTimes.sharp = CACurrentMediaTime() - testBegan }
        }
        return redraw
    }

    /// Tells the loader what this view wants now: what is on screen, then two screens in the
    /// direction of travel, then half a screen behind.
    private func ask() {
        guard window != nil, !entries.isEmpty else { return loader.forget(self) }
        let rows = Int(ceil(bounds.height / rowHeight)) + 1
        let now = Span(firstRow: Int(top), rows: rows, columns: columns, epoch: epoch, forward: forward, resting: resting)
        guard now != asked else { return }
        asked = now
        func keys(rows range: [Int]) -> [ThumbnailLoader.Key] {
            var found: [ThumbnailLoader.Key] = []
            for row in range where row >= 0 && row < rowCount {
                for i in (row * columns)..<min(entries.count, (row + 1) * columns) where wantsThumbnail(entries[i]) { found.append(key(i)) }
            }
            return found
        }
        let first = now.firstRow, after = Array((first + rows)..<(first + rows * 3)), before = Array(((first - rows * 2)..<first).reversed())
        let ahead = forward ? after + before.prefix(rows / 2) : before + after.prefix(rows / 2)
        loader.want(self, visible: keys(rows: Array(first..<(first + rows))), ahead: keys(rows: ahead), resting: resting) { [weak self] in
            self?.arrived()
        }
    }

    private func arrived() {
        if syncTiles(recheck: true) { needsDisplay = true }
        report()
    }

    /// The view moved: pictures are decoded only once it has been still for a moment.
    private func disturb() {
        testDisturbed += 1
        resting = false
        rest?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.resting = true
            if !self.filled { self.awaiting = true }
            self.ask()
            self.report()
        }
        rest = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    override func didScroll() {
        guard ready else { return }
        if top != lastTop {
            forward = top > lastTop
            lastTop = top
            // Only the user's scrolling is waited out. A position put back, or kept through a
            // change of tile size, is where the view means to stay.
            if isUserScroll { disturb() }
        }
        syncTiles(recheck: false)
        ask()
        report()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return loader.forget(self) }
        effectiveAppearance.performAsCurrentDrawingAppearance { edge = NSColor.separatorColor.cgColor }
        retune()
        asked = Span()
        ask()
    }

    // MARK: Position and selection kept in the model

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard superview != nil else { return }
        select(named: model.selectedNames, head: nil)
        restorePending = model.top > 0
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        // Leaving: note where the grid was, for whichever view shows this folder next.
        guard newSuperview == nil, superview != nil else { return }
        rest?.cancel()
        loader.forget(self)
        model.selectedNames = selectedNames
        if !restorePending { model.top = top * Double(columns) }
    }

    /// The files selected, in the order shown.
    var chosen: [String] { selected.filter { $0 < entries.count }.map { entries[$0].name } }

    private var selectedNames: Set<String> {
        Set(selected.filter { $0 < entries.count }.map { entries[$0].name })
    }

    private func select(named chosen: Set<String>, head headName: String?) {
        selected = chosen.isEmpty ? IndexSet() : IndexSet(entries.indices.filter { chosen.contains(entries[$0].name) })
        head = headName.flatMap { name in selected.first { entries[$0].name == name } } ?? selected.last
        // A shift-click after this extends from the far end of what is selected.
        anchor = head == selected.first ? selected.last : selected.first
        needsDisplay = true
    }

    // MARK: Drawing

    private func glyph(_ kind: Glyph) -> NSImage? {
        if let made = glyphs[kind] { return made }
        let source: NSImage?, tint: NSColor
        switch kind {
        case .folder: (source, tint) = (DirectoryScanner.folderIcon, .systemBlue)
        case .file: (source, tint) = (DirectoryScanner.fileIcon, .tertiaryLabelColor)
        case .cloud: (source, tint) = (DirectoryScanner.cloudIcon, .tertiaryLabelColor)
        case .warning: (source, tint) = (NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Could not be shown"), .tertiaryLabelColor)
        }
        let points = kind == .warning ? max(11, side * 0.2) : side * 0.46
        let made = source?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: points, weight: .light).applying(.init(paletteColors: [tint])))
        glyphs[kind] = made
        return made
    }

    private func name(_ i: Int) -> (line: CTLine, width: CGFloat) {
        if let laid = names[i] { return laid }
        // The colour comes from the context, so one laid-out line serves selected and not.
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.nameFont, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let whole = CTLineCreateWithAttributedString(NSAttributedString(string: entries[i].name, attributes: attributes))
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
        let line = CTLineCreateTruncatedLine(whole, Double(cell - 12), .middle, ellipsis) ?? whole
        let laid = (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        if names.count > 3000 { names.removeAll(keepingCapacity: true) }
        names[i] = laid
        return laid
    }

    override func draw(_ dirtyRect: NSRect) {
        testDraws += 1
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        guard let context = NSGraphicsContext.current?.cgContext, !entries.isEmpty else { return }
        // The view is flipped, so text needs its own flip to stand upright.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let accent = NSColor.selectedContentBackgroundColor
        let showNames = nameHeight > 0
        forEachVisibleRow { row, y in
            for column in 0..<columns {
                let i = row * columns + column
                guard i < entries.count else { break }
                let entry = entries[i]
                let square = box(column: column, y: y)
                let isSelected = selected.contains(i)
                let tile = shown[i]
                if isSelected {
                    if let tile {
                        // A ring that hugs the picture; the layer above covers its middle.
                        accent.setFill()
                        NSBezierPath(roundedRect: frame(of: tile.size, in: square).insetBy(dx: -3, dy: -3), xRadius: 3, yRadius: 3).fill()
                    } else {
                        // A symbol has no edge to ring, so its whole square is tinted, as a selected cell is in a table.
                        accent.withAlphaComponent(0.28).setFill()
                        NSBezierPath(roundedRect: square.insetBy(dx: -4, dy: -4), xRadius: 6, yRadius: 6).fill()
                    }
                }
                if tile == nil {
                    var symbol: Glyph?
                    if entry.isFolder {
                        symbol = .folder
                    } else if entry.isCloudOnly {
                        symbol = .cloud
                    } else if !entry.isPhoto || failed[i] == true {
                        symbol = .file
                    } else {
                        // A photo whose picture is on its way, or could not be made.
                        NSColor.quaternaryLabelColor.setFill()
                        NSBezierPath(roundedRect: square, xRadius: 4, yRadius: 4).fill()
                        if failed[i] != nil { symbol = .warning }
                    }
                    if let symbol, let image = glyph(symbol) {
                        let size = image.size
                        image.draw(in: NSRect(x: snap(square.midX - size.width / 2), y: snap(square.midY - size.height / 2), width: size.width, height: size.height),
                                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    }
                }
                if model.stackBehind[entry.name] != nil { drawStackBadge(in: square, context) }
                guard showNames else { continue }
                let laid = name(i)
                // Nearer its own picture than the one beneath.
                let x = snap(square.midX - laid.width / 2), band = snap(y + cell - 2)
                if isSelected {
                    accent.setFill()
                    NSBezierPath(roundedRect: NSRect(x: x - 5, y: band, width: laid.width + 10, height: 16), xRadius: 4, yRadius: 4).fill()
                }
                context.setFillColor((isSelected ? NSColor.alternateSelectedControlTextColor : .secondaryLabelColor).cgColor)
                context.textPosition = CGPoint(x: x, y: band + 12)
                CTLineDraw(laid.line, context)
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        // Symbols and edges were coloured for the old appearance.
        glyphs.removeAll()
        effectiveAppearance.performAsCurrentDrawingAppearance { edge = NSColor.separatorColor.cgColor }
        for tile in shown.values { tile.layer.borderColor = edge }
        super.viewDidChangeEffectiveAppearance()
    }

    private func report() {
        let total = model.total, query = model.query, photos = model.photoCount
        var parts: [String] = []
        if let notice { parts.append(notice) }
        parts.append(query.isEmpty ? "\(grouped(total)) \(total == 1 ? "item" : "items")" : "\(grouped(entries.count)) of \(grouped(total)) match “\(query)”")
        if total > model.all.count { parts.append("showing the first \(grouped(model.all.count))") }
        if query.isEmpty, photos > 0 { parts.append("\(grouped(photos)) \(photos == 1 ? "photo" : "photos")") }
        // Said, so that the count of what is shown and the count of what is there can both be right.
        if !model.stackedAway.isEmpty { parts.append("\(grouped(model.stackedAway.count)) RAW stacked") }
        if !selected.isEmpty { parts.append("\(grouped(selected.count)) selected") }
        if loader.isPaused {
            parts.append("Thumbnails paused: the renderers that make them kept stopping. Show the folder again to retry.")
        } else if awaiting, !filled {
            parts.append("loading thumbnails…")
        }
        let text = parts.joined(separator: "  ·  ")
        guard text != lastStatus else { return }
        lastStatus = text
        status(text)
    }

    // MARK: Selection

    private func index(at point: NSPoint) -> Int? {
        guard point.y >= 0, point.x >= Self.margin, !entries.isEmpty else { return nil }
        let row = Int(top + Double(point.y / rowHeight)), column = Int((point.x - Self.margin) / pitch)
        let i = row * columns + column
        // Only the tile itself counts, not the spare width between tiles.
        let middle = Self.margin + (CGFloat(column) + 0.5) * pitch
        guard column < columns, i < entries.count, abs(point.x - middle) <= cell / 2 else { return nil }
        return i
    }

    private func selectionChanged() {
        notice = nil
        needsDisplay = true
        report()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let flags = event.modifierFlags
        guard let i = index(at: convert(event.locationInWindow, from: nil)) else {
            // A click on nothing selects nothing.
            if !flags.contains(.shift), !flags.contains(.command) {
                selected = IndexSet()
                anchor = nil
                head = nil
                selectionChanged()
            }
            return
        }
        if event.clickCount == 2 {
            if !selected.contains(i) { selected = IndexSet(integer: i) }
            return openSelected()
        }
        if flags.contains(.shift) {
            let from = anchor ?? i
            selected = IndexSet(integersIn: min(from, i)...max(from, i))
            anchor = from
        } else if flags.contains(.command) {
            if selected.contains(i) { selected.remove(i) } else { selected.insert(i) }
            anchor = i
        } else if !selected.contains(i) {
            selected = IndexSet(integer: i)
            anchor = i
        } else {
            // Pressed on one of several selected: they may be about to be dragged out together.
            // If the mouse comes up where it went down, it was a click after all.
            pressedSelected = i
        }
        head = i
        pressed = convert(event.locationInWindow, from: nil)
        selectionChanged()
    }

    private var pressed: NSPoint?
    private var pressedSelected: Int?

    override func mouseUp(with event: NSEvent) {
        if let i = pressedSelected {
            selected = IndexSet(integer: i)
            anchor = i
            selectionChanged()
        }
        pressed = nil
        pressedSelected = nil
    }

    /// Dragging selected tiles hands their files to whatever they are dropped on, as copies.
    override func mouseDragged(with event: NSEvent) {
        guard let from = pressed, !selected.isEmpty else { return }
        let at = convert(event.locationInWindow, from: nil)
        guard abs(at.x - from.x) + abs(at.y - from.y) > 5 else { return }
        pressed = nil
        pressedSelected = nil
        let icon = NSWorkspace.shared.icon(for: .image)
        let items = selected.filter { $0 < entries.count }.prefix(200).enumerated().map { offset, index -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: model.url.appendingPathComponent(entries[index].name) as NSURL)
            let shift = CGFloat(min(offset, 4)) * 4
            item.setDraggingFrame(NSRect(x: at.x - 24 + shift, y: at.y - 24 + shift, width: 48, height: 48), contents: icon)
            return item
        }
        if !items.isEmpty { beginDraggingSession(with: items, event: event, source: self) }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let i = index(at: convert(event.locationInWindow, from: nil)) else { return nil }
        // A right-click on a tile that is not selected is about that tile.
        if !selected.contains(i) {
            selected = IndexSet(integer: i)
            anchor = i
            head = i
            selectionChanged()
        }
        return DocumentWindowController.fileMenu(open: #selector(openFromMenu), openApart: #selector(openApart), target: self)
    }

    @objc private func openFromMenu() { openSelected() }

    @objc private func openApart() {
        let urls = chosen.prefix(20).map { model.url.appendingPathComponent($0) }
        if !urls.isEmpty { (NSApp.delegate as? AppDelegate)?.open(Array(urls)) }
    }

    var testMenuTitles: [String] { DocumentWindowController.fileMenu(open: #selector(openFromMenu), openApart: #selector(openApart), target: self).items.map(\.title) }

    private func reveal(item: Int) {
        // An arrow key held down runs through rows as a scroll does.
        let row = Double(item / columns)
        if row < top {
            userScroll(toTop: row)
        } else if row + 1 > top + fits {
            userScroll(toTop: row + 1 - fits)
        }
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags
        if event.keyCode == 36 || event.keyCode == 76 { return openSelected() }
        guard (123...126).contains(event.keyCode), !flags.contains(.command), !entries.isEmpty else { return super.keyDown(with: event) }
        let last = entries.count - 1
        var to = head ?? Int(top.rounded(.up)) * columns
        if head != nil {
            switch event.keyCode {
            case 123: to -= 1
            case 124: to += 1
            // Down from the row above a short last row lands on its last item.
            case 125: to = to + columns <= last || to / columns < last / columns ? to + columns : to
            default: to = to >= columns ? to - columns : to
            }
        }
        to = min(max(0, to), last)
        if flags.contains(.shift), let from = anchor {
            selected = IndexSet(integersIn: min(from, to)...max(from, to))
        } else {
            selected = IndexSet(integer: to)
            anchor = to
        }
        head = to
        reveal(item: to)
        selectionChanged()
    }

    @objc override func selectAll(_ sender: Any?) {
        guard !entries.isEmpty else { return }
        selected = IndexSet(integersIn: 0..<entries.count)
        anchor = 0
        head = entries.count - 1
        selectionChanged()
    }

    /// Test support: open as if Option were held.
    var testOpensRaw = false
    private var badge: CTLine?

    /// Marks a photo that has a RAW file behind it, in the corner of its tile.
    private func drawStackBadge(in square: NSRect, _ context: CGContext) {
        let line = badge ?? CTLineCreateWithAttributedString(NSAttributedString(string: "RAW", attributes: [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .bold), .foregroundColor: NSColor.white, .kern: 0.5,
        ]))
        badge = line
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let box = NSRect(x: snap(square.minX + 5), y: snap(square.minY + 5), width: ceil(width) + 9, height: 14)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        context.textPosition = CGPoint(x: box.minX + 4.5, y: box.minY + 10.5)
        CTLineDraw(line, context)
    }

    private func openSelected() {
        // With Option held, a stacked photo opens as the RAW file behind it.
        let raw = NSEvent.modifierFlags.contains(.option) || testOpensRaw
        let urls = selected.filter { $0 < entries.count }.prefix(20).map { index -> URL in
            let name = entries[index].name
            return model.url.appendingPathComponent(raw ? model.stackBehind[name]?.first ?? name : name)
        }
        if selected.count == 1, let onOpen, let only = urls.first { return onOpen(only) }
        if !urls.isEmpty { (NSApp.delegate as? AppDelegate)?.open(Array(urls)) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? !selected.isEmpty : true
    }

    /// Copies the selected files: as files, for Finder and anything that takes them, and as
    /// their names, for anything that takes text.
    @objc func copy(_ sender: Any?) {
        guard !selected.isEmpty else { return }
        guard selected.count <= 10_000 else {
            NSSound.beep()
            notice = "Selection is too large to copy"
            return report()
        }
        let items = selected.filter { $0 < entries.count }.map { i -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(model.url.appendingPathComponent(entries[i].name).absoluteString, forType: .fileURL)
            item.setString(entries[i].name, forType: .string)
            return item
        }
        clipboard.clearContents()
        clipboard.writeObjects(items)
    }

    // MARK: Zoom

    private func resize(by steps: Int) {
        let at = Self.sizes.firstIndex(of: cell) ?? 3
        resize(to: Self.sizes[min(max(0, at + steps), Self.sizes.count - 1)])
    }

    private func resize(to size: CGFloat) {
        guard size != cell else { return }
        let topItem = floor(top) * Double(columns)
        cell = size
        UserDefaults.standard.set(Double(size), forKey: "GridCellSize")
        names.removeAll(keepingCapacity: true)
        glyphs.removeAll()
        // One pass at the end places everything; the steps in between would place it wrongly.
        ready = false
        rowHeightOverride = cell + nameHeight
        columns = 0
        arrange()
        ready = true
        _ = tune()
        // Pictures made for the old size stand in until the ones for the new size arrive.
        forgetTiles()
        // The pictures that were at the top stay at the top.
        scroll(toTop: floor(topItem / Double(columns)))
    }

    @objc override func zoomIn(_ sender: Any?) { resize(by: 1) }
    @objc override func zoomOut(_ sender: Any?) { resize(by: -1) }
    @objc override func zoomActual(_ sender: Any?) { resize(to: Self.defaultSize) }

    override func magnify(with event: NSEvent) {
        if event.phase == .began { pinch = 0 }
        pinch += event.magnification
        guard abs(pinch) > 0.25 else { return }
        resize(by: pinch > 0 ? 1 : -1)
        pinch = 0
    }

    // MARK: Test support

    var testNames: [String] { entries.map(\.name) }
    var testModel: FolderModel { model }
    var testSelectedNames: [String] { selected.filter { $0 < entries.count }.map { entries[$0].name } }
    var testColumns: Int { columns }
    var testCell: CGFloat { cell }
    var testTier: Int { tier }
    var testTopItem: Int { Int(top) * columns }
    var testFilled: Bool { filled && !entries.isEmpty }
    var testLayerCount: Int { shown.count }
    var testShowsEmptyMessage: Bool { empty != nil }

    /// Scrolls as the wheel does.
    func testScroll(toItem item: Int) { userScroll(toTop: Double(item / columns)) }
    func testScroll(toRow row: Double) { userScroll(toTop: row) }
    /// How many times the view has started waiting for scrolling to stop, and whether it is waiting now.
    private(set) var testDisturbed = 0
    var testResting: Bool { resting }
    var testRows: Int { rowCount }

    /// Seconds from when the grid was made, or last marked, until pictures were on screen: the
    /// first one, one on every photo, and every one of them sharp.
    private(set) var testTimes: (first: Double?, filled: Double?, sharp: Double?) = (nil, nil, nil)
    private var testBegan = CACurrentMediaTime()

    /// How many times the view has drawn itself: a timing of drawing is only worth having if drawing happened.
    private(set) var testDraws = 0

    func testMark() {
        testBegan = CACurrentMediaTime()
        testTimes = (nil, nil, nil)
    }

    /// One line for `-Dump`: what the grid holds and how much of what is on screen has its picture.
    var testSummary: String {
        let first = Int(top) * columns
        let visible = (first..<min(entries.count, first + (Int(ceil(bounds.height / rowHeight)) + 1) * columns)).filter { wantsThumbnail(entries[$0]) }
        return "\(entries.count) items, \(columns) across at \(Int(cell)) pt; \(visible.filter { shown[$0] != nil }.count) of \(visible.count) photos on screen have a picture, "
            + "\(visible.filter { failed[$0] != nil }.count) could not be shown; thumbnails at \(tier) px"
    }

    /// The middle of an item's picture, for synthesised clicks.
    func testPoint(index: Int) -> NSPoint {
        let y = CGFloat(Double(index / columns) - top) * rowHeight
        let square = box(column: index % columns, y: y)
        return NSPoint(x: square.midX, y: square.midY)
    }

    /// What an entry's tile shows: "image", "preview" (a picture that a sharper one will replace),
    /// "pending", "failed", "file", "folder", "cloud", or "offscreen".
    func testTile(_ name: String) -> String {
        guard let i = entries.firstIndex(where: { $0.name == name }) else { return "missing" }
        let first = Int(top) * columns
        guard i >= first, i < first + (Int(ceil(bounds.height / rowHeight)) + 1) * columns else { return "offscreen" }
        let entry = entries[i]
        if entry.isFolder { return "folder" }
        if entry.isCloudOnly { return "cloud" }
        if !entry.isPhoto { return "file" }
        if let tile = shown[i] { return tile.settled ? "image" : "preview" }
        return failed[i].map { $0 ? "file" : "failed" } ?? "pending"
    }

    /// The pixel in the middle of the surface on an entry's tile, as blue, green, red, alpha.
    // MARK: Accessibility

    /// One tile, as VoiceOver meets it: its name, what it is, and a way to open it.
    private final class TileElement: NSAccessibilityElement {
        var press: (() -> Void)?
        override func accessibilityPerformPress() -> Bool {
            press?()
            return press != nil
        }
    }

    // A grid is a list of its tiles, not a page of text. Only the tiles on screen are offered.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityRoleDescription() -> String? { "grid of files" }
    override func accessibilityLabel() -> String? { "\(model.url.lastPathComponent), \(entries.count) \(entries.count == 1 ? "item" : "items")" }
    override func accessibilityValue() -> Any? { nil }

    override func accessibilityChildren() -> [Any]? {
        guard let window, columns > 0 else { return [] }
        let first = max(0, Int(top)) * columns, last = min(entries.count, (Int(top) + visibleRows + 1) * columns)
        guard first < last else { return [] }
        return (first..<last).compactMap { index -> NSAccessibilityElement? in
            guard let frame = testFrame(ofItem: index) else { return nil }
            let entry = entries[index]
            let kind = entry.isFolder ? "folder" : entry.isCloudOnly ? "file in the cloud, not downloaded" : entry.isPhoto ? "photo" : "file"
            let stacked = model.stackBehind[entry.name] != nil ? ", with a RAW file behind it" : ""
            let tile = TileElement()
            tile.setAccessibilityRole(.image)
            tile.setAccessibilityLabel("\(entry.name), \(kind)\(stacked)")
            tile.setAccessibilityFrame(window.convertToScreen(convert(frame, to: nil)))
            tile.setAccessibilityParent(self)
            tile.setAccessibilitySelected(selected.contains(index))
            tile.press = { [weak self] in
                guard let self, index < self.entries.count else { return }
                self.selected = IndexSet(integer: index)
                self.selectionChanged()
                self.openSelected()
            }
            return tile
        }
    }

    override func accessibilitySelectedChildren() -> [Any]? {
        (accessibilityChildren() as? [NSAccessibilityElement])?.filter { $0.isAccessibilitySelected() }
    }

    var testAccessibleTiles: [String] { (accessibilityChildren() as? [NSAccessibilityElement])?.compactMap { $0.accessibilityLabel() } ?? [] }

    /// Where an item's tile is in this view, if its row is on screen.
    func testFrame(ofItem index: Int) -> NSRect? {
        let row = Double(index / columns) - top
        guard row > -1, CGFloat(row) * rowHeight < bounds.height else { return nil }
        return box(column: index % columns, y: CGFloat(row) * rowHeight)
    }

    func testPixel(_ name: String) -> [UInt8]? {
        guard let i = entries.firstIndex(where: { $0.name == name }), let tile = shown[i], !tile.layer.isHidden, tile.layer.contents != nil else { return nil }
        let surface = tile.surface
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let at = surface.baseAddress + (surface.height / 2) * surface.bytesPerRow + (surface.width / 2) * 4
        return [UInt8](UnsafeRawBufferPointer(start: at, count: 4))
    }

    /// Draws each thumbnail on screen into the current context, where its layer sits. A picture of
    /// a view taken off screen leaves layers out; `-Dump` uses this to put them back.
    func testDrawTiles() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for tile in shown.values where !tile.layer.isHidden {
            let surface = tile.surface
            surface.lock(options: .readOnly, seed: nil)
            let pixels = Data(bytes: surface.baseAddress, count: surface.bytesPerRow * surface.height)
            surface.unlock(options: .readOnly, seed: nil)
            guard let image = makeImage(pixels, surface.width, surface.height, surface.bytesPerRow) else { continue }
            let at = tile.layer.position
            context.draw(image, in: CGRect(x: at.x - tile.size.width / 2, y: at.y - tile.size.height / 2, width: tile.size.width, height: tile.size.height))
            context.setStrokeColor(edge)
            context.setLineWidth(0.5)
            context.stroke(CGRect(x: at.x - tile.size.width / 2, y: at.y - tile.size.height / 2, width: tile.size.width, height: tile.size.height).insetBy(dx: 0.25, dy: 0.25))
        }
    }

    /// The middle of a tile's layer in this view's coordinates, as Core Animation works it out
    /// through the layers themselves, which is how it will be drawn.
    func testLayerMiddle(_ name: String) -> NSPoint? {
        guard let i = entries.firstIndex(where: { $0.name == name }), let tile = shown[i], let mine = layer, let hosting = host.layer else { return nil }
        return mine.convert(tile.layer.position, from: hosting)
    }

    /// Where a tile's layer sits, in this view's coordinates.
    func testFrame(_ name: String) -> NSRect? {
        guard let i = entries.firstIndex(where: { $0.name == name }), let tile = shown[i] else { return nil }
        let position = tile.layer.position
        return NSRect(x: position.x - tile.size.width / 2, y: host.bounds.height - position.y - tile.size.height / 2,
                      width: tile.size.width, height: tile.size.height)
    }
}
