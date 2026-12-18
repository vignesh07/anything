import AppKit
import Shared

/// JSON as a collapsible tree. The renderer validated and indexed the document;
/// this view asks for the children of whatever is expanded, a page at a time.
final class JSONContentView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuItemValidation {
    private final class Item {
        let node: JSONNode
        let index: Int
        weak var parent: Item?
        var children: [Item]?
        var loaded = 0
        var loading = false
        /// A placeholder row that loads the next page of its parent's children.
        var isMore = false

        init(node: JSONNode, index: Int, parent: Item?) {
            self.node = node
            self.index = index
            self.parent = parent
        }
    }

    private static let page = 1000
    private let doc: Int
    private let status: (String) -> Void
    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private var roots: [Item] = []
    private let mono = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

    init(doc: Int, status: @escaping (String) -> Void) {
        self.doc = doc
        self.status = status
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("value"))
        column.resizingMask = .autoresizingMask
        column.width = 2000
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowHeight = 22
        outline.indentationPerLevel = 18
        outline.style = .plain
        outline.allowsMultipleSelection = true
        outline.dataSource = self
        outline.delegate = self
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        outline.backgroundColor = .textBackgroundColor
        addSubview(scroll)
        status("Reading…")
        let proxy = Renderer.shared.proxy { [weak self] in self?.fail() }
        proxy.jsonNodes(doc, parent: -1, skip: 0, count: 1) { [weak self] total, data in
            let nodes = data.flatMap { try? JSONDecoder().decode([JSONNode].self, from: $0) } ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                guard total >= 0, let root = nodes.first else { return self.fail() }
                self.roots = [Item(node: root, index: 0, parent: nil)]
                self.outline.reloadData()
                self.outline.expandItem(self.roots[0])
                switch root.kind {
                case 0: status("Object with \(grouped(root.count)) \(root.count == 1 ? "key" : "keys")")
                case 1: status("Array of \(grouped(root.count)) \(root.count == 1 ? "item" : "items")")
                default: status("A single value")
                }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { window?.makeFirstResponder(outline) ?? false }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        // One column, as wide as the view: long values truncate instead of wrapping.
        outline.tableColumns.first?.width = max(200, bounds.width - 24)
    }

    private func fail() {
        scroll.isHidden = true
        let message = MessageView(
            symbol: "curlybraces", title: "Not valid JSON",
            detail: "The file does not parse as a single JSON value, or is too large for the tree. Text shows it as written.")
        message.frame = bounds
        message.autoresizingMask = [.width, .height]
        addSubview(message)
        status("")
    }

    private func load(_ item: Item) {
        guard !item.loading, item.loaded < item.node.count else { return }
        item.loading = true
        Renderer.shared.proxy.jsonNodes(doc, parent: item.node.id, skip: item.loaded, count: Self.page) { [weak self, weak item] _, data in
            let nodes = data.flatMap { try? JSONDecoder().decode([JSONNode].self, from: $0) } ?? []
            DispatchQueue.main.async {
                guard let self, let item else { return }
                item.loading = false
                var children = (item.children ?? []).filter { !$0.isMore }
                for node in nodes { children.append(Item(node: node, index: children.count, parent: item)) }
                item.loaded = children.count
                if !nodes.isEmpty, item.loaded < item.node.count {
                    let more = Item(node: JSONNode(id: -1, kind: -1, key: nil, value: "", count: item.node.count - item.loaded),
                                    index: 0, parent: item)
                    more.isMore = true
                    children.append(more)
                }
                item.children = children
                self.outline.reloadItem(item, reloadChildren: true)
                // A small document reads best opened one level further.
                if item.parent == nil, children.count <= 40 {
                    for child in children where child.node.count > 0 && child.node.count <= 40 { self.outline.expandItem(child) }
                }
            }
        }
    }

    // MARK: Outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Item).map { $0.children?.count ?? 0 } ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Item)?.children?[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? Item else { return false }
        return !item.isMore && item.node.kind <= 1 && item.node.count > 0
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        if let item = notification.userInfo?["NSObject"] as? Item, item.children == nil { load(item) }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        // Clicking the "show more" row loads the next page in place.
        if let item = outline.item(atRow: outline.selectedRow) as? Item, item.isMore, let parent = item.parent {
            outline.deselectAll(nil)
            load(parent)
        }
    }

    private func text(for item: Item) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor?) {
            out.append(NSAttributedString(string: s, attributes: [.font: mono, .foregroundColor: color ?? NSColor.labelColor]))
        }
        if item.isMore {
            add("Show \(grouped(min(Self.page, item.node.count))) more  (\(grouped(item.node.count)) remaining)", .linkColor)
            return out
        }
        let n = item.node
        if let key = n.key {
            add(key, Theme.color(7))
            add(": ", .secondaryLabelColor)
        } else if item.parent != nil {
            add("\(item.index)", .tertiaryLabelColor)
            add(": ", .tertiaryLabelColor)
        }
        switch n.kind {
        case 0:
            add("{ }", .secondaryLabelColor)
            add("  \(grouped(n.count)) \(n.count == 1 ? "key" : "keys")", .tertiaryLabelColor)
        case 1:
            add("[ ]", .secondaryLabelColor)
            add("  \(grouped(n.count)) \(n.count == 1 ? "item" : "items")", .tertiaryLabelColor)
        case 2:
            let shown = n.value.replacingOccurrences(of: "\n", with: "⏎").replacingOccurrences(of: "\t", with: "⇥")
            add("\"\(shown)\"", Theme.color(2))
        case 3: add(n.value, Theme.color(3))
        default: add(n.value, Theme.color(4))
        }
        return out
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = id
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.cell?.usesSingleLineMode = true
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        cell.textField?.attributedStringValue = text(for: item)
        return cell
    }

    var testRowCount: Int { outline.numberOfRows }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? outline.selectedRow >= 0 : true
    }

    @objc func copy(_ sender: Any?) {
        let lines = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? Item }.filter { !$0.isMore }.map { item -> String in
            // One value copies bare, so it can be pasted as data; several copy as "key: value".
            if outline.selectedRowIndexes.count == 1, item.node.kind >= 2 { return item.node.value }
            return text(for: item).string
        }
        guard !lines.isEmpty else { return }
        clipboard.clearContents()
        clipboard.setString(lines.joined(separator: "\n"), forType: .string)
    }
}
