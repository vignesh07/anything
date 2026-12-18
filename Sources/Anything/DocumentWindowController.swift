import AppKit
import Shared

enum Mode: Int {
    case preview, text, hex
}

/// One window per file. It opens the file read-only, passes the descriptor to
/// the renderer, and from then on only ever displays what the renderer returns.
final class DocumentWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    static var all: [DocumentWindowController] = []
    private static let modeItem = NSToolbarItem.Identifier("mode")
    private static let searchItem = NSToolbarItem.Identifier("search")

    /// The file or folder on screen. In a folder browser this changes as you navigate.
    private(set) var url: URL
    private var sidebar: FolderSidebar?
    private let sidebarHost = NSView()
    private var sidebarWidth: NSLayoutConstraint?
    private static let sidebarDefaultWidth: CGFloat = 240
    private var docID = 0
    private var info: DocInfo?
    private var mode = Mode.hex
    private var generation = 0
    private var resets: [Date] = []
    /// The user agreed to web rendering for this window only.
    private var webAllowedOnce = false
    /// A cloud-only file the user agreed to download by opening it.
    private var downloadApproved: URL?
    /// Process age when a view first reported real content; measured only for `-Dump`.
    private var firstContent: Double?
    private let shield = NSButton()
    private let container = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var content: NSView?
    private let modeControl = NSSegmentedControl(
        labels: ["Preview", "Text", "Hex"], trackingMode: .selectOne, target: nil, action: nil)
    private let search = NSSearchToolbarItem(itemIdentifier: DocumentWindowController.searchItem)

    init(url: URL) {
        self.url = url
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init(window: window)
        window.delegate = self
        window.title = url.lastPathComponent
        window.representedURL = url
        window.minSize = NSSize(width: 480, height: 320)
        window.tabbingIdentifier = "document"
        window.tabbingMode = .preferred
        window.tab.title = url.lastPathComponent
        window.isRestorable = false
        window.toolbarStyle = .unified
        window.center()
        window.setFrameAutosaveName("Document")

        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.segmentStyle = .separated
        for i in 0..<3 { modeControl.setWidth(72, forSegment: i) }
        search.searchField.placeholderString = "Find"
        search.searchField.target = self
        search.searchField.action = #selector(findNext(_:))
        search.searchField.sendsWholeSearchString = true

        let toolbar = NSToolbar(identifier: "document")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [Self.modeItem]
        window.toolbar = toolbar

        let root = DropView(frame: window.contentLayoutRect)
        let bar = NSView()
        let divider = NSBox()
        divider.boxType = .separator
        shield.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: "Sandboxed")
        shield.action = #selector(AppDelegate.verifySandbox(_:))
        shield.title = "Sandboxed"
        shield.imagePosition = .imageLeading
        shield.isBordered = false
        shield.font = .systemFont(ofSize: 11)
        shield.contentTintColor = .secondaryLabelColor
        shield.toolTip = "This file is parsed in a separate process with no network or disk access. Click to verify."
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [container, bar, divider, statusLabel, shield, sidebarHost] { v.translatesAutoresizingMaskIntoConstraints = false }
        root.addSubview(sidebarHost)
        let width = sidebarHost.widthAnchor.constraint(equalToConstant: 0)
        sidebarWidth = width
        root.addSubview(container)
        root.addSubview(bar)
        bar.addSubview(divider)
        bar.addSubview(statusLabel)
        bar.addSubview(shield)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: root.topAnchor),
            sidebarHost.topAnchor.constraint(equalTo: root.topAnchor),
            sidebarHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebarHost.bottomAnchor.constraint(equalTo: bar.topAnchor),
            width,
            container.leadingAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 26),
            divider.topAnchor.constraint(equalTo: bar.topAnchor),
            divider.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            statusLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: shield.leadingAnchor, constant: -12),
            shield.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            shield.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        window.contentView = root

        NotificationCenter.default.addObserver(
            self, selector: #selector(rendererReset), name: Renderer.didReset, object: nil)
        Self.all.append(self)
        load()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// HTML and SVG can only be drawn by the web engine, which is the weaker of the two sandboxes.
    private var needsWebEngine: Bool { info?.preview == "html" || info?.preview == "svg" }

    /// Whether the file has a richer view than text or hex.
    private var hasPreview: Bool {
        guard let info else { return false }
        if needsWebEngine { return WebRendering.current != .never }
        return ["image", "pdf", "archive", "media"].contains(info.kind) || info.preview != nil
    }

    /// The status bar always says which sandbox is handling the file on screen.
    private func showTier(web: Bool) {
        shield.title = web ? "Web sandbox" : "Sandboxed"
        shield.image = NSImage(systemSymbolName: web ? "globe" : "lock.shield", accessibilityDescription: shield.title)
        shield.toolTip = web
            ? "Drawn by the system web engine in its own sandbox, with JavaScript off and network loads blocked. This is weaker than the strict sandbox used for everything else."
            : "This file is parsed in a separate process with no network or disk access. Click to verify."
    }

    private func askToRender() {
        let once = NSButton(title: "Render Once", target: self, action: #selector(renderOnce))
        // Deliberately no default key: a stray Return must never grant consent.
        let always = NSButton(title: "Always Render", target: self, action: #selector(renderAlways))
        for b in [once, always] {
            b.bezelStyle = .rounded
            b.controlSize = .large
        }
        install(MessageView(
            symbol: "globe", title: "Render this page?",
            detail: "Pages are drawn by the system web engine in its own sandbox, with JavaScript off and all network loads blocked. That is a weaker guarantee than the strict sandbox used for everything else, so it is your call. Text shows the source without it.",
            buttons: [once, always]))
        statusLabel.stringValue = "Not rendered  ·  Nothing from this file has reached the web engine"
    }

    // Test support
    var testContent: NSView? { content }
    var testSidebar: FolderSidebar? { sidebar }
    var testAfterSend: (() -> Void)?

    /// Seconds since this process was created, from the kernel's own record of when that was.
    private static func processAge() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let started = info.kp_proc.p_starttime
        return Date().timeIntervalSince1970 - (Double(started.tv_sec) + Double(started.tv_usec) / 1e6)
    }

    private func dump() {
        var lines = ["launch to first content: \(firstContent.map { String(format: "%.0f ms", $0 * 1000) } ?? "never")","file: \(url.lastPathComponent)", "type: \(window?.subtitle ?? "")",
                     "view: \(content.map { String(describing: type(of: $0)) } ?? "none")",
                     "status: \(statusLabel.stringValue)", "badge: \(shield.title)"]
        if let rich = content as? MarkdownContentView { lines.append("text: " + rich.testString.prefix(600).replacingOccurrences(of: "\n", with: " ⏎ ")) }
        if let json = content as? JSONContentView { lines.append("rows: \(json.testRowCount)") }
        if let media = content as? MediaContentView { lines.append("media: \(media.testState)") }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("dump-\(url.lastPathComponent).txt")
        try? lines.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
    }

    @objc func renderOnce() {
        webAllowedOnce = true
        show(.preview)
    }

    @objc private func renderAlways() {
        WebRendering.current = .always
        show(.preview)
    }

    // MARK: Loading

    private func load() {
        generation += 1
        let gen = generation
        docID = 0
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return showMessage("questionmark.folder", "File not found", url.path)
        }
        if isDirectory.boolValue {
            // A folder is listed by the app; nothing in it is opened until asked for.
            // The first folder opened becomes the root of a browser: tree on the left, selection on the right.
            if sidebar == nil { attachSidebar(root: url) }
            let status: (String) -> Void = { [weak self] in self?.statusLabel.stringValue = $0 }
            let listing = FolderContentView(url: url, status: status)
            listing.onOpen = { [weak self] target in self?.navigate(to: target) }
            install(listing)
            window?.subtitle = "Folder"
            showTier(web: false)
            modeControl.selectedSegment = -1
            for i in 0..<3 { modeControl.setEnabled(false, forSegment: i) }
            return
        }
        // A cloud file that is not on this Mac yet downloads when opened, possibly gigabytes.
        // Browsing past one must not trigger that, so it waits for an explicit click.
        var st = stat()
        if stat(url.path, &st) == 0, st.st_flags & UInt32(SF_DATALESS) != 0, downloadApproved != url {
            let button = NSButton(title: "Download and Open", target: self, action: #selector(approveDownload))
            button.bezelStyle = .rounded
            button.controlSize = .large
            install(MessageView(symbol: "icloud.and.arrow.down", title: "This file is in the cloud",
                                detail: "It has not been downloaded to this Mac. Opening it will fetch \(byteString(Int64(st.st_size))).",
                                buttons: [button]))
            window?.subtitle = "Not downloaded"
            statusLabel.stringValue = ""
            for i in 0..<3 { modeControl.setEnabled(false, forSegment: i) }
            return
        }
        // Opening can block (a slow disk, a network volume, a download), so it never happens on the main thread.
        let target = url
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try FileHandle(forReadingFrom: target) }
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                switch result {
                case .success(let handle): self.send(handle, gen: gen)
                case .failure(let error): self.showMessage("lock", "Can’t open this file", error.localizedDescription)
                }
            }
        }
    }

    @objc private func approveDownload() {
        downloadApproved = url
        load()
    }

    private func send(_ handle: FileHandle, gen: Int) {
        let proxy = Renderer.shared.proxy { [weak self] in
            guard let self, gen == self.generation, self.docID == 0 else { return }
            self.showMessage("exclamationmark.triangle", "The renderer stopped", "It could not open this file. The app itself is unaffected.")
        }
        proxy.open(handle, name: url.lastPathComponent) { [weak self] id, data, error in
            DispatchQueue.main.async {
                // The window moved on (another file, or closed) while this one was opening. The renderer
                // still opened it, so it must be told to let go, or the mapping and its index thread leak.
                guard let self, gen == self.generation else {
                    if id != 0 { Renderer.shared.proxy.close(id) }
                    return
                }
                guard id != 0, let data, let info = try? JSONDecoder().decode(DocInfo.self, from: data) else {
                    return self.showMessage("exclamationmark.triangle", "Can’t read this file", error ?? "Unknown error")
                }
                self.docID = id
                self.info = info
                self.window?.subtitle = "\(info.typeName) — \(byteString(info.size))"
                self.modeControl.setEnabled(self.hasPreview, forSegment: Mode.preview.rawValue)
                self.show(self.hasPreview ? .preview : info.kind == "text" ? .text : .hex)
                // `-Dump 1` writes what the window ends up showing to the app's own temporary
                // folder, so a file opened the normal way can be checked without a screen.
                if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["Dump"] != nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.dump() }
                }
                // `-Find <text>` on the command line opens straight to the first match.
                if let query = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["Find"] as? String {
                    self.search.searchField.stringValue = query
                    self.findNext(nil)
                }
            }
        }
        // Test seam: runs once, right after the request leaves and before its reply can arrive.
        let hook = testAfterSend
        testAfterSend = nil
        hook?()
    }

    private func attachSidebar(root: URL) {
        let tree = FolderSidebar(root: root) { [weak self] target, _ in self?.navigate(to: target) }
        tree.frame = sidebarHost.bounds
        tree.autoresizingMask = [.width, .height]
        sidebarHost.addSubview(tree)
        sidebar = tree
        sidebarWidth?.constant = Self.sidebarDefaultWidth
    }

    /// Shows another file or folder in this window, releasing the one that was open.
    func navigate(to target: URL) {
        guard target != url else { return }
        if docID != 0 { Renderer.shared.proxy.close(docID) }
        url = target
        info = nil
        webAllowedOnce = false
        firstContent = nil
        resets = []
        window?.title = target.lastPathComponent
        window?.representedURL = target
        window?.tab.title = target.lastPathComponent
        sidebar?.reveal(target)
        load()
    }

    @objc func toggleSidebar(_ sender: Any?) {
        guard sidebar != nil, let width = sidebarWidth else { return }
        width.constant = width.constant > 0 ? 0 : Self.sidebarDefaultWidth
        sidebarHost.isHidden = width.constant == 0
    }

    private func install(_ view: NSView) {
        content?.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        content = view
        // When the sidebar has the keyboard, it keeps it: arrowing through files must not lose focus.
        let inSidebar = (window?.firstResponder as? NSView)?.isDescendant(of: sidebarHost) ?? false
        if !inSidebar { window?.makeFirstResponder(view) }
    }

    private func showMessage(_ symbol: String, _ title: String, _ detail: String) {
        install(MessageView(symbol: symbol, title: title, detail: detail))
        statusLabel.stringValue = ""
        for i in 0..<3 { modeControl.setEnabled(false, forSegment: i) }
    }

    private func show(_ newMode: Mode) {
        guard let info, docID != 0 else { return }
        mode = newMode
        modeControl.selectedSegment = newMode.rawValue
        modeControl.setEnabled(true, forSegment: Mode.text.rawValue)
        modeControl.setEnabled(true, forSegment: Mode.hex.rawValue)
        let note = info.note
        let status: (String) -> Void = { [weak self] text in
            self?.statusLabel.stringValue = note.map { "\(text)  ·  \($0)" } ?? text
            // Placeholder states end with an ellipsis; anything else means content is on screen.
            if let self, self.firstContent == nil, !text.isEmpty, !text.hasSuffix("…") { self.firstContent = Self.processAge() }
        }
        showTier(web: false)
        if newMode == .preview, needsWebEngine {
            guard WebRendering.current != .never else { return show(.text) }
            guard WebRendering.current == .always || webAllowedOnce else { return askToRender() }
            showTier(web: true)
        }
        switch (newMode, info.preview ?? info.kind) {
        case (.preview, "media"):
            install(MediaContentView(doc: docID, typeName: info.typeName, status: status))
        case (.preview, "table"):
            install(TableContentView(doc: docID, status: status))
        case (.preview, "json"):
            install(JSONContentView(doc: docID, status: status))
        case (.preview, "markdown"), (.preview, "docx"), (.preview, "pptx"):
            install(MarkdownContentView(doc: docID, kind: info.preview ?? "markdown", status: status))
        case (.preview, "html"), (.preview, "svg"):
            install(WebContentView(doc: docID, fileSize: info.size, svg: info.preview == "svg", status: status))
        case (.preview, "image"):
            install(ImageContentView(doc: docID, width: info.pixelWidth ?? 1, height: info.pixelHeight ?? 1, status: status))
        case (.preview, "pdf"):
            install(PDFContentView(doc: docID, pageSizes: info.pageSizes ?? [], status: status))
        case (.preview, "archive"):
            install(ArchiveContentView(doc: docID, status: status))
        case (.text, _):
            install(TextRowsView(doc: docID, fileSize: info.size, status: status))
        default:
            mode = .hex
            modeControl.selectedSegment = Mode.hex.rawValue
            install(HexRowsView(doc: docID, fileSize: info.size, status: status))
        }
    }

    /// The renderer died, most likely on a malformed file. Reopen, but give up
    /// if it keeps dying so one bad file cannot spin forever.
    @objc private func rendererReset() {
        resets = resets.filter { $0.timeIntervalSinceNow > -10 } + [Date()]
        if resets.count > 3 {
            generation += 1
            docID = 0
            return showMessage(
                "exclamationmark.shield", "This file keeps crashing the renderer",
                "The crash was contained in the sandbox. Nothing outside it was affected.")
        }
        // macOS waits several seconds before restarting a crashed helper. Say so, rather than
        // leaving a window that looks alive but cannot load anything; `load` replaces this.
        showMessage("arrow.clockwise", "Restarting the renderer",
                    "It stopped while reading a file. The crash stayed inside the sandbox, and this window will reload by itself in a few seconds.")
        load()
    }

    // MARK: Actions

    @objc private func modeChanged() {
        show(Mode(rawValue: modeControl.selectedSegment) ?? .hex)
    }

    @objc func showPreview(_ sender: Any?) { show(.preview) }
    @objc func showText(_ sender: Any?) { show(.text) }
    @objc func showHex(_ sender: Any?) { show(.hex) }

    @objc func focusSearch(_ sender: Any?) {
        window?.makeFirstResponder(search.searchField)
    }

    @objc func findNext(_ sender: Any?) { find(backwards: false) }
    @objc func findPrevious(_ sender: Any?) { find(backwards: true) }

    private func find(backwards: Bool) {
        let query = search.searchField.stringValue
        guard !query.isEmpty, info != nil, docID != 0 else { return }
        // Search runs over the file's bytes, so it needs the text or hex view.
        // Search works on bytes; leaving a playing video to do it would be a surprise.
        if content is MediaContentView { return NSSound.beep() }
        if !(content is Findable) { show(info?.kind == "text" ? .text : .hex) }
        (content as? Findable)?.find(query, backwards: backwards)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let ready = info != nil && docID != 0
        switch item.action {
        case #selector(toggleSidebar(_:)):
            item.title = (sidebarWidth?.constant ?? 0) > 0 ? "Hide Sidebar" : "Show Sidebar"
            return sidebar != nil
        case #selector(showPreview(_:)):
            item.state = mode == .preview && ready ? .on : .off
            return ready && hasPreview
        case #selector(showText(_:)):
            item.state = mode == .text && ready ? .on : .off
            return ready
        case #selector(showHex(_:)):
            item.state = mode == .hex && ready ? .on : .off
            return ready
        default:
            return true
        }
    }

    // MARK: Window and toolbar

    func windowWillClose(_ notification: Notification) {
        generation += 1
        if docID != 0 { Renderer.shared.proxy.close(docID) }
        NotificationCenter.default.removeObserver(self)
        Self.all.removeAll { $0 === self }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.modeItem, .flexibleSpace, Self.searchItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.searchItem { return search }
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = modeControl
        item.label = "View"
        return item
    }
}
