import AppKit
import Shared

/// Where a window is: a file or folder on disk, and optionally a path of members leading
/// into archives inside it (each one opened from the one before).
struct Location: Equatable {
    var url: URL
    var members: [String] = []

    var name: String { members.last.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent }
}

enum Mode: Int {
    case preview, text, hex
}

/// How a folder is shown: as a list of names, or as a grid of thumbnails.
enum FolderMode {
    case list, grid
}

/// One window per file. It opens the file read-only, passes the descriptor to
/// the renderer, and from then on only ever displays what the renderer returns.
final class DocumentWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation, NSSearchFieldDelegate, NSDraggingDestination {
    static var all: [DocumentWindowController] = []
    private static let modeItem = NSToolbarItem.Identifier("mode")
    private static let searchItem = NSToolbarItem.Identifier("search")

    /// The file or folder on screen. In a folder browser this changes as you navigate.
    private(set) var location: Location
    var url: URL { location.url }
    private var backStack: [Location] = []
    private var forwardStack: [Location] = []
    private let navControl = NSSegmentedControl(
        images: [NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")!,
                 NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Forward")!],
        trackingMode: .momentary, target: nil, action: nil)
    private static let navItem = NSToolbarItem.Identifier("nav")
    private var sidebar: FolderSidebar?
    private let sidebarHost = NSView()
    private var sidebarWidth: NSLayoutConstraint?
    private let sidebarEdge = SidebarEdge()
    /// How narrow and how wide the sidebar may be dragged, and how much the file beside it always keeps.
    private static let sidebarWidths: ClosedRange<CGFloat> = 160...480
    private static let contentMinimum: CGFloat = 280
    /// The width the user last dragged a sidebar to, in any window; 240 until they have.
    private static var sidebarPreferredWidth: CGFloat {
        let saved = CGFloat(UserDefaults.standard.double(forKey: "SidebarWidth"))
        return saved > 0 ? min(max(saved, sidebarWidths.lowerBound), sidebarWidths.upperBound) : 240
    }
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
    private let pathBar = PathBar()
    private var pathBarHeight: NSLayoutConstraint?
    static var showsPathBar: Bool {
        get { UserDefaults.standard.object(forKey: "ShowPathBar") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ShowPathBar") }
    }
    private var content: NSView?
    private var dropTarget: DropView?
    private let modeControl = NSSegmentedControl(
        labels: ["Preview", "Text", "Hex"], trackingMode: .selectOne, target: nil, action: nil)
    private let search = NSSearchToolbarItem(itemIdentifier: DocumentWindowController.searchItem)

    /// Where a window with nothing open is: nowhere on disk.
    enum Start {
        static let url = URL(fileURLWithPath: "/dev/null")
        static let title = "Anything"
    }

    var isStart: Bool { location.url == Start.url }
    private var name: String { isStart ? Start.title : location.name }

    /// Access to places reached through a bookmark, held for as long as the window is open.
    private var access: [ScopedAccess] = []

    func hold(_ scope: ScopedAccess?) {
        if let scope { access.append(scope) }
    }

    /// With no address, the window opens with nothing in it: see `showStart`.
    init(url: URL?) {
        location = Location(url: url ?? Start.url)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init(window: window)
        Trace.mark("window made")
        // A file starts on its way to a renderer now, while the rest of the window is put together:
        // the answer cannot be acted on before this returns, and by then there is somewhere to show it.
        if !isStart { load() }
        window.delegate = self
        window.title = name
        window.representedURL = url
        window.minSize = NSSize(width: 480, height: 320)
        window.tabbingIdentifier = "document"
        window.tabbingMode = .preferred
        window.tab.title = name
        window.isRestorable = false
        window.toolbarStyle = .unified
        window.center()
        window.setFrameAutosaveName("Document")
        Trace.mark("window configured")

        navControl.target = self
        navControl.action = #selector(navClicked)
        navControl.segmentStyle = .separated
        navControl.setEnabled(false, forSegment: 0)
        navControl.setEnabled(false, forSegment: 1)
        search.searchField.delegate = self
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.segmentStyle = .separated
        for i in 0..<3 { modeControl.setWidth(72, forSegment: i) }
        search.searchField.placeholderString = "Find"
        search.searchField.target = self
        search.searchField.action = #selector(findNext(_:))
        search.searchField.sendsWholeSearchString = true

        Trace.mark("controls configured")
        let toolbar = NSToolbar(identifier: "document")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [Self.modeItem]
        window.toolbar = toolbar
        Trace.mark("toolbar attached")

        let root = DropView(frame: window.contentLayoutRect)
        dropTarget = root
        // The toolbar and the title bar are not inside the content view. Registered itself, the
        // window is asked about a drag that no view of its own takes, and it asks its delegate.
        window.registerForDraggedTypes([.fileURL])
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
        for v in [container, bar, divider, statusLabel, shield, sidebarHost, pathBar] { v.translatesAutoresizingMaskIntoConstraints = false }
        root.addSubview(pathBar)
        pathBar.onChoose = { [weak self] index in self?.goToPathStep(index) }
        let pathHeight = pathBar.heightAnchor.constraint(equalToConstant: Self.showsPathBar ? PathBar.height : 0)
        pathBarHeight = pathHeight
        pathBar.isHidden = !Self.showsPathBar
        root.addSubview(sidebarHost)
        let width = sidebarHost.widthAnchor.constraint(equalToConstant: 0)
        sidebarWidth = width
        root.addSubview(container)
        container.menu = makeContentMenu()
        root.addSubview(bar)
        // Over the line between the two, and a little to either side of it, so there is something to catch.
        sidebarEdge.translatesAutoresizingMaskIntoConstraints = false
        sidebarEdge.isHidden = true
        root.addSubview(sidebarEdge)
        var widthAtGrab: CGFloat = 0
        sidebarEdge.onGrab = { [weak self] in widthAtGrab = self?.sidebarWidth?.constant ?? 0 }
        sidebarEdge.onDrag = { [weak self] moved in self?.setSidebar(width: widthAtGrab + moved, byUser: true) }
        sidebarEdge.onRelease = { [weak self] in
            if let width = self?.sidebarWidth?.constant, width > 0 { UserDefaults.standard.set(Double(width), forKey: "SidebarWidth") }
        }
        bar.addSubview(divider)
        bar.addSubview(statusLabel)
        bar.addSubview(shield)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: root.topAnchor),
            sidebarHost.topAnchor.constraint(equalTo: root.topAnchor),
            sidebarHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebarHost.bottomAnchor.constraint(equalTo: pathBar.topAnchor),
            width,
            pathBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pathBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pathBar.bottomAnchor.constraint(equalTo: bar.topAnchor),
            pathHeight,
            sidebarEdge.centerXAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            sidebarEdge.widthAnchor.constraint(equalToConstant: 9),
            sidebarEdge.topAnchor.constraint(equalTo: root.topAnchor),
            sidebarEdge.bottomAnchor.constraint(equalTo: pathBar.topAnchor),
            container.leadingAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: pathBar.topAnchor),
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
        NotificationCenter.default.addObserver(
            self, selector: #selector(placesChanged), name: RecentPlaces.didChange, object: nil)
        Self.all.append(self)
        if isStart { load() }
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

    /// The control in the middle of the toolbar switches between the views of a file, or between
    /// the two ways of showing a folder.
    private func useModes(folder: Bool) {
        let labels = folder ? ["List", "Grid"] : ["Preview", "Text", "Hex"]
        guard modeLabels != labels else { return }
        modeControl.segmentCount = labels.count
        for (i, label) in labels.enumerated() {
            modeControl.setLabel(label, forSegment: i)
            modeControl.setWidth(72, forSegment: i)
            modeControl.setEnabled(folder, forSegment: i)
        }
        modeControl.selectedSegment = -1
        modeControl.sizeToFit()
    }

    private var modeLabels: [String] { (0..<modeControl.segmentCount).map { modeControl.label(forSegment: $0) ?? "" } }

    /// A message is on screen, which has only the one view.
    private func disableModes() {
        useModes(folder: false)
        modeControl.selectedSegment = -1
        for i in 0..<3 { modeControl.setEnabled(false, forSegment: i) }
    }

    /// What a view reports goes to the status bar, with a standing note about the file after it.
    private func statusSink(note: String? = nil) -> (String) -> Void {
        { [weak self] text in
            self?.statusLabel.stringValue = note.map { "\(text)  ·  \($0)" } ?? text
            // Placeholder states end with an ellipsis; anything else means content is on screen.
            if let self, self.firstContent == nil, !text.isEmpty, !text.hasSuffix("…") {
                self.firstContent = Self.processAge()
                Trace.mark("first content reported")
            }
        }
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
    var testDropTarget: DropView? { dropTarget }
    var testSidebar: FolderSidebar? { sidebar }
    var testSidebarEdge: NSView { sidebarEdge }
    var testSidebarWidth: CGFloat { sidebarHost.isHidden ? 0 : sidebarHost.frame.width }
    var testAfterSend: (() -> Void)?
    /// Stands in for the sandbox's answer to whether a folder can be read as things are.
    var testListable: ((URL) -> Bool)?
    /// Stands in for the user at the panel that asks for a folder: the folder chosen, or nil to cancel.
    var testAnswer: ((NSOpenPanel) -> URL?)?
    var testCanGoBack: Bool { !backStack.isEmpty }
    var testKeptCount: Int { kept.count }
    /// The kind of thing on show and how, for a report of a problem: "Camera RAW image, as ImageContentView". No name, no path.
    var kindOnShow: String? {
        guard !isStart else { return nil }
        let what = showsFolder ? "Folder" : info?.typeName ?? "File"
        return "\(what), as \(content.map { String(describing: type(of: $0)) } ?? "nothing")"
    }

    var testFolderModel: FolderModel? { folderModel }
    func stackingChanged() { folderModel?.restack() }
    func hiddenChanged() {
        folderModel?.rescan()
        sidebar?.reread(revealing: isStart ? nil : url)
    }

    /// What a command about "this file" means here: the files selected in a folder, or failing
    /// that the file or folder the window is showing. Nothing inside an archive, which has no place on disk.
    var subjects: [URL] {
        guard !isStart, location.members.isEmpty else { return [] }
        let names = (content as? FolderContentView)?.chosen ?? (content as? PhotoGridView)?.chosen ?? []
        return names.isEmpty || !showsFolder ? [url] : names.map { url.appendingPathComponent($0) }
    }

    // MARK: Going to a file by name

    private var tree: TreeIndex?
    private var quick: QuickOpenPanel?

    /// The folder whose files can be gone to by name: the one being browsed.
    private var quickRoot: URL? {
        if let sidebar, sidebar.isTree { return sidebar.root.url }
        return showsFolder && !isStart ? url : nil
    }

    /// Opens the field for going to any file under the folder being browsed. The tree is read
    /// again each time, in the background; what was read last time can be searched meanwhile.
    @objc func quickOpen(_ sender: Any?) {
        guard let root = quickRoot, let window else { return }
        quick?.dismiss()
        let known = tree?.root == root ? tree : nil
        let panel = QuickOpenPanel(index: known ?? TreeIndex(root: root)) { [weak self] url in self?.navigate(to: url) }
        quick = panel
        let fresh = TreeIndex(root: root)
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak panel] in
            fresh.build()
            DispatchQueue.main.async {
                self?.tree = fresh
                panel?.use(fresh)
            }
        }
        let frame = window.frame
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - panel.frame.height - 90))
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    /// Opens the field for searching inside every file under the folder being browsed.
    @objc func searchFiles(_ sender: Any?) {
        guard let root = quickRoot, let window else { return }
        quick?.dismiss()
        let known = tree?.root == root ? tree : nil
        let panel = QuickOpenPanel(index: known ?? TreeIndex(root: root), inside: true) { [weak self] url in self?.navigate(to: url) }
        // The file is opened at the text that was looked for.
        panel.onChooseMatch = { [weak self] url, typed in
            self?.findWhenOpened = typed
            self?.navigate(to: url)
        }
        quick = panel
        let fresh = TreeIndex(root: root)
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak panel] in
            fresh.build()
            DispatchQueue.main.async {
                self?.tree = fresh
                panel?.use(fresh)
            }
        }
        let frame = window.frame
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - panel.frame.height - 90))
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    /// Text to find in the next file opened, as when it was chosen from a search across files.
    private var findWhenOpened: String?

    var testQuick: QuickOpenPanel? { quick }

    /// The menu a right-click on a file gives, in the list and in the grid alike.
    static func fileMenu(open: Selector, openApart: Selector, target: AnyObject) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = true
        let first = menu.addItem(withTitle: "Open", action: open, keyEquivalent: "")
        first.target = target
        let apart = menu.addItem(withTitle: (NSApp.delegate as? AppDelegate)?.opensInTabs == false ? "Open in New Window" : "Open in New Tab", action: openApart, keyEquivalent: "")
        apart.target = target
        menu.addItem(.separator())
        // These two find the window's controller by themselves, which knows what is selected.
        menu.addItem(withTitle: "Reveal in Finder", action: #selector(revealInFinder(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Copy Path", action: #selector(copyPath(_:)), keyEquivalent: "")
        return menu
    }

    static var testRevealedLast: [URL] = []

    static func reveal(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        testRevealedLast = urls
        if !UITest.running { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    static func copyPaths(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        clipboard.clearContents()
        clipboard.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
    }

    @objc func revealInFinder(_ sender: Any?) {
        let urls = subjects
        if !urls.isEmpty { testRevealed = urls }
        Self.reveal(urls)
    }

    @objc func copyPath(_ sender: Any?) { Self.copyPaths(subjects) }

    /// A right-click on a file that is open, anywhere a view has no menu of its own.
    private func makeContentMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Reveal in Finder", action: #selector(revealInFinder(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy Path", action: #selector(copyPath(_:)), keyEquivalent: "").target = self
        return menu
    }

    var testContentMenuTitles: [String] { container.menu?.items.map(\.title) ?? [] }

    var testRevealed: [URL] = []
    func sortChanged() {
        // The place of the photo showing in its folder has changed with the order.
        photoIndex = nil
        folderModel?.resort()
    }
    var testBackCount: Int { backStack.count }
    /// When the last step through photos was asked for, and when any location was last gone to.
    private(set) var testStepBegan = 0.0
    var testSearchText: String { search.searchField.stringValue }
    var testStatus: String { statusLabel.stringValue }
    var testModeLabels: [String] { modeLabels }
    var testSelectedMode: Int { modeControl.selectedSegment }

    /// Clicks a segment of the mode control.
    func testChooseMode(_ segment: Int) {
        modeControl.selectedSegment = segment
        modeChanged()
    }

    /// Puts text in the search field and reports it as typing does.
    func testType(_ text: String) {
        search.searchField.stringValue = text
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search.searchField))
    }

    /// Closes the documents kept open for quick return, so a test can count what is truly in use.
    func testDropKept() {
        kept.forEach { Renderer.shared.proxy.close($0.id) }
        kept = []
    }
    var testDocument: Int { docID }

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
        var lines = ["launch to first content: \(firstContent.map { String(format: "%.0f ms", $0 * 1000) } ?? "never")","file: \(name)", "type: \(window?.subtitle ?? "")",
                     "view: \(content.map { String(describing: type(of: $0)) } ?? "none")",
                     "status: \(statusLabel.stringValue)", "badge: \(shield.title)"]
        if let rich = content as? MarkdownContentView { lines.append("text: " + rich.testString.prefix(600).replacingOccurrences(of: "\n", with: " ⏎ ")) }
        if let json = content as? JSONContentView { lines.append("rows: \(json.testRowCount)") }
        if let media = content as? MediaContentView { lines.append("media: \(media.testState)") }
        if let list = content as? FolderContentView { lines.append("rows: \(list.testNames.count)") }
        if let sidebar, !sidebarHost.isHidden { lines.append("sidebar: \(sidebar.testVisibleNames.joined(separator: ", "))") }
        if let grid = content as? PhotoGridView {
            lines.append("grid: \(grid.testSummary)")
            // A picture as well: whether a grid looks right cannot be read from a line of text.
            if let root = window?.contentView, let picture = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                root.cacheDisplay(in: root.bounds, to: picture)
                if let context = NSGraphicsContext(bitmapImageRep: picture) {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = context
                    // Thumbnails are layers, which a picture taken off screen leaves out; the grid draws them in.
                    let origin = grid.convert(NSPoint(x: 0, y: grid.bounds.maxY), to: root)
                    context.cgContext.translateBy(x: origin.x, y: origin.y)
                    context.cgContext.clip(to: CGRect(origin: .zero, size: grid.bounds.size))
                    grid.testDrawTiles()
                    NSGraphicsContext.restoreGraphicsState()
                }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("dump-\(name).png")
                try? picture.representation(using: .png, properties: [:])?.write(to: file)
            }
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("dump-\(name).txt")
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

    /// Documents this window recently showed, still open in the renderer, most recent last.
    /// Going Back or Forward, or stepping around inside an archive, reuses them instead of
    /// reopening the file and re-extracting every archive on the way down.
    private struct Kept {
        let location: Location
        let id: Int
        let info: DocInfo
    }

    private var kept: [Kept] = []
    private static let keptLimit = 3

    private func keep(_ entry: Kept) {
        guard !kept.contains(where: { $0.id == entry.id }) else { return }
        kept.append(entry)
        while kept.count > Self.keptLimit { Renderer.shared.proxy.close(kept.removeFirst().id) }
    }

    private func load() {
        Trace.mark("load")
        pendingOpen?.cancel()
        pendingOpen = nil
        generation += 1
        let gen = generation
        docID = 0
        if isStart { return showStart() }
        // Already open from a moment ago: show it again without touching the disk.
        if let i = kept.firstIndex(where: { $0.location == location }) {
            let hit = kept.remove(at: i)
            return finish(hit.id, hit.info)
        }
        // Inside an archive that is still open: continue from the deepest level already in hand.
        let ancestors = kept.filter {
            $0.location.url == url && $0.info.kind == "archive" && $0.location.members.count < location.members.count
                && Array(location.members.prefix($0.location.members.count)) == $0.location.members
        }
        if let nearest = ancestors.max(by: { $0.location.members.count < $1.location.members.count }) {
            return arrive(nearest.id, nearest.info, depth: nearest.location.members.count, gen: gen)
        }
        // Everything that touches the file system happens off the main thread: on a stalled
        // network share even asking whether a file exists can block for a long time.
        let target = url
        let approved = downloadApproved == url
        // The renderer is chosen now so that the file can go to it straight from the thread that
        // opens it. The main thread may be busy building this very window.
        let reserved = Renderer.shared.reserve { [weak self] in
            // The renderer died while opening this file: try again, which picks a healthy one.
            guard let self, gen == self.generation, self.docID == 0 else { return }
            self.recover()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var st = stat()
            let exists = stat(target.path, &st) == 0
            let isFolder = exists && (st.st_mode & S_IFMT) == S_IFDIR
            // A cloud file that is not on this Mac yet downloads when opened, possibly gigabytes.
            // Browsing past one must not trigger that, so it waits for an explicit click.
            let cloudOnly = exists && st.st_flags & UInt32(SF_DATALESS) != 0 && !approved
            let opened: Result<FileHandle, Error>? = exists && !isFolder && !cloudOnly ? Result { try FileHandle(forReadingFrom: target) } : nil
            if case .success(let handle)? = opened {
                Trace.mark("file opened, sent to a renderer")
                reserved.send(handle, name: target.lastPathComponent) { id, data, error in
                    guard let self else {
                        if id != 0 { DispatchQueue.main.async { Renderer.shared.proxy.close(id) } }
                        return
                    }
                    self.answerLock.lock()
                    self.answers.append((id, data, error, gen))
                    self.answerLock.unlock()
                    DispatchQueue.main.async { self.takeAnswers() }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return reserved.cancel() }
                if case .success? = opened {
                    // Test seam: runs once, after the request has left and before its reply is handled.
                    let hook = self.testAfterSend
                    self.testAfterSend = nil
                    hook?()
                    return
                }
                reserved.cancel()
                guard gen == self.generation else { return }
                if !exists { return self.showMessage("questionmark.folder", "File not found", target.path) }
                if isFolder { return self.showFolder() }
                if cloudOnly { return self.showCloudPrompt(bytes: Int64(st.st_size)) }
                if case .failure(let error)? = opened { self.showMessage("lock", "Can’t open this file", error.localizedDescription) }
            }
        }
    }

    /// A window with nothing open: the invitation to open something, beside the places opened lately.
    private func showStart() {
        let button = NSButton(title: "Open a File…", target: NSApp.delegate, action: #selector(AppDelegate.openDocument(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.keyEquivalent = "\r"
        let browse = NSButton(title: "Browse My Mac", target: NSApp.delegate, action: #selector(AppDelegate.goHome(_:)))
        browse.bezelStyle = .rounded
        browse.controlSize = .large
        install(MessageView(
            symbol: "square.and.arrow.down.on.square", title: "Drop anything here",
            detail: "Any file, any size. It is read in a sandbox that is handed that one file and can reach nothing else: no other file, no network.\nOpen one file, or browse your folders from here.",
            buttons: [button, browse]))
        window?.subtitle = ""
        statusLabel.stringValue = ""
        showTier(web: false)
        disableModes()
        placesChanged()
        scheduleDump()
    }

    /// The list of recent places is the sidebar of a window with nothing open, and of no other.
    @objc private func placesChanged() {
        guard isStart || sidebar?.isTree == false else { return }
        let hidden = sidebar != nil && sidebarHost.isHidden
        detachSidebar()
        attachPlaces()
        if hidden { toggleSidebar(nil) }
    }

    /// The sidebar of a window with no folder to show a tree of: the places to start from. First
    /// the user's own folders, which are asked for the first time one is gone to, then what was
    /// opened lately. A window always has one or the other, so there is always somewhere to go.
    private func attachPlaces() {
        let home = AppDelegate.home
        let standing = [home] + ["Desktop", "Documents", "Downloads", "Pictures"].map { home.appendingPathComponent($0, isDirectory: true) }
        let fixed = standing.map { RecentPlaces.Place(path: RecentPlaces.path(of: $0), isFolder: true, bookmark: Data()) }
        let recent = RecentPlaces.all.filter { place in !fixed.contains { $0.path == place.path } }
        attach(FolderSidebar(places: fixed + recent) { [weak self] place in
            guard let app = NSApp.delegate as? AppDelegate else { return }
            // One of the user's own folders has no bookmark of its own: it is browsed to, and asked for if need be.
            if place.bookmark.isEmpty {
                app.browse(URL(fileURLWithPath: place.path, isDirectory: true), in: self?.isStart == false ? self : nil)
            } else {
                app.open(place)
            }
        })
    }

    /// At launch: goes back to the place the user last opened, if it can be reached before the
    /// window has been put to another use. A folder comes back as a list of names whatever it
    /// holds. Thumbnails would mean opening files, and this time nobody asked for them.
    func reopen(_ place: RecentPlaces.Place, patience: TimeInterval = 3) {
        RecentPlaces.resolve(place, patience: patience) { [weak self] scope in
            guard let self, self.isStart, let scope else { return }
            self.hold(scope)
            self.folderChoice[scope.url.path] = .list
            self.navigate(to: scope.url)
        }
    }

    /// The folder most recently listed in this window. It outlives its view while a file from
    /// that folder is on screen, so going back shows the listing at once, as it was left.
    private var folderModel: FolderModel?
    /// How the user asked to see a folder, by path. It lasts as long as the window; a folder
    /// nobody has chosen for is shown the way its contents suggest.
    private var folderChoice: [String: FolderMode] = [:]

    private var showsFolder: Bool { content is FolderContentView || content is PhotoGridView }
    private var folderMode: FolderMode? { content is PhotoGridView ? .grid : content is FolderContentView ? .list : nil }

    private func showFolder() {
        // A folder is listed by the app. As a list, nothing in it is opened until asked for. As a
        // grid, the photos on screen are opened and handed to the thumbnail renderers, which are
        // processes apart from the ones holding open files; a file kept in the cloud is never
        // opened unasked either way.
        // The first folder opened becomes the root of a browser: tree on the left, selection on the right.
        // A list of places gives way to the tree of the folder gone to.
        if sidebar?.isTree == false { detachSidebar() }
        if sidebar == nil { attach(FolderSidebar(root: url) { [weak self] target, _ in self?.navigate(to: target) }) }
        window?.subtitle = "Folder"
        showTier(web: false)
        // Until the folder has been read there is nothing to switch between. The control keeps
        // its shape meanwhile, so that going from folder to folder does not make it jump.
        modeControl.selectedSegment = -1
        for i in 0..<modeControl.segmentCount { modeControl.setEnabled(false, forSegment: i) }
        let model: FolderModel
        // Compared as paths: the same folder reached by Up carries a trailing slash, and by Back none.
        let returning = folderModel?.url.path == url.path
        if returning, let known = folderModel {
            model = known
            // It heard about names coming and going while it was out of sight, but not about a
            // file that only grew or was rewritten. What it has is shown now; this corrects it.
            model.rescan()
        } else {
            model = FolderModel(url: url)
            folderModel = model
            statusLabel.stringValue = "Reading…"
        }
        let gen = generation
        // The model holds this until its folder has been read, so it must not hold the model in turn:
        // a read that never returns would otherwise keep both alive after the window moved on.
        model.whenLoaded { [weak self, weak model] in
            guard let self, let model, gen == self.generation else { return }
            if returning {
                // The listing comes back narrowed as it was, so the field must say by what.
                self.search.searchField.stringValue = model.query
            } else {
                // Anything typed while a slow folder was being read applies to it now.
                model.filter(self.search.searchField.stringValue)
            }
            self.list(model, as: self.folderChoice[model.url.path] ?? model.suggestedMode)
            self.scheduleDump()
        }
    }

    /// Puts the folder on screen as a list or as a grid. Either view shows the same model.
    private func list(_ model: FolderModel, as mode: FolderMode) {
        useModes(folder: true)
        modeControl.selectedSegment = mode == .grid ? 1 : 0
        let open: (URL) -> Void = { [weak self] target in self?.navigate(to: target) }
        switch mode {
        case .list:
            let listing = FolderContentView(model: model, status: statusSink())
            listing.onOpen = open
            install(listing)
            shield.toolTip = "A folder is listed by the app itself. Nothing in it is opened until you open it, and then in a separate process with no network or disk access. Click to verify."
        case .grid:
            let grid = PhotoGridView(model: model, status: statusSink())
            grid.onOpen = open
            install(grid)
            shield.toolTip = "Thumbnails are made in separate processes with no network or disk access, apart from the ones that hold the files you open. Click to verify."
        }
    }

    /// Switches the folder on screen between list and grid, and remembers that for this folder.
    private func choose(_ mode: FolderMode) {
        guard showsFolder, let model = folderModel, mode != folderMode else { return }
        folderChoice[model.url.path] = mode
        list(model, as: mode)
    }

    /// The preference for photo folders changed: a folder on screen that nobody chose a view
    /// for follows it at once.
    func folderPreferenceChanged() {
        guard showsFolder, let model = folderModel, folderChoice[model.url.path] == nil, model.suggestedMode != folderMode else { return }
        list(model, as: model.suggestedMode)
    }

    private func showCloudPrompt(bytes: Int64) {
        let button = NSButton(title: "Download and Open", target: self, action: #selector(approveDownload))
        button.bezelStyle = .rounded
        button.controlSize = .large
        install(MessageView(symbol: "icloud.and.arrow.down", title: "This file is in the cloud",
                            detail: "It has not been downloaded to this Mac. Opening it will fetch \(byteString(bytes)).",
                            buttons: [button]))
        window?.subtitle = "Not downloaded"
        statusLabel.stringValue = ""
        disableModes()
    }

    /// Steps down through archive members to the item this window shows. `depth` is how many
    /// members of the location the document `id` already accounts for.
    private func arrive(_ id: Int, _ info: DocInfo, depth: Int, gen: Int) {
        guard depth < location.members.count else { return finish(id, info) }
        let here = Location(url: url, members: Array(location.members.prefix(depth)))
        let proxy = Renderer.shared.proxy { [weak self] in
            guard let self, gen == self.generation else { return }
            self.showMessage("exclamationmark.triangle", "The renderer stopped", "It could not open this item. The app itself is unaffected.")
        }
        proxy.openMember(id, name: location.members[depth]) { [weak self] child, data, error in
            DispatchQueue.main.async {
                guard let self else {
                    Renderer.shared.proxy.close(id)
                    if child != 0 { Renderer.shared.proxy.close(child) }
                    return
                }
                // The archive stays open for a while: the next click is probably inside it too.
                self.keep(Kept(location: here, id: id, info: info))
                guard gen == self.generation else {
                    if child != 0 { Renderer.shared.proxy.close(child) }
                    return
                }
                guard child != 0, let data, let childInfo = try? JSONDecoder().decode(DocInfo.self, from: data) else {
                    return self.showMessage("exclamationmark.triangle", "Can’t open this item", error ?? "Unknown error")
                }
                self.arrive(child, childInfo, depth: depth + 1, gen: gen)
            }
        }
    }

    private func finish(_ id: Int, _ info: DocInfo) {
        Trace.mark("renderer answered: \(info.kind)")
        self.docID = id
        self.info = info
        let inside = location.members.isEmpty ? "" : "  ·  inside \(url.lastPathComponent)"
        self.window?.subtitle = "\(info.typeName) — \(byteString(info.size))\(inside)"
        self.useModes(folder: false)
        self.modeControl.setEnabled(self.hasPreview, forSegment: Mode.preview.rawValue)
        // A file opened on its own, from Finder or at launch, is shown in its folder with the tree
        // beside it whenever the app may already read that folder. It is never asked for here.
        if sidebar == nil, Self.attachesSidebarUnasked { showEnclosingFolder(asking: false) }
        let wanted = modeWhenOpened
        modeWhenOpened = nil
        self.show(wanted ?? (self.hasPreview ? .preview : info.kind == "text" ? .text : .hex))
        self.scheduleDump()
        if let wanted = findWhenOpened {
            findWhenOpened = nil
            self.search.searchField.stringValue = wanted
            self.findNext(nil)
        }
        // `-Find <text>` on the command line opens straight to the first match.
        if let query = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["Find"] as? String {
            self.search.searchField.stringValue = query
            self.findNext(nil)
        }
    }

    /// `-Dump 1` writes what the window ends up showing to the app's own temporary folder, so a
    /// file or folder opened the normal way can be checked without a screen.
    private func scheduleDump() {
        guard UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["Dump"] != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.dump() }
    }

    @objc private func approveDownload() {
        downloadApproved = url
        load()
    }

    /// Answers from renderers that the main thread has not got to yet.
    private let answerLock = NSLock()
    private var answers: [(id: Int, data: Data?, error: String?, gen: Int)] = []

    /// Acts on any answer that has come in. Called when one arrives, and also just before the
    /// window is first shown: an answer that came while the window was being built is then on
    /// screen in the window's first frame, not its second.
    func takeAnswers() {
        answerLock.lock()
        let waiting = answers
        answers = []
        answerLock.unlock()
        for answer in waiting { opened(answer.id, answer.data, answer.error, gen: answer.gen) }
    }

    /// The renderer's answer to being sent a file.
    private func opened(_ id: Int, _ data: Data?, _ error: String?, gen: Int) {
        // The window moved on (another file, or closed) while this one was opening. The renderer
        // still opened it, so it must be told to let go, or the mapping and its index thread leak.
        guard gen == generation else {
            if id != 0 { Renderer.shared.proxy.close(id) }
            return
        }
        guard id != 0, let data, let info = try? JSONDecoder().decode(DocInfo.self, from: data) else {
            return showMessage("exclamationmark.triangle", "Can’t read this file", error ?? "Unknown error")
        }
        arrive(id, info, depth: 0, gen: gen)
    }

    private func attach(_ tree: FolderSidebar) {
        tree.frame = sidebarHost.bounds
        tree.autoresizingMask = [.width, .height]
        sidebarHost.addSubview(tree)
        sidebar = tree
        setSidebar(width: Self.sidebarPreferredWidth)
    }

    /// Zero hides the sidebar. Any other width is kept within what leaves the file beside it room to be read.
    private func setSidebar(width: CGFloat, byUser: Bool = false) {
        var width = width
        if width > 0 || byUser {
            let room = (window?.contentView?.bounds.width ?? .greatestFiniteMagnitude) - Self.contentMinimum
            width = max(Self.sidebarWidths.lowerBound, min(width, Self.sidebarWidths.upperBound, room))
        }
        sidebarWidth?.constant = width
        sidebarHost.isHidden = width == 0
        sidebarEdge.isHidden = width == 0
    }

    private func detachSidebar() {
        sidebar?.removeFromSuperview()
        sidebar = nil
        setSidebar(width: 0)
        sidebarHost.isHidden = false
    }

    /// Makes a folder the one this window browses from, in place of the one it had: the tree on
    /// the left starts again from it.
    func reroot(at folder: URL, scope: ScopedAccess?) {
        hold(scope)
        detachSidebar()
        go(to: Location(url: folder))
    }

    /// Shows another file or folder in this window, releasing the one that was open.
    func navigate(to target: URL) { go(to: Location(url: target)) }

    // MARK: Stepping through photos

    /// Where the file showing sits in the listing of its folder, if that listing is the one in hand.
    private var photoIndex: Int?
    /// The way the last step went, so that more is made ready ahead than behind.
    private var stepDirection = 1

    private func photoPlace() -> (model: FolderModel, index: Int)? {
        guard location.members.isEmpty, let model = folderModel, model.isLoaded,
              model.url.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path else { return nil }
        let name = url.lastPathComponent
        if let known = photoIndex, known < model.entries.count, model.entries[known].name == name { return (model, known) }
        guard let found = model.entries.firstIndex(where: { $0.name == name }) else { return nil }
        photoIndex = found
        return model.entries[found].isPhoto ? (model, found) : nil
    }

    /// The next photo in a direction. A file kept in the cloud is passed over: showing it would download it.
    private func photo(from index: Int, _ direction: Int, in model: FolderModel) -> Int? {
        var i = index + direction
        while i >= 0, i < model.entries.count {
            let entry = model.entries[i]
            // A RAW file stacked behind its JPEG is not a photo of its own to step to.
            if entry.isPhoto, !entry.isFolder, !entry.isCloudOnly, !model.stackedAway.contains(entry.name) { return i }
            i += direction
        }
        return nil
    }

    /// The photos worth having ready: two the way the user is going, and the one just left.
    private func photosAround(_ index: Int, in model: FolderModel) -> [ThumbnailLoader.File] {
        var found: [Int] = []
        if let next = photo(from: index, stepDirection, in: model) {
            found.append(next)
            if let back = photo(from: index, -stepDirection, in: model) { found.append(back) }
            if let further = photo(from: next, stepDirection, in: model) { found.append(further) }
        } else if let back = photo(from: index, -stepDirection, in: model) {
            found.append(back)
        }
        return found.map { .init(folder: model.url, entry: model.entries[$0]) }
    }

    /// Shows the photo before or after this one. It takes this one's place, so that Back still
    /// returns to the folder, with the photo last shown selected there.
    func stepPhoto(_ direction: Int) {
        guard let place = photoPlace(), let next = photo(from: place.index, direction, in: place.model) else { return }
        let name = place.model.entries[next].name
        photoIndex = next
        stepDirection = direction
        testStepBegan = CACurrentMediaTime()
        place.model.selectedNames = [name]
        place.model.revealsSelection = true
        go(to: Location(url: place.model.url.appendingPathComponent(name)), recording: false, entry: next)
    }

    func go(to target: Location, recording: Bool = true, entry known: Int? = nil) {
        guard target != location else { return }
        if isStart {
            // Nothing was open, so there is nothing to go back to, and the list of recent places
            // goes with it: what is opened brings a sidebar of its own, or none.
            detachSidebar()
        } else if recording {
            backStack.append(location)
            if backStack.count > 200 { backStack.removeFirst() }
            forwardStack = []
        }
        // The document being left stays open briefly, so coming back to it is instant.
        if docID != 0, let info { keep(Kept(location: location, id: docID, info: info)) }
        docID = 0
        location = target
        info = nil
        webAllowedOnce = false
        firstContent = nil
        resets = []
        window?.title = target.name
        window?.representedURL = target.url
        window?.tab.title = target.name
        search.searchField.stringValue = ""
        sidebar?.reveal(target.url)
        updateNavigation()
        if !showFromMemory(entry: known) { load() }
    }

    /// The opening of a photo that is on screen from memory, put off until the user stops on it.
    private var pendingOpen: DispatchWorkItem?
    /// The view asked for while the file was not open yet.
    private var modeWhenOpened: Mode?

    /// Shows a photo from the picture the thumbnail renderers have already made of it, without
    /// waiting for its file to be opened. Stepping to a photo, or opening one from the grid, then
    /// takes as long as putting a picture on a layer. The file is opened a moment later if the
    /// user stays: at once when the photo was chosen, after a pause when it was stepped to, so
    /// that a key held down opens nothing on the way.
    private func showFromMemory(entry known: Int?) -> Bool {
        guard location.members.isEmpty, let model = folderModel, model.isLoaded,
              model.url.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path else { return false }
        let name = url.lastPathComponent
        guard let index = known.flatMap({ $0 < model.entries.count && model.entries[$0].name == name ? $0 : nil })
                ?? model.entries.firstIndex(where: { $0.name == name }) else { return false }
        let entry = model.entries[index]
        guard entry.isPhoto, !entry.isFolder, !entry.isCloudOnly else { return false }
        let file = ThumbnailLoader.File(folder: model.url, entry: entry)
        guard let picture = ThumbnailLoader.shared.held(file), picture.width > 0, picture.height > 0 else { return false }
        generation += 1
        photoIndex = index
        let around = photosAround(index, in: model)
        let stepping: Bool
        if let view = content as? ImageContentView {
            stepping = true
            view.turn(to: file, neighbours: around, width: picture.width, height: picture.height, bytes: entry.size)
        } else {
            stepping = false
            let view = ImageContentView(doc: 0, width: picture.width, height: picture.height, bytes: entry.size, photo: file, neighbours: around, status: statusSink())
            install(view)
        }
        if let view = content as? ImageContentView {
            view.onStep = { [weak self] direction in self?.stepPhoto(direction) }
            view.onNeedDocument = { [weak self] in self?.openNow() }
        }
        window?.subtitle = byteString(entry.size)
        useModes(folder: false)
        modeControl.selectedSegment = Mode.preview.rawValue
        for segment in 0..<modeControl.segmentCount { modeControl.setEnabled(true, forSegment: segment) }
        showTier(web: false)
        pendingOpen?.cancel()
        let open = DispatchWorkItem { [weak self] in
            self?.pendingOpen = nil
            self?.load()
        }
        pendingOpen = open
        DispatchQueue.main.asyncAfter(deadline: .now() + (stepping ? 0.12 : 0), execute: open)
        return true
    }

    /// Where a camera RAW file is, if this document is one and has a place of its own on disk.
    private func rawPlace(_ info: DocInfo) -> URL? {
        info.typeName == "Camera RAW image" && location.members.isEmpty ? url : nil
    }

    /// Opens the file of a photo shown from memory without waiting for the pause.
    private func openNow() {
        guard let open = pendingOpen else { return }
        open.cancel()
        pendingOpen = nil
        load()
    }

    var testOpenPending: Bool { pendingOpen != nil }

    // MARK: Path bar

    /// Where this window is, a step at a time: the folders from the top of the disk, or from the
    /// user's home, down to the file, and then each archive it is inside.
    private var pathSteps: [(step: PathBar.Step, place: Location)] {
        guard !isStart else { return [] }
        let home = AppDelegate.home.standardizedFileURL.path, path = url.standardizedFileURL.path
        var found: [(PathBar.Step, Location)] = []
        var folders: [URL] = []
        var at = url.standardizedFileURL
        while at.path != "/" {
            folders.insert(at, at: 0)
            if at.path == home { break }
            at = at.deletingLastPathComponent()
        }
        if !(path == home || path.hasPrefix(home + "/")) {
            found.append((.init(name: "Macintosh HD", isFile: false), Location(url: URL(fileURLWithPath: "/", isDirectory: true))))
        }
        for (i, folder) in folders.enumerated() {
            let last = i == folders.count - 1
            found.append((.init(name: folder.path == home ? "Home" : folder.lastPathComponent, isFile: last && !showsFolder), Location(url: last ? url : folder)))
        }
        for depth in 0..<location.members.count {
            let inside = Array(location.members.prefix(depth + 1))
            found.append((.init(name: (inside[depth] as NSString).lastPathComponent, isFile: true), Location(url: url, members: inside)))
        }
        return found
    }

    private func updatePathBar() { pathBar.steps = pathSteps.map(\.step) }

    /// A step of the path was clicked. A folder the tree on the left already reaches is gone to in
    /// place; one above it is browsed to, which asks for it if the app may not read it yet.
    private func goToPathStep(_ index: Int) {
        let steps = pathSteps
        guard index >= 0, index < steps.count else { return }
        let target = steps[index].place
        if target.url == url || !target.members.isEmpty { return go(to: target) }
        if let root = sidebar?.root.url.standardizedFileURL.path, sidebar?.isTree == true {
            let wanted = target.url.standardizedFileURL.path
            if wanted == root || wanted.hasPrefix(root + "/") { return go(to: target) }
        }
        (NSApp.delegate as? AppDelegate)?.browse(target.url, in: self)
    }

    @objc func togglePathBar(_ sender: Any?) {
        Self.showsPathBar.toggle()
        for controller in Self.all {
            controller.pathBar.isHidden = !Self.showsPathBar
            controller.pathBarHeight?.constant = Self.showsPathBar ? PathBar.height : 0
        }
    }

    var testPath: [String] { pathBar.steps.map(\.name) }
    func testChoosePathStep(_ index: Int) { goToPathStep(index) }

    private func updateNavigation() {
        updatePathBar()
        navControl.setEnabled(!backStack.isEmpty, forSegment: 0)
        navControl.setEnabled(!forwardStack.isEmpty, forSegment: 1)
    }

    @objc private func navClicked() {
        if navControl.selectedSegment == 0 { goBack(nil) } else { goForward(nil) }
    }

    @objc func goBack(_ sender: Any?) {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(location)
        go(to: previous, recording: false)
    }

    @objc func goForward(_ sender: Any?) {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(location)
        go(to: next, recording: false)
    }

    /// The place one level up: out of an archive member to its archive, or to the enclosing
    /// folder while that is still inside the folder being browsed.
    private var parentLocation: Location? {
        if !location.members.isEmpty { return Location(url: url, members: Array(location.members.dropLast())) }
        guard !isStart, let root = sidebar?.root.url.standardizedFileURL.path else { return nil }
        let here = url.standardizedFileURL.path
        return here != root && here.hasPrefix(root + "/") ? Location(url: url.deletingLastPathComponent()) : nil
    }

    /// The folder above the one being browsed from, or above a file opened on its own: outside
    /// what the tree on the left can reach, so going there starts the tree again from it.
    private var parentBeyondRoot: URL? {
        guard parentLocation == nil, !isStart, location.members.isEmpty else { return nil }
        let above = url.deletingLastPathComponent()
        return above.standardizedFileURL.path == url.standardizedFileURL.path ? nil : above
    }

    @objc func goUp(_ sender: Any?) {
        if let parent = parentLocation { return go(to: parent) }
        // Past the top of what was opened: the folder above, asked for if the app may not read it yet.
        if let above = parentBeyondRoot { (NSApp.delegate as? AppDelegate)?.browse(above, in: self) }
    }

    /// A single file was opened, so there is no sidebar: the app was given the file and not the
    /// folder around it. This attaches one rooted at that folder, with the file selected and left
    /// as it is. The folder is asked for only if nothing already lets the app read it.
    /// Test seam: off while tests that open single files expect them to stay single.
    static var attachesSidebarUnasked = true

    private func showEnclosingFolder(asking: Bool = true) {
        guard !isStart, sidebar == nil, location.members.isEmpty else { return }
        let file = url, folder = url.deletingLastPathComponent()
        let attach: (URL, ScopedAccess?) -> Void = { [weak self] root, scope in
            guard let self, self.sidebar == nil, self.url == file else { return }
            self.hold(scope)
            self.attach(FolderSidebar(root: root) { [weak self] target, _ in self?.navigate(to: target) })
            let inside = RecentPlaces.path(of: file).hasPrefix(RecentPlaces.path(of: root) + "/")
            if inside { self.sidebar?.reveal(file) }
        }
        let listable = testListable ?? { folder in
            guard let open = opendir(folder.path) else { return false }
            closedir(open)
            return true
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // It may be readable as things are: inside a folder opened earlier, or the app's own.
            let readable = listable(folder)
            DispatchQueue.main.async { [weak self] in
                if readable { return attach(folder, nil) }
                // Or inside a folder the app holds a bookmark to.
                // Failing both, and not asking: the places to start from, so the window is never without a way out.
                let giveUp = { [weak self] in
                    guard let self, self.sidebar == nil, self.url == file else { return }
                    self.attachPlaces()
                }
                guard let place = RecentPlaces.covering(folder) else {
                    if asking { self?.askForFolder(folder, then: attach) } else { giveUp() }
                    return
                }
                RecentPlaces.resolve(place) { scope in
                    if let scope { attach(folder, scope) } else if asking { self?.askForFolder(folder, then: attach) } else { giveUp() }
                }
            }
        }
    }

    private func askForFolder(_ folder: URL, then attach: @escaping (URL, ScopedAccess?) -> Void) {
        let panel = NSOpenPanel()
        panel.directoryURL = folder
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Show Sidebar"
        panel.message = "Anything is sandboxed, so it can list the folder this file is in only if you choose that folder here."
        let chosen: (URL?) -> Void = { root in
            guard let root else { return }
            // Remembered, so it is not asked for again, but behind the file: the place to go back to at launch is still the file.
            RecentPlaces.note(root, first: false)
            attach(root, nil)
        }
        if let answer = testAnswer { return chosen(answer(panel)) }
        guard let window else { return }
        panel.beginSheetModal(for: window) { chosen($0 == .OK ? panel.url : nil) }
    }

    /// Shows or hides the facts beside a photo, for this photo and every one after it.
    @objc func togglePhotoInfo(_ sender: Any?) {
        ImageContentView.showsInfo.toggle()
        for controller in Self.all { (controller.content as? ImageContentView)?.setInfoShown(ImageContentView.showsInfo) }
    }

    @objc func toggleSidebar(_ sender: Any?) {
        guard sidebar != nil, let width = sidebarWidth else { return showEnclosingFolder() }
        setSidebar(width: width.constant > 0 ? 0 : Self.sidebarPreferredWidth)
    }

    private func install(_ view: NSView) {
        content?.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        content = view
        updatePathBar()
        Trace.mark("installed \(type(of: view))")
        // When the sidebar has the keyboard, it keeps it: arrowing through files must not lose focus.
        let inSidebar = (window?.firstResponder as? NSView)?.isDescendant(of: sidebarHost) ?? false
        if !inSidebar { window?.makeFirstResponder(view) }
    }

    private func showMessage(_ symbol: String, _ title: String, _ detail: String) {
        install(MessageView(symbol: symbol, title: title, detail: detail))
        statusLabel.stringValue = ""
        disableModes()
    }

    private func show(_ newMode: Mode) {
        // A photo shown from memory has no document yet: it is opened now, and this view shown when it is.
        if docID == 0, pendingOpen != nil {
            modeWhenOpened = newMode
            return openNow()
        }
        guard let info, docID != 0 else { return }
        mode = newMode
        modeControl.selectedSegment = newMode.rawValue
        modeControl.setEnabled(true, forSegment: Mode.text.rawValue)
        modeControl.setEnabled(true, forSegment: Mode.hex.rawValue)
        let status = statusSink(note: info.note)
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
            let place = photoPlace()
            // Already on screen from memory: the view is given its document and stays as it is.
            if let shown = content as? ImageContentView, let place,
               shown.isShowing(.init(folder: place.model.url, entry: place.model.entries[place.index])) {
                shown.attach(doc: docID, width: info.pixelWidth ?? 1, height: info.pixelHeight ?? 1, bytes: info.size, raw: rawPlace(info))
                break
            }
            let view = ImageContentView(doc: docID, width: info.pixelWidth ?? 1, height: info.pixelHeight ?? 1, bytes: info.size,
                                        photo: place.map { .init(folder: $0.model.url, entry: $0.model.entries[$0.index]) },
                                        neighbours: place.map { photosAround($0.index, in: $0.model) } ?? [], status: status)
            if place != nil { view.onStep = { [weak self] direction in self?.stepPhoto(direction) } }
            view.setRaw(rawPlace(info))
            install(view)
        case (.preview, "pdf"):
            install(PDFContentView(doc: docID, pageSizes: info.pageSizes ?? [], status: status))
        case (.preview, "archive"):
            let listing = ArchiveContentView(doc: docID, status: status)
            // Opening an item inside an archive shows it here, without extracting anything to disk.
            listing.onOpen = { [weak self] name in
                guard let self else { return }
                self.go(to: Location(url: self.url, members: self.location.members + [name]))
            }
            install(listing)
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
    @objc private func rendererReset(_ note: Notification) {
        // Only windows whose file lived in the renderer that died are affected.
        // Anything kept open in the renderer that died is gone with it.
        if let pool = note.userInfo?["pool"] as? Int { kept.removeAll { Renderer.pool(of: $0.id) == pool } }
        guard docID != 0, note.userInfo?["pool"] as? Int == Renderer.pool(of: docID) else { return }
        recover()
    }

    /// Reloads after the renderer holding this window's file died. The reload lands on a healthy
    /// renderer, so it is immediate.
    private func recover() {
        resets = resets.filter { $0.timeIntervalSinceNow > -10 } + [Date()]
        if resets.count > 3 {
            generation += 1
            docID = 0
            return showMessage(
                "exclamationmark.shield", "This file keeps crashing the renderer",
                "The crash was contained in the sandbox. Nothing outside it was affected.")
        }
        showMessage("arrow.clockwise", "Reloading",
                    "The renderer stopped while reading this file. The crash stayed inside its sandbox; reopening on another renderer.")
        load()
    }

    // MARK: Actions

    @objc private func modeChanged() {
        if showsFolder { return choose(modeControl.selectedSegment == 1 ? .grid : .list) }
        show(Mode(rawValue: modeControl.selectedSegment) ?? .hex)
    }

    // In a folder the first two views are List and Grid, on the same keys as Preview and Text.
    @objc func showPreview(_ sender: Any?) { if showsFolder { choose(.list) } else { show(.preview) } }
    @objc func showText(_ sender: Any?) { if showsFolder { choose(.grid) } else { show(.text) } }
    @objc func showHex(_ sender: Any?) { show(.hex) }

    @objc func focusSearch(_ sender: Any?) {
        window?.makeFirstResponder(search.searchField)
    }

    @objc func findNext(_ sender: Any?) { find(backwards: false) }
    @objc func findPrevious(_ sender: Any?) { find(backwards: true) }

    /// In a folder, the search field filters the listing as you type.
    func controlTextDidChange(_ notification: Notification) {
        if showsFolder { folderModel?.filter(search.searchField.stringValue) }
    }

    private func find(backwards: Bool) {
        let query = search.searchField.stringValue
        if showsFolder {
            folderModel?.filter(query)
            return
        }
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
        case #selector(goBack(_:)): return !backStack.isEmpty
        case #selector(goForward(_:)): return !forwardStack.isEmpty
        case #selector(goUp(_:)): return parentLocation != nil || parentBeyondRoot != nil
        case #selector(quickOpen(_:)), #selector(searchFiles(_:)):
            return quickRoot != nil
        case #selector(revealInFinder(_:)), #selector(copyPath(_:)):
            return !subjects.isEmpty
        case #selector(togglePathBar(_:)):
            item.title = Self.showsPathBar ? "Hide Path Bar" : "Show Path Bar"
            return true
        case #selector(togglePhotoInfo(_:)):
            item.title = ImageContentView.showsInfo ? "Hide Info" : "Show Info"
            return content is ImageContentView
        case #selector(toggleSidebar(_:)):
            item.title = (sidebarWidth?.constant ?? 0) > 0 ? "Hide Sidebar" : "Show Sidebar"
            // A single file has no sidebar, and is given one by asking for it.
            return sidebar != nil || !isStart
        case #selector(showPreview(_:)):
            item.title = showsFolder ? "List" : "Preview"
            item.state = showsFolder ? (folderMode == .list ? .on : .off) : mode == .preview && ready ? .on : .off
            return showsFolder || (ready && hasPreview)
        case #selector(showText(_:)):
            item.title = showsFolder ? "Grid" : "Text"
            item.state = showsFolder ? (folderMode == .grid ? .on : .off) : mode == .text && ready ? .on : .off
            return showsFolder || ready
        case #selector(showHex(_:)):
            item.state = mode == .hex && ready && !showsFolder ? .on : .off
            return ready && !showsFolder
        default:
            return true
        }
    }

    // MARK: Drops outside the content view

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dropTarget?.draggingEntered(sender) ?? [] }
    func draggingExited(_ sender: NSDraggingInfo?) { dropTarget?.draggingExited(sender) }
    func draggingEnded(_ sender: NSDraggingInfo) { dropTarget?.draggingEnded(sender) }
    func performDragOperation(_ sender: NSDraggingInfo) -> Bool { dropTarget?.performDragOperation(sender) ?? false }

    /// What the search field is typed into. A text view that can be typed in takes dropped files
    /// for itself and types their paths; this one takes no drags, so the window is given them.
    private let fieldEditor: NSTextView = {
        let editor = UndroppableTextView()
        editor.isFieldEditor = true
        return editor
    }()

    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? { fieldEditor }

    // MARK: Window and toolbar

    /// A window made narrower takes the space from the sidebar before the file runs out of it.
    func windowDidResize(_ notification: Notification) {
        if let width = sidebarWidth?.constant, width > 0 { setSidebar(width: width) }
    }

    func windowWillClose(_ notification: Notification) {
        generation += 1
        if docID != 0 { Renderer.shared.proxy.close(docID) }
        kept.forEach { Renderer.shared.proxy.close($0.id) }
        kept = []
        // A view in a closed window is not told it has left one, and would go on asking for
        // thumbnails and holding pictures for as long as anything kept the window alive.
        content?.removeFromSuperview()
        folderModel = nil
        access = []
        NotificationCenter.default.removeObserver(self)
        Self.all.removeAll { $0 === self }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.navItem, .flexibleSpace, Self.modeItem, .flexibleSpace, Self.searchItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.searchItem { return search }
        if id == Self.navItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = navControl
            item.label = "Back/Forward"
            return item
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = modeControl
        item.label = "View"
        return item
    }
}

private final class UndroppableTextView: NSTextView {
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [] }
}

/// The edge of the sidebar, which is dragged to make it wider or narrower.
private final class SidebarEdge: NSView {
    var onGrab: (() -> Void)?
    /// How far the pointer has moved sideways since it was pressed.
    var onDrag: ((CGFloat) -> Void)?
    var onRelease: (() -> Void)?
    private var grabbedAt: CGFloat = 0

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    override func mouseDown(with event: NSEvent) {
        grabbedAt = event.locationInWindow.x
        onGrab?()
    }

    override func mouseDragged(with event: NSEvent) { onDrag?(event.locationInWindow.x - grabbedAt) }

    override func mouseUp(with event: NSEvent) { onRelease?() }
}
