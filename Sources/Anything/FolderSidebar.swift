import AppKit

/// The folder tree beside a browsed folder. Like the folder listing, it reads
/// only names; a file's contents are touched only when it is selected, and then
/// by the renderer.
final class FolderSidebar: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    final class Node {
        let url: URL
        let isFolder: Bool
        var children: [Node]?

        init(url: URL, isFolder: Bool) {
            self.url = url
            self.isFolder = isFolder
        }

        /// Reads this folder's entries the first time they are needed.
        func load() -> [Node] {
            if let children { return children }
            let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
            let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            let nodes = urls.prefix(20_000).map { u -> Node in
                let v = try? u.resourceValues(forKeys: Set(keys))
                return Node(url: u, isFolder: (v?.isDirectory ?? false) && !(v?.isPackage ?? false))
            }.sorted { $0.isFolder != $1.isFolder ? $0.isFolder : $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
            children = nodes
            return nodes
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
        _ = root.load()
        outline.reloadData()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = NSRect(x: 0, y: 0, width: max(0, bounds.width - 1), height: bounds.height)
        outline.tableColumns.first?.width = max(60, bounds.width - 30)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        ((item as? Node) ?? root).load().count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Node) ?? root).load()[index]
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
        cell.imageView?.image = NSImage(systemSymbolName: node.isFolder ? "folder" : "doc", accessibilityDescription: nil)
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
        for part in parts {
            guard let next = folder.load().first(where: { $0.url.lastPathComponent == part }) else { return }
            chain.append(next)
            folder = next
        }
        quiet = true
        for node in chain.dropLast() { outline.expandItem(node) }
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

    func testSelect(named name: String) {
        let row = (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? Node)?.url.lastPathComponent == name } ?? -1
        if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) }
    }
}
