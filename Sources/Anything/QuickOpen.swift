import AppKit

/// Every file under a folder, by its path from that folder, for finding one by a few letters of
/// its name. Only names are read: no file is opened to build this.
final class TreeIndex {
    let root: URL
    /// Paths from the root, lower-cased where they are ASCII, end to end; `starts[i]` is where the i-th begins.
    private(set) var folded: [UInt8] = []
    private(set) var plain: [UInt8] = []
    private(set) var starts: [Int32] = [0]
    /// True if the tree held more than was read.
    private(set) var isPartial = false
    var count: Int { starts.count - 1 }

    static let limit = 400_000

    init(root: URL) { self.root = root }

    /// Walks the tree breadth first, so that when a tree is too large to read whole it is the
    /// deepest files that are left out. A folder reached twice, as through a link to one of its
    /// own parents, is read once.
    func build(isCancelled: () -> Bool = { false }) {
        var seen = Set<[UInt64]>()
        var queue: [(url: URL, prefix: String)] = [(root, "")]
        var next = 0
        while next < queue.count, !isCancelled() {
            let (folder, prefix) = queue[next]
            next += 1
            var st = stat()
            guard stat(folder.path, &st) == 0, seen.insert([UInt64(bitPattern: Int64(st.st_dev)), UInt64(st.st_ino)]).inserted else { continue }
            for entry in DirectoryScanner.scan(folder, limit: 100_000).entries {
                let path = prefix + entry.name
                if entry.isFolder {
                    if queue.count < 50_000 { queue.append((folder.appendingPathComponent(entry.name), path + "/")) }
                    continue
                }
                guard count < Self.limit else { isPartial = true; return }
                for byte in path.utf8 {
                    plain.append(byte)
                    folded.append(byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte)
                }
                starts.append(Int32(plain.count))
            }
        }
    }

    func path(_ index: Int) -> String {
        String(decoding: plain[Int(starts[index])..<Int(starts[index + 1])], as: UTF8.self)
    }

    /// The best matches for what was typed, best first. Letters must appear in order, not
    /// together: "dwc" finds DocumentWindowController. A match is better for being in the file's
    /// name than in the folders above it, for starting a word, for running on unbroken, and for
    /// being in a short path.
    func matches(_ typed: String, limit: Int = 60, isCancelled: () -> Bool = { false }) -> [Int] {
        let query = typed.utf8.filter { $0 != 0x20 }.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }
        guard !query.isEmpty, count > 0 else { return [] }
        var best: [(score: Int, index: Int)] = []
        var floor = Int.min
        folded.withUnsafeBufferPointer { bytes in
            for index in 0..<count {
                if index & 0xFFF == 0, isCancelled() { return }
                let start = Int(starts[index]), end = Int(starts[index + 1])
                guard end - start >= query.count else { continue }
                var name = start
                var i = end - 1
                while i >= start { if bytes[i] == 0x2F { name = i + 1; break }; i -= 1 }
                // In the name alone if it can be, otherwise anywhere along the path.
                var score = Self.score(bytes, name, end, query)
                if let inName = score {
                    score = inName + 300
                } else {
                    score = Self.score(bytes, start, end, query)
                }
                guard var total = score else { continue }
                total -= (end - start) / 4
                guard best.count < limit || total > floor else { continue }
                best.append((total, index))
                if best.count > limit * 4 {
                    best.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
                    best.removeLast(best.count - limit)
                    floor = best.last?.score ?? .min
                }
            }
        }
        best.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        return best.prefix(limit).map(\.index)
    }

    /// How well `query` is found, in order, in `bytes[from..<to]`; nil if it is not. Each letter is
    /// taken at the first place it can be, which is not always the best place but is the same
    /// every time and costs one pass.
    private static func score(_ bytes: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int, _ query: [UInt8]) -> Int? {
        // What was typed, found whole, is worth more than the same letters found apart: "notes"
        // means window-notes before it means documeNtwindOwconTrollEr.Swift.
        let n = query.count
        if n > 1, to - from >= n {
            var bestWhole = -1
            var i = from
            while i <= to - n {
                if bytes[i] == query[0] {
                    var k = 1
                    while k < n, bytes[i + k] == query[k] { k += 1 }
                    if k == n {
                        let before = i > from ? bytes[i - 1] : 0x2F
                        let startsWord = before == 0x2F || before == 0x20 || before == 0x2D || before == 0x5F || before == 0x2E
                        bestWhole = max(bestWhole, 400 + 10 * n + (startsWord ? 60 : 0) + (i == from ? 60 : 0))
                        if startsWord { break }
                    }
                }
                i += 1
            }
            if bestWhole >= 0 { return bestWhole }
        }
        var at = from, total = 0, run = 0, last = -2
        for wanted in query {
            while at < to, bytes[at] != wanted { at += 1 }
            guard at < to else { return nil }
            let before = at > from ? bytes[at - 1] : 0x2F
            let startsWord = before == 0x2F || before == 0x20 || before == 0x2D || before == 0x5F || before == 0x2E
            run = at == last + 1 ? run + 1 : 1
            total += 10 + (startsWord ? 30 : 0) + (at == from ? 40 : 0) + min(run, 6) * 4
            last = at
            at += 1
        }
        return total
    }
}

