import AppKit

/// A folder's contents as a list. Only names, sizes and dates are read, by the app itself;
/// no file is opened until you double-click it, and then it goes to the renderer
/// like any other. The entries belong to a `FolderModel`, which outlives this view.
final class FolderContentView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let model: FolderModel
    /// Set when this listing is part of a browser: opening an item shows it in the same window.
    var onOpen: ((URL) -> Void)?
    /// The rows in the table: `model.entries` as of the last reload. The table holds its selection
    /// as row numbers, so the rows it was made over are needed to carry it across a change by name.
    private var entries: [DirEntry] = []
    private let status: (String) -> Void
    /// The model's saved scroll position is still to be applied, which needs a laid-out table.
    private var restorePending = false
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let dates: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private let sizes = ByteCountFormatter()

    init(model: FolderModel, status: @escaping (String) -> Void) {
        self.model = model
        self.status = status
        super.init(frame: .zero)
        sizes.countStyle = .file
        for (id, title, width) in [("name", "Name", 420.0), ("kind", "Kind", 190.0), ("size", "Size", 90.0), ("modified", "Modified", 170.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 60
            // A click on a heading orders the folder by it; a second click turns the order round.
            if let by = Self.sorts[id] { column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: by.startsAscending) }
            table.addTableColumn(column)
        }
        showSort()
        table.dataSource = self
        table.delegate = self
        table.style = .inset
        table.rowHeight = 26
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.target = self
        table.doubleAction = #selector(openSelected)
        // Files can be dragged out to another app, as copies of what they are.
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = DocumentWindowController.fileMenu(open: #selector(openSelected), openApart: #selector(openApart), target: self)
        menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)
        model.onChange = { [weak self] in self?.reload() }
        if model.isLoaded { reload() } else { status("Reading…") }
    }

    /// Narrows the listing to names containing `text`, ignoring case.
    func filter(_ text: String) { model.filter(text) }

    /// The files selected, in the order shown.
    var chosen: [String] { table.selectedRowIndexes.filter { $0 < entries.count }.map { entries[$0].name } }

    private var selectedNames: Set<String> {
        Set(table.selectedRowIndexes.filter { $0 < entries.count }.map { entries[$0].name })
    }

    private func select(_ names: Set<String>) {
        guard !names.isEmpty else { return }
        table.selectRowIndexes(IndexSet(entries.indices.filter { names.contains(entries[$0].name) }), byExtendingSelection: false)
    }

    private static let sorts: [String: FolderSort] = ["name": .name, "kind": .kind, "size": .size, "modified": .modified]
    private var showingSort = false

    /// Marks the heading the folder is in order by.
    private func showSort() {
        let sort = FolderModel.sort
        guard let key = Self.sorts.first(where: { $0.value == sort.by })?.key else { return }
        let current = table.sortDescriptors.first
        guard current?.key != key || current?.ascending != sort.ascending else { return }
        showingSort = true
        table.sortDescriptors = [NSSortDescriptor(key: key, ascending: sort.ascending)]
        showingSort = false
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !showingSort, let chosen = tableView.sortDescriptors.first, let by = chosen.key.flatMap({ Self.sorts[$0] }) else { return }
        (NSApp.delegate as? AppDelegate)?.sort(by: by, ascending: chosen.ascending)
    }

    private func reload() {
        let selected = selectedNames
        entries = model.entries
        showSort()
        table.reloadData()
        // Keep the selection on the same files across a refresh.
        select(selected)
        let total = model.total, query = model.query
        let more = total > model.all.count ? "  ·  showing the first \(grouped(model.all.count))" : ""
        let count = query.isEmpty ? "\(grouped(total)) \(total == 1 ? "item" : "items")" : "\(grouped(entries.count)) of \(grouped(total)) match “\(query)”"
        status("\(count)\(more)  ·  Double-click to open")
    }

    // MARK: Position kept in the model

    private var rowPitch: CGFloat { table.rowHeight + table.intercellSpacing.height }
    /// Where the clip view sits when the list is scrolled to its very top.
    private var restingY: CGFloat { -scroll.contentView.contentInsets.top }

    /// The row at the top edge, as a fraction: the model's measure of a scroll position.
    private var top: Double { max(0, Double((scroll.contentView.bounds.minY - restingY) / rowPitch)) }

    private func scroll(toTop top: Double) {
        let clip = scroll.contentView
        let wanted = NSRect(origin: NSPoint(x: clip.bounds.minX, y: restingY + CGFloat(top) * rowPitch), size: clip.bounds.size)
        // The folder may have shrunk since the position was saved; the clip view knows its limits.
        clip.scroll(to: clip.constrainBoundsRect(wanted).origin)
        scroll.reflectScrolledClipView(clip)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard superview != nil else { return }
        select(model.selectedNames)
        restorePending = model.top > 0
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        // Leaving: note where the listing was, for whichever view shows this folder next.
        guard newSuperview == nil, superview != nil else { return }
        model.selectedNames = selectedNames
        if !restorePending { model.top = top }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { window?.makeFirstResponder(table) ?? false }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        if restorePending, bounds.height > 0 {
            restorePending = false
            scroll.layoutSubtreeIfNeeded()
            scroll(toTop: model.top)
        }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        row < entries.count ? model.url.appendingPathComponent(entries[row].name) as NSURL : nil
    }

    /// A right-click on a row that is not selected is about that row.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let row = table.clickedRow
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
    }

    /// Each in a tab or window of its own, leaving this folder where it is.
    @objc private func openApart() {
        let urls = chosen.prefix(20).map { model.url.appendingPathComponent($0) }
        if !urls.isEmpty { (NSApp.delegate as? AppDelegate)?.open(Array(urls)) }
    }

    @objc private func openSelected() {
        let rows = table.clickedRow >= 0 && !table.selectedRowIndexes.contains(table.clickedRow)
            ? IndexSet(integer: table.clickedRow) : table.selectedRowIndexes
        let urls = rows.filter { $0 < entries.count }.map { model.url.appendingPathComponent(entries[$0].name) }
        if urls.count == 1, let onOpen { return onOpen(urls[0]) }
        if !urls.isEmpty { (NSApp.delegate as? AppDelegate)?.open(Array(urls.prefix(20))) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { openSelected() } else { super.keyDown(with: event) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, row < entries.count else { return nil }
        let id = column.identifier
        let e = entries[row]
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = id
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            var leading = label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2)
            if id.rawValue == "name" {
                let icon = NSImageView()
                icon.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(icon)
                cell.imageView = icon
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
                ])
                leading = label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7)
            }
            NSLayoutConstraint.activate([
                leading, label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        let secondary = id.rawValue != "name"
        cell.textField?.font = secondary ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 13)
        cell.textField?.textColor = secondary ? .secondaryLabelColor : .labelColor
        switch id.rawValue {
        case "name":
            cell.textField?.stringValue = e.name
            // A generic symbol by kind: asking for the file's real icon could make the system read the file.
            cell.imageView?.image = e.isFolder ? DirectoryScanner.folderIcon : e.isCloudOnly ? DirectoryScanner.cloudIcon : DirectoryScanner.fileIcon
            cell.imageView?.contentTintColor = e.isFolder ? .systemBlue : .secondaryLabelColor
        // Kind is worked out only for rows on screen, once per extension.
        case "kind": cell.textField?.stringValue = DirectoryScanner.kind(of: e)
        case "size": cell.textField?.stringValue = e.isFolder ? "—" : sizes.string(fromByteCount: e.size)
        default: cell.textField?.stringValue = e.modified.map(dates.string) ?? ""
        }
        return cell
    }

    // Test support
    var testMenuTitles: [String] { table.menu?.items.map(\.title) ?? [] }
    func testDragged(row: Int) -> URL? { tableView(table, pasteboardWriterForRow: row) as? URL }
    var testNames: [String] { entries.map(\.name) }
    var testSortHeading: String { table.sortDescriptors.first.map { "\($0.key ?? "") \($0.ascending ? "up" : "down")" } ?? "none" }
    /// What a click on a column heading does.
    func testClickHeading(_ id: String) {
        guard let column = table.tableColumns.first(where: { $0.identifier.rawValue == id }), let prototype = column.sortDescriptorPrototype else { return }
        let current = table.sortDescriptors.first
        table.sortDescriptors = [current?.key == prototype.key ? NSSortDescriptor(key: prototype.key, ascending: !(current?.ascending ?? true)) : prototype]
    }
    var testFolders: [String] { entries.filter(\.isFolder).map(\.name) }
    var testModel: FolderModel { model }
    var testSelectedNames: [String] { table.selectedRowIndexes.filter { $0 < entries.count }.map { entries[$0].name } }
    var testTopRow: Int { Int(top) }
    /// The row drawn just beneath the column headers, found by position on screen rather than
    /// from the scroll offset, so it can check that offset.
    var testRowUnderHeader: Int {
        let header = table.headerView?.frame.height ?? 0
        return table.row(at: table.convert(NSPoint(x: 40, y: bounds.maxY - header - 8), from: self))
    }

    func testSelect(_ names: Set<String>) {
        table.deselectAll(nil)
        select(names)
    }

    func testScroll(toRow row: Int) { scroll(toTop: Double(row)) }
}
