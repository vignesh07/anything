import AppKit

/// A folder's contents. Only names, sizes and dates are read, by the app itself;
/// no file is opened until you double-click it, and then it goes to the renderer
/// like any other.
final class FolderContentView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let folder: URL
    /// Set when this listing is part of a browser: opening an item shows it in the same window.
    var onOpen: ((URL) -> Void)?
    private var entries: [DirEntry] = []
    private var all: [DirEntry] = []
    private var total = 0
    private var query = ""
    private let status: (String) -> Void
    private var watcher: DispatchSourceFileSystemObject?
    private var rescanPending = false
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let dates: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private let sizes = ByteCountFormatter()

    init(url: URL, status: @escaping (String) -> Void) {
        folder = url
        self.status = status
        super.init(frame: .zero)
        sizes.countStyle = .file
        for (id, title, width) in [("name", "Name", 420.0), ("kind", "Kind", 190.0), ("size", "Size", 90.0), ("modified", "Modified", 170.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 60
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.style = .inset
        table.rowHeight = 26
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.target = self
        table.doubleAction = #selector(openSelected)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)
        status("Reading…")
        rescan()
        watch()
    }

    deinit { watcher?.cancel() }

    private func rescan() {
        let url = folder
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (list, total) = DirectoryScanner.scan(url)
            DispatchQueue.main.async {
                guard let self else { return }
                self.all = list
                self.total = total
                self.apply()
            }
        }
    }

    /// Keeps the listing current as files are added, removed or renamed, without polling:
    /// the kernel reports changes to the folder, and bursts are folded into one re-read.
    private func watch() {
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, !self.rescanPending else { return }
            self.rescanPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.rescanPending = false
                self?.rescan()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    /// Narrows the listing to names containing `text`, ignoring case.
    func filter(_ text: String) {
        guard text != query else { return }
        // Typing one more character can only narrow the result, so search what is already shown.
        let narrowing = !query.isEmpty && text.hasPrefix(query)
        query = text
        apply(from: narrowing ? entries : all)
    }

    private func apply(from source: [DirEntry]? = nil) {
        let selected = Set(table.selectedRowIndexes.filter { $0 < entries.count }.map { entries[$0].name })
        if query.isEmpty {
            entries = all
        } else {
            entries = DirectoryScanner.filter(source ?? all, query: query)
        }
        table.reloadData()
        // Keep the selection on the same files across a refresh.
        if !selected.isEmpty {
            table.selectRowIndexes(IndexSet(entries.indices.filter { selected.contains(entries[$0].name) }), byExtendingSelection: false)
        }
        let more = total > all.count ? "  ·  showing the first \(grouped(all.count))" : ""
        let count = query.isEmpty ? "\(grouped(total)) \(total == 1 ? "item" : "items")" : "\(grouped(entries.count)) of \(grouped(total)) match “\(query)”"
        status("\(count)\(more)  ·  Double-click to open")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { window?.makeFirstResponder(table) ?? false }

    override func layout() {
        super.layout()
        scroll.frame = bounds
    }

    @objc private func openSelected() {
        let rows = table.clickedRow >= 0 && !table.selectedRowIndexes.contains(table.clickedRow)
            ? IndexSet(integer: table.clickedRow) : table.selectedRowIndexes
        let urls = rows.filter { $0 < entries.count }.map { folder.appendingPathComponent(entries[$0].name) }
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
    var testNames: [String] { entries.map(\.name) }
    var testFolders: [String] { entries.filter(\.isFolder).map(\.name) }
}