/// The small window ⌘P opens over a document window: a field, and the files it finds.
final class QuickOpenPanel: NSPanel, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let field = NSTextField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let note = NSTextField(labelWithString: "")
    private var index: TreeIndex
    private var results: [Int] = []
    private var generation = 0
    private let work = DispatchQueue(label: "app.anything.quick-open", qos: .userInitiated)
    private let onChoose: (URL) -> Void

    init(index: TreeIndex, onChoose: @escaping (URL) -> Void) {
        self.index = index
        self.onChoose = onChoose
        super.init(contentRect: NSRect(x: 0, y: 0, width: 620, height: 380), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        let glass = NSVisualEffectView(frame: contentLayoutRect)
        glass.material = .popover
        glass.state = .active
        glass.autoresizingMask = [.width, .height]
        contentView = glass

        field.placeholderString = "Go to a file by name"
        field.font = .systemFont(ofSize: 20, weight: .regular)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.frame = NSRect(x: 20, y: 380 - 54, width: 580, height: 30)
        field.autoresizingMask = [.width, .minYMargin]
        glass.addSubview(field)

        let line = NSBox(frame: NSRect(x: 0, y: 380 - 64, width: 620, height: 1))
        line.boxType = .separator
        line.autoresizingMask = [.width, .minYMargin]
        glass.addSubview(line)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        column.width = 600
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 40
        table.style = .inset
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(choose)
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.frame = NSRect(x: 0, y: 26, width: 620, height: 380 - 64 - 26)
        scroll.autoresizingMask = [.width, .height]
        glass.addSubview(scroll)

        note.font = .systemFont(ofSize: 11)
        note.textColor = .tertiaryLabelColor
        note.frame = NSRect(x: 20, y: 6, width: 580, height: 16)
        note.autoresizingMask = [.width, .maxYMargin]
        glass.addSubview(note)
        say()
    }

    override var canBecomeKey: Bool { true }

    /// A tree read afresh takes the place of the one being searched, and the search is run again.
    func use(_ fresh: TreeIndex) {
        index = fresh
        say()
        search()
    }

    private func say() {
        let count = index.count
        note.stringValue = count == 0 ? "Reading the folder…"
            : "\(grouped(count)) files under \(index.root.lastPathComponent)" + (index.isPartial ? ", the first that were found" : "")
    }

    func controlTextDidChange(_ notification: Notification) { search() }

    private func search() {
        generation += 1
        let mine = generation, typed = field.stringValue, index = index
        work.async { [weak self] in
            let found = index.matches(typed) { self?.generation != mine }
            DispatchQueue.main.async {
                guard let self, self.generation == mine else { return }
                self.results = found
                self.table.reloadData()
                if !found.isEmpty { self.table.selectRowIndexes([0], byExtendingSelection: false) }
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.insertNewline(_:)): choose()
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        default: return false
        }
        return true
    }

    private func move(_ by: Int) {
        guard !results.isEmpty else { return }
        let row = min(max(0, table.selectedRow + by), results.count - 1)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func choose() {
        let row = table.selectedRow
        guard row >= 0, row < results.count else { return }
        let url = index.root.appendingPathComponent(index.path(results[row]))
        dismiss()
        onChoose(url)
    }

    func dismiss() {
        generation += 1
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let made = NSTableCellView()
            made.identifier = id
            let name = NSTextField(labelWithString: ""), folder = NSTextField(labelWithString: "")
            name.font = .systemFont(ofSize: 13, weight: .medium)
            name.lineBreakMode = .byTruncatingMiddle
            folder.font = .systemFont(ofSize: 11)
            folder.textColor = .secondaryLabelColor
            folder.lineBreakMode = .byTruncatingHead
            name.frame = NSRect(x: 8, y: 20, width: 560, height: 17)
            folder.frame = NSRect(x: 8, y: 4, width: 560, height: 14)
            name.autoresizingMask = [.width]
            folder.autoresizingMask = [.width]
            folder.tag = 2
            made.addSubview(name)
            made.addSubview(folder)
            made.textField = name
            return made
        }()
        let path = index.path(results[row]) as NSString
        cell.textField?.stringValue = path.lastPathComponent
        (cell.viewWithTag(2) as? NSTextField)?.stringValue = path.deletingLastPathComponent.isEmpty ? index.root.lastPathComponent : path.deletingLastPathComponent
        return cell
    }

    // Test support
    var testResults: [String] { results.map(index.path) }
    func testType(_ text: String) {
        field.stringValue = text
        search()
    }
    func testChoose(row: Int) {
        table.selectRowIndexes([row], byExtendingSelection: false)
        choose()
    }
    var testNote: String { note.stringValue }
}
