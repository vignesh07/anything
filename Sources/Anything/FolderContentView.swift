import AppKit

/// A folder's contents. Only names, sizes and dates are read, by the app itself;
/// no file is opened until you double-click it, and then it goes to the renderer
/// like any other.
final class FolderContentView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private struct Entry {
        let url: URL
        let name: String
        let isFolder: Bool
        let size: Int64
        let modified: Date?
        let kind: String
    }

    private static let limit = 50_000
    /// Set when this listing is part of a browser: opening an item shows it in the same window.
    var onOpen: ((URL) -> Void)?
    private var entries: [Entry] = []
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let dates: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    init(url: URL, status: @escaping (String) -> Void) {
        super.init(frame: .zero)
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
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .localizedTypeDescriptionKey]
            let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            var list = urls.prefix(Self.limit).map { u -> Entry in
                let v = try? u.resourceValues(forKeys: Set(keys))
                // A package (an app, a Pages bundle) is one thing to the user, not a folder to dig through.
                let folder = (v?.isDirectory ?? false) && !(v?.isPackage ?? false)
                return Entry(url: u, name: u.lastPathComponent, isFolder: folder, size: Int64(v?.fileSize ?? 0),
                             modified: v?.contentModificationDate, kind: v?.localizedTypeDescription ?? "")
            }
            list.sort { $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async {
                guard let self else { return }
                self.entries = list
                self.table.reloadData()
                let more = urls.count > Self.limit ? "  ·  showing the first \(grouped(Self.limit))" : ""
                status("\(grouped(urls.count)) \(urls.count == 1 ? "item" : "items")\(more)  ·  Double-click to open")
            }
        }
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
        let urls = rows.filter { $0 < entries.count }.map { entries[$0].url }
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
            cell.imageView?.image = NSImage(systemSymbolName: e.isFolder ? "folder.fill" : "doc", accessibilityDescription: nil)
            cell.imageView?.contentTintColor = e.isFolder ? .systemBlue : .secondaryLabelColor
        case "kind": cell.textField?.stringValue = e.kind
        case "size": cell.textField?.stringValue = e.isFolder ? "—" : byteString(e.size)
        default: cell.textField?.stringValue = e.modified.map(dates.string) ?? ""
        }
        return cell
    }

    // Test support
    var testNames: [String] { entries.map(\.name) }
}
