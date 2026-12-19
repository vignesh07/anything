import AppKit

/// The folder tree beside a browsed folder. Like the folder listing, it reads
/// only names; a file's contents are touched only when it is selected, and then
/// by the renderer.
final class FolderSidebar: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    final class Node {
        let url: URL
        let isFolder: Bool
        let isCloudOnly: Bool
        /// Nil until the folder has been read, which happens off the main thread.
        var children: [Node]? { didSet { named = nil } }
        /// The children by name. Stepping through the photos of a large folder looks one up on
        /// every key press. It is made along with the children when a folder is read, off the
        /// main thread, and otherwise the first time one is looked for.
        private var named: [String: Node]?

        static func table(_ children: [Node], names: [String]) -> [String: Node] {
            var table = [String: Node](minimumCapacity: children.count)
            for (child, name) in zip(children, names) { table[name] = child }
            return table
        }

        func adopt(_ nodes: [Node], named table: [String: Node]) {
            children = nodes
            named = table
        }

        func child(named name: String) -> Node? {
            if named == nil, let children { named = Self.table(children, names: children.map(\.url.lastPathComponent)) }
            return named?[name]
        }
        var loading = false

        init(url: URL, isFolder: Bool, isCloudOnly: Bool = false) {
            self.url = url
            self.isFolder = isFolder
            self.isCloudOnly = isCloudOnly
        }
    }

    let root: Node
    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private let onSelect: (URL, Bool) -> Void
    private var quiet = false
    /// Set when this is a list of places rather than a tree: the heading they are listed under.
    private var heading: Node?

    convenience init(root url: URL, onSelect: @escaping (URL, Bool) -> Void) {
        self.init(root: Node(url: url, isFolder: true), onSelect: onSelect)
        load(root)
    }

    /// The other thing a sidebar shows: the places opened lately, in a window with nothing open
    /// yet. It is a flat list under one heading. A folder in it cannot be unfolded here, because
    /// the app cannot read it until it has been chosen and its bookmark turned back into access.
    convenience init(places: [RecentPlaces.Place], onSelect: @escaping (RecentPlaces.Place) -> Void) {
        let list = Node(url: DocumentWindowController.Start.url, isFolder: true)
        let heading = Node(url: URL(fileURLWithPath: places.isEmpty ? "No Recent Places" : "Recent"), isFolder: true)
        heading.children = places.map { Node(url: URL(fileURLWithPath: $0.path), isFolder: $0.isFolder) }
        list.children = [heading]
        self.init(root: list, heading: heading) { url, _ in
            if let place = places.first(where: { $0.path == url.path }) { onSelect(place) }
        }
        outline.floatsGroupRows = false
        outline.expandItem(heading)
    }

    private init(root: Node, heading: Node? = nil, onSelect: @escaping (URL, Bool) -> Void) {
        self.root = root
        self.heading = heading
        self.onSelect = onSelect
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowHeight = 24
        outline.indentationPerLevel = 14
        outline.dataSource = self
        outline.delegate = self
        // A right-click on a row is about that row, whichever row is selected.
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        addSubview(scroll)
        let line = NSBox()
        line.boxType = .separator
        line.autoresizingMask = [.height, .minXMargin]
        line.frame = NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height)
        addSubview(line)
    }

    /// Reads a folder in the background and shows its entries when they arrive, so a huge
    /// or slow folder (a network share, an external disk) never freezes the window.
    private func load(_ node: Node) {
        guard node.children == nil, !node.loading else { return }
        node.loading = true
        let url = node.url
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let entries = DirectoryScanner.scan(url, limit: 200_000).entries
            let nodes = entries.map { Node(url: url.appendingPathComponent($0.name), isFolder: $0.isFolder, isCloudOnly: $0.isCloudOnly) }
            let table = Node.table(nodes, names: entries.map(\.name))
            DispatchQueue.main.async {
                guard let self else { return }
                node.loading = false
                node.adopt(nodes, named: table)
                self.quiet = true
                self.outline.reloadItem(node === self.root ? nil : node, reloadChildren: true)
                self.quiet = false
                if let pending = self.pendingReveal { self.reveal(pending) }
            }
        }
    }

    private var pendingReveal: URL?

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = NSRect(x: 0, y: 0, width: max(0, bounds.width - 1), height: bounds.height)
        outline.tableColumns.first?.width = max(60, bounds.width - 30)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        let node = (item as? Node) ?? root
        if node.children == nil { load(node) }
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Node) ?? root).children?[index] ?? root
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        heading == nil ? (item as? Node)?.isFolder ?? false : item as? Node === heading
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { item as? Node === heading }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { item as? Node !== heading }

    /// The heading stays open: there is nothing else in the list to make room for.
    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { item as? Node !== heading }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        if node === heading {
            let cell = NSTableCellView()
            let label = NSTextField(labelWithString: node.url.lastPathComponent)
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                         label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }
        let id = NSUserInterfaceItemIdentifier("row")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = id
            let icon = NSImageView(), label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingMiddle
            for v in [icon, label] {
                v.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(v)
            }
            cell.imageView = icon
            cell.textField = label
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        cell.textField?.stringValue = node.url.lastPathComponent
        // Two recent places can share a name; where each one is tells them apart.
        cell.toolTip = heading == nil ? nil : node.url.path
        cell.imageView?.image = node.isFolder ? DirectoryScanner.folderOutlineIcon : node.isCloudOnly ? DirectoryScanner.cloudIcon : DirectoryScanner.fileIcon
        return cell
    }

    private var clicked: Node? {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? Node, node !== heading else { return nil }
        return node
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard clicked != nil else { return }
        let apart = (NSApp.delegate as? AppDelegate)?.opensInTabs == false ? "Open in New Window" : "Open in New Tab"
        for (title, action) in [("Open", #selector(openClicked)), (apart, #selector(openClickedApart)), ("", nil),
                                ("Reveal in Finder", #selector(revealClicked)), ("Copy Path", #selector(copyClicked))] as [(String, Selector?)] {
            guard let action else { menu.addItem(.separator()); continue }
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
    }

    @objc private func openClicked() { if let node = clicked { onSelect(node.url, node.isFolder) } }
    @objc private func openClickedApart() { if let node = clicked { (NSApp.delegate as? AppDelegate)?.open([node.url]) } }
    @objc private func revealClicked() { if let node = clicked { DocumentWindowController.reveal([node.url]) } }
    @objc private func copyClicked() { if let node = clicked { DocumentWindowController.copyPaths([node.url]) } }

    var testMenuTitles: [String] {
        guard let menu = outline.menu else { return [] }
        menuNeedsUpdate(menu)
        return menu.items.map(\.title)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !quiet, let node = outline.item(atRow: outline.selectedRow) as? Node else { return }
        onSelect(node.url, node.isFolder)
    }

    /// Highlights a file the main pane navigated to by itself, without reporting it back.
    /// Reads the tree again from its root, as when what counts as hidden changes, and comes back to `url`.
    func reread(revealing url: URL?) {
        guard heading == nil else { return }
        root.children = nil
        root.loading = false
        quiet = true
        outline.reloadData()
        quiet = false
        if let url { reveal(url) }
        load(root)
    }

    /// False for the list of recent places, which is not a folder with files under it.
    var isTree: Bool { heading == nil }

    func reveal(_ url: URL) {
        var chain: [Node] = []
        var folder = root
        let parts = url.standardizedFileURL.pathComponents.dropFirst(root.url.standardizedFileURL.pathComponents.count)
        pendingReveal = nil
        for part in parts {
            guard folder.children != nil else {
                // Not read yet: finish revealing when it has been.
                pendingReveal = url
                load(folder)
                break
            }
            guard let next = folder.child(named: part) else { return }
            chain.append(next)
            folder = next
        }
        if pendingReveal != nil, chain.isEmpty { return }
        quiet = true
        for node in chain.dropLast() { outline.expandItem(node) }
        if pendingReveal != nil {
            if let deepest = chain.last { outline.expandItem(deepest) }
            quiet = false
            return
        }
        if let last = chain.last {
            let row = outline.row(forItem: last)
            if row >= 0 {
                outline.selectRowIndexes([row], byExtendingSelection: false)
                outline.scrollRowToVisible(row)
            }
        } else {
            outline.deselectAll(nil)
        }
        quiet = false
    }

    // Test support
    var testVisibleNames: [String] {
        (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? Node }.filter { $0 !== heading }.map(\.url.lastPathComponent)
    }

    var testSelectedName: String? { (outline.item(atRow: outline.selectedRow) as? Node)?.url.lastPathComponent }

    /// Gives the tree the keyboard, as a click in it would.
    func testFocus() { window?.makeFirstResponder(outline) }
    var testHasFocus: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false }

    func testSelect(named name: String) {
        let row = (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? Node)?.url.lastPathComponent == name } ?? -1
        if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) }
    }
}
