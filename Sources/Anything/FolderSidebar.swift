import AppKit

/// The folder tree beside a browsed folder. Like the folder listing, it reads
/// only names; a file's contents are touched only when it is selected, and then
/// by the renderer.
final class FolderSidebar: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    final class Node {
        let url: URL
        let isFolder: Bool
        let isCloudOnly: Bool
        /// Nil until the folder has been read, which happens off the main thread.
        var children: [Node]?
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

    init(root url: URL, onSelect: @escaping (URL, Bool) -> Void) {
        root = Node(url: url, isFolder: true)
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
        load(root)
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
            DispatchQueue.main.async {
                guard let self else { return }
                node.loading = false
                node.children = nodes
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
        (item as? Node)?.isFolder ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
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
        cell.imageView?.image = node.isFolder ? DirectoryScanner.folderOutlineIcon : node.isCloudOnly ? DirectoryScanner.cloudIcon : DirectoryScanner.fileIcon
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !quiet, let node = outline.item(atRow: outline.selectedRow) as? Node else { return }
        onSelect(node.url, node.isFolder)
    }

    /// Highlights a file the main pane navigated to by itself, without reporting it back.
    func reveal(_ url: URL) {
        var chain: [Node] = []
        var folder = root
        let parts = url.standardizedFileURL.pathComponents.dropFirst(root.url.standardizedFileURL.pathComponents.count)
        pendingReveal = nil
        for part in parts {
            guard let children = folder.children else {
                // Not read yet: finish revealing when it has been.
                pendingReveal = url
                load(folder)
                break
            }
            guard let next = children.first(where: { $0.url.lastPathComponent == part }) else { return }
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
        (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? Node)?.url.lastPathComponent }
    }

    /// Gives the tree the keyboard, as a click in it would.
    func testFocus() { window?.makeFirstResponder(outline) }
    var testHasFocus: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false }

    func testSelect(named name: String) {
        let row = (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? Node)?.url.lastPathComponent == name } ?? -1
        if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) }
    }
}
