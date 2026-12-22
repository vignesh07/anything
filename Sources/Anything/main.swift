import AppKit
import Shared
import Sparkle

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {

    /// "system" follows macOS; "light" and "dark" pin the whole app.
    private var appearanceChoice: String {
        UserDefaults.standard.string(forKey: "Appearance") ?? "system"
    }

    private func applyAppearance() {
        switch appearanceChoice {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    @objc func chooseAppearance(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.representedObject as? String ?? "system", forKey: "Appearance")
        applyAppearance()
    }

    /// Whether a folder that is mostly photos opens as a grid of thumbnails without being asked.
    @objc func togglePhotoGrid(_ sender: Any?) {
        FolderModel.opensPhotoFoldersAsGrid.toggle()
        DocumentWindowController.all.forEach { $0.folderPreferenceChanged() }
    }

    /// Whether a RAW file and the JPEG beside it are one photo in the grid.
    @objc func toggleStacking(_ sender: Any?) {
        FolderModel.stacksRawWithJpeg.toggle()
        DocumentWindowController.all.forEach { $0.stackingChanged() }
    }

    /// Orders every folder by one thing. Choosing what it is already ordered by turns the order round.
    @objc func chooseSort(_ sender: NSMenuItem) {
        guard let by = FolderSort(rawValue: sender.representedObject as? String ?? "") else { return }
        let now = FolderModel.sort
        sort(by: by, ascending: now.by == by ? !now.ascending : by.startsAscending)
    }

    func sort(by: FolderSort, ascending: Bool) {
        FolderModel.sort = (by, ascending)
        DocumentWindowController.all.forEach { $0.sortChanged() }
    }

    // MARK: Browsing the Mac

    /// The user's own home folder. Inside the sandbox the system's idea of "home" is the app's container.
    static var home: URL {
        URL(fileURLWithPath: getpwuid(getuid()).flatMap { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory(), isDirectory: true)
    }

    @objc func goHome(_ sender: Any?) { browse(Self.home) }
    @objc func goDesktop(_ sender: Any?) { browse(Self.home.appendingPathComponent("Desktop", isDirectory: true)) }
    @objc func goDocuments(_ sender: Any?) { browse(Self.home.appendingPathComponent("Documents", isDirectory: true)) }
    @objc func goDownloads(_ sender: Any?) { browse(Self.home.appendingPathComponent("Downloads", isDirectory: true)) }
    @objc func goComputer(_ sender: Any?) { browse(URL(fileURLWithPath: "/", isDirectory: true)) }

    /// Test seams: whether a folder can be listed as things are, and what the panel that asks for one answers.
    var testListable: ((URL) -> Bool)?
    var testAnswer: ((NSOpenPanel) -> URL?)?

    /// Goes to a folder anywhere on the Mac. The app is sandboxed and can list only what the user
    /// has given it, so a folder it cannot yet read is asked for, once: the panel opens on it and
    /// one click allows it. What is allowed is remembered, and reaches everything inside it, so
    /// allowing the home folder is the last time the question is asked for anything in it.
    /// `window` is the one to show it in, in place of what it has; otherwise as anything opened is shown.
    func browse(_ folder: URL, in window: DocumentWindowController? = nil) {
        let show: (URL, ScopedAccess?) -> Void = { [weak self] url, scope in
            if let window { window.reroot(at: url, scope: scope) } else { self?.open([url], scope: scope) }
        }
        let listable = testListable ?? { folder in
            guard let open = opendir(folder.path) else { return false }
            closedir(open)
            return true
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let readable = listable(folder)
            DispatchQueue.main.async {
                if readable { return show(folder, nil) }
                guard let place = RecentPlaces.covering(folder) else { self?.askToBrowse(folder, then: show); return }
                RecentPlaces.resolve(place) { scope in
                    if let scope { show(folder, scope) } else { self?.askToBrowse(folder, then: show) }
                }
            }
        }
    }

    private func askToBrowse(_ folder: URL, then show: @escaping (URL, ScopedAccess?) -> Void) {
        let panel = NSOpenPanel()
        panel.directoryURL = folder
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        panel.message = "Anything is sandboxed: choose a folder to let it browse that folder and everything in it. It is asked once."
        let chosen: (URL?) -> Void = { url in
            guard let url else { return }
            RecentPlaces.allow(url)
            // What was asked for, if what was allowed contains it; otherwise what was allowed.
            let wanted = RecentPlaces.path(of: folder), given = RecentPlaces.path(of: url)
            show(wanted == given || given == "/" || wanted.hasPrefix(given + "/") ? folder : url, nil)
        }
        if let testAnswer { return chosen(testAnswer(panel)) }
        // Said first, in the app's own words: the panel that follows is the system's and looks
        // exactly like the one for opening a file, which is not what was asked for.
        let name = folder.path == "/" ? "this Mac" : folder.path == Self.home.path ? "your home folder" : "“\(folder.lastPathComponent)”"
        let alert = NSAlert()
        alert.icon = NSImage(systemSymbolName: "folder.badge.questionmark", accessibilityDescription: nil)
        alert.messageText = "Let Anything browse \(name)?"
        alert.informativeText = "Anything is sandboxed, so it can only look inside folders you allow. macOS will show you \(name) next: click Allow there, without choosing anything else. "
            + "You will not be asked again for anything inside it, and File ▸ Open Recent ▸ Clear Menu takes the permission back."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        panel.begin { chosen($0 == .OK ? panel.url : nil) }
    }

    /// Sparkle: asks the project's feed whether a newer version exists, and if the user agrees
    /// downloads it, checks that it is signed by the same hands as this one, and installs it.
    /// Not started when the app is run to test itself.
    private var updater: SPUStandardUpdaterController?

    @objc func checkForUpdates(_ sender: Any?) { updater?.checkForUpdates(sender) }
    @objc func toggleUpdateChecks(_ sender: Any?) {
        guard let updater = updater?.updater else { return }
        updater.automaticallyChecksForUpdates.toggle()
    }

    /// Opens a new issue in the browser, saying what kind of file was open and never which file.
    @objc func reportProblem(_ sender: Any?) {
        let front = NSApp.keyWindow?.windowController as? DocumentWindowController ?? DocumentWindowController.all.last
        Updates.reportProblem(showing: front?.kindOnShow)
    }

    /// Whether files the system hides are listed.
    @objc func toggleHidden(_ sender: Any?) {
        DirectoryScanner.showsHidden.toggle()
        DocumentWindowController.all.forEach { $0.hiddenChanged() }
    }

    @objc func chooseWebRendering(_ sender: NSMenuItem) {
        WebRendering.current = WebRendering(rawValue: sender.representedObject as? String ?? "") ?? .ask
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(chooseAppearance(_:)) {
            item.state = item.representedObject as? String == appearanceChoice ? .on : .off
        }
        if item.action == #selector(toggleOpenInTabs(_:)) { item.state = opensInTabs ? .on : .off }
        if item.action == #selector(toggleReopen(_:)) { item.state = reopensLastLocation ? .on : .off }
        if item.action == #selector(clearRecent(_:)) { return !RecentPlaces.all.isEmpty }
        if item.action == #selector(togglePhotoGrid(_:)) { item.state = FolderModel.opensPhotoFoldersAsGrid ? .on : .off }
        if item.action == #selector(toggleStacking(_:)) { item.state = FolderModel.stacksRawWithJpeg ? .on : .off }
        if item.action == #selector(toggleHidden(_:)) { item.state = DirectoryScanner.showsHidden ? .on : .off }
        if item.action == #selector(toggleUpdateChecks(_:)) {
            item.state = updater?.updater.automaticallyChecksForUpdates == true ? .on : .off
            return updater != nil
        }
        if item.action == #selector(checkForUpdates(_:)) { return updater?.updater.canCheckForUpdates ?? false }
        if item.action == #selector(chooseSort(_:)) {
            let sort = FolderModel.sort
            let mine = item.representedObject as? String == sort.by.rawValue
            item.state = mine ? .on : .off
            let by = FolderSort(rawValue: item.representedObject as? String ?? "") ?? .name
            // Says which way round it is, where that is not the usual way.
            item.title = by.title + (mine && sort.ascending != by.startsAscending ? (sort.ascending ? "  (ascending)" : "  (descending)") : "")
        }
        if item.action == #selector(chooseWebRendering(_:)) {
            item.state = item.representedObject as? String == WebRendering.current.rawValue ? .on : .off
        }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Trace.mark("did finish launching")
        NSApp.mainMenu = makeMenu()
        applyAppearance()
        Trace.mark("menu built")
        if CommandLine.arguments.contains("--selftest") { return SelfTest.run() }
        if CommandLine.arguments.contains("--uitest") { return UITest.run() }
        if DocumentWindowController.all.isEmpty { showBrowser() }
        NSApp.activate(ignoringOtherApps: true)
        Soak.start()
        // Started after the first window is up, so that it never stands between a double-click and a file.
        updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        // `-Go <letters>` on the command line opens the go-to-file field with them typed, to be looked at.
        if let typed = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["Go"] as? String {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let front = DocumentWindowController.all.last else { return }
                front.quickOpen(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { front.testQuick?.testType(typed) }
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) { open(urls) }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !UITest.running }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { false }

    /// Files open as tabs of the frontmost document window unless the user prefers separate windows.
    var opensInTabs: Bool { UserDefaults.standard.object(forKey: "OpenInTabs") as? Bool ?? true }

    @objc func toggleOpenInTabs(_ sender: Any?) { UserDefaults.standard.set(!opensInTabs, forKey: "OpenInTabs") }

    /// Whether launching with nothing to open goes back to the place last opened.
    private var reopensLastLocation: Bool {
        UserDefaults.standard.object(forKey: "ReopenLastLocation") == nil || UserDefaults.standard.bool(forKey: "ReopenLastLocation")
    }

    @objc func toggleReopen(_ sender: Any?) { UserDefaults.standard.set(!reopensLastLocation, forKey: "ReopenLastLocation") }

    /// `scope` is the access a bookmark gave back, when that is how the place is being reached.
    /// It goes to the window that shows the place.
    func open(_ urls: [URL], scope: ScopedAccess? = nil) {
        for url in urls {
            Trace.mark("asked to open \(url.lastPathComponent)")
            // Remembered while the app has access to it, which for a place the user chose lasts until the app quits.
            RecentPlaces.note(url, holding: scope)
            Trace.mark("noted as a recent place")
            // The system's own list, which is what the Dock shows.
            if !UITest.running { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
            Trace.mark("told the system's recent list")
            if let existing = DocumentWindowController.all.first(where: { !$0.isStart && $0.url == url }) {
                // Already open: bring its tab forward rather than opening it twice.
                existing.window?.makeKeyAndOrderFront(nil)
                continue
            }
            // The window that should receive the new tab, found before the new one exists.
            let front = NSApp.keyWindow?.windowController as? DocumentWindowController ?? DocumentWindowController.all.last
            if let front, front.isStart {
                // A window with nothing in it is where the first thing opened goes.
                front.hold(scope)
                front.navigate(to: url)
                front.window?.makeKeyAndOrderFront(nil)
                continue
            }
            let host = front?.window
            let controller = DocumentWindowController(url: url)
            controller.hold(scope)
            controller.takeAnswers()
            if opensInTabs, let host, let window = controller.window {
                host.addTabbedWindow(window, ordered: .above)
                window.makeKeyAndOrderFront(nil)
            } else {
                // A window that prefers tabs joins the frontmost one by itself as it is shown, which
                // is the very thing the user turned off. Afterwards it follows the system's setting.
                if !opensInTabs { controller.window?.tabbingMode = .disallowed }
                controller.showWindow(nil)
                if !opensInTabs { controller.window?.tabbingMode = .automatic }
            }
            Trace.mark("window shown")
        }
    }

    /// Opens a place from the list of recent ones. Its bookmark is turned back into access first,
    /// away from the main thread; a place that has gone is dropped from the list instead.
    func open(_ place: RecentPlaces.Place) {
        RecentPlaces.resolve(place) { [weak self] scope in
            guard let scope else { return NSSound.beep() }
            self?.open([scope.url], scope: scope)
        }
    }

    @objc func openRecent(_ sender: NSMenuItem) {
        if let place = RecentPlaces.all.first(where: { $0.path == sender.representedObject as? String }) { open(place) }
    }

    /// Clearing the menu deletes the bookmarks behind it: the app can no longer return to any of those places.
    @objc func clearRecent(_ sender: Any?) {
        RecentPlaces.clear()
        if !UITest.running { NSDocumentController.shared.clearRecentDocuments(nil) }
    }

    /// The Open Recent menu is filled each time it is about to be shown.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for place in RecentPlaces.all {
            let item = NSMenuItem(title: place.name, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = place.path
            item.toolTip = place.path
            item.image = place.isFolder ? DirectoryScanner.folderOutlineIcon : DirectoryScanner.fileIcon
            menu.addItem(item)
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        let clear = NSMenuItem(title: "Clear Menu", action: #selector(clearRecent(_:)), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = true
        panel.begin { [weak self] response in
            if response == .OK { self?.open(panel.urls) }
        }
    }

    /// Launched with nothing to open: a full window with nothing in it, which then goes back to
    /// the place last opened if the user wants that and the place can still be reached. The
    /// window never waits for that. macOS's own window restoration stays off; this is all there is.
    func showBrowser(patience: TimeInterval = 3) {
        let browser = DocumentWindowController(url: nil)
        browser.showWindow(nil)
        if reopensLastLocation, let last = RecentPlaces.all.first { return browser.reopen(last, patience: patience) }
        // With nowhere to go back to but a folder the user has allowed, start there: a browser, not an invitation.
        if let root = RecentPlaces.roots.first { browse(URL(fileURLWithPath: root.path, isDirectory: true)) }
    }

    /// Runs live checks in both processes and shows what each can and cannot reach.
    @objc func verifySandbox(_ sender: Any?) {
        let app = SandboxProbe.run()
        let finish: ([String: Bool]?) -> Void = { renderer in
            let alert = NSAlert()
            alert.icon = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil)
            func line(_ label: String, _ allowed: Bool?) -> String {
                "\(allowed == nil ? "？" : allowed! ? "⚠️ allowed" : "✓ blocked")   \(label)"
            }
            let contained = renderer.map { !$0.values.contains(true) } ?? false
            alert.messageText = contained ? "Your files are opened in a sealed sandbox" : "Sandbox check did not pass"
            alert.alertStyle = contained ? .informational : .critical
            alert.informativeText = """
            Renderer — the only process that parses file contents:
            \(line("Network access", renderer?["network"]))
            \(line("Reading your home folder", renderer?["readHome"]))
            \(line("Writing to disk", renderer?["writeDisk"]))
            \(line("Returning to places you opened", renderer?["bookmarks"]))

            App — draws the window, never parses files:
            \(app["network"] == true ? "•  allowed" : "✓ blocked")   Network access (needed by the HTML engine and updates)
            \(line("Reading your home folder", app["readHome"]))
            \(line("Writing to disk", app["writeDisk"]))
            \(app["bookmarks"] == true ? "•  allowed" : "✓ blocked")   Returning to places you opened, to read them (Open Recent)

            These were tested just now, not read from a setting.
            """
            alert.runModal()
        }
        var answered = false
        let proxy = Renderer.shared.proxy { if !answered { answered = true; finish(nil) } }
        proxy.probeSandbox { result in
            DispatchQueue.main.async { if !answered { answered = true; finish(result) } }
        }
    }

    private func makeMenu() -> NSMenu {
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            return i
        }
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let top = NSMenuItem()
            top.submenu = m
            return top
        }
        let appearance = menu("Appearance", ["System", "Light", "Dark"].map { name in
            let i = item(name, #selector(chooseAppearance(_:)))
            i.target = self
            i.representedObject = name.lowercased()
            return i
        })
        appearance.title = "Appearance"
        let web = menu("Web Rendering", [("Ask Each Time", "ask"), ("Always Allow", "always"), ("Never", "never")].map { title, value in
            let i = item(title, #selector(chooseWebRendering(_:)))
            i.target = self
            i.representedObject = value
            return i
        })
        web.title = "Render HTML and SVG"
        let main = NSMenu()
        main.addItem(menu("Anything", [
            item("About Anything", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Verify Sandbox…", #selector(verifySandbox(_:))),
            .separator(),
            { let i = item("Check for Updates…", #selector(checkForUpdates(_:))); i.target = self; return i }(),
            { let i = item("Check for Updates Automatically", #selector(toggleUpdateChecks(_:))); i.target = self; return i }(),
            { let i = item("Report a Problem…", #selector(reportProblem(_:))); i.target = self; return i }(),
            .separator(),
            item("Hide Anything", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            .separator(),
            item("Quit Anything", #selector(NSApplication.terminate(_:)), "q"),
        ]))
        main.addItem(menu("File", [
            item("Open…", #selector(openDocument(_:)), "o"),
            item("Open in New Tab…", #selector(openDocument(_:)), "t"),
            {
                let recent = menu("Open Recent", [])
                recent.title = "Open Recent"
                recent.submenu?.delegate = self
                return recent
            }(),
            .separator(),
            item("Reveal in Finder", #selector(DocumentWindowController.revealInFinder(_:)), "r", [.command, .shift]),
            item("Copy Path", #selector(DocumentWindowController.copyPath(_:)), "c", [.command, .option]),
            .separator(),
            {
                let i = item("Open Files in Tabs", #selector(toggleOpenInTabs(_:)))
                i.target = self
                return i
            }(),
            {
                let i = item("Reopen Last Location at Launch", #selector(toggleReopen(_:)))
                i.target = self
                return i
            }(),
            .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ]))
        main.addItem(menu("Edit", [
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Find…", #selector(DocumentWindowController.focusSearch(_:)), "f"),
            item("Find Next", #selector(DocumentWindowController.findNext(_:)), "g"),
            item("Find Previous", #selector(DocumentWindowController.findPrevious(_:)), "g", [.command, .shift]),
        ]))
        main.addItem(menu("View", [
            item("Preview", #selector(DocumentWindowController.showPreview(_:)), "1"),
            item("Text", #selector(DocumentWindowController.showText(_:)), "2"),
            item("Hex", #selector(DocumentWindowController.showHex(_:)), "3"),
            .separator(),
            item("Show Sidebar", #selector(DocumentWindowController.toggleSidebar(_:)), "s", [.command, .control]),
            item("Show Info", #selector(DocumentWindowController.togglePhotoInfo(_:)), "i"),
            item("Show Path Bar", #selector(DocumentWindowController.togglePathBar(_:)), "p", [.command, .option]),
            .separator(),
            item("Zoom In", #selector(RowsView.zoomIn(_:)), "+"),
            item("Zoom Out", #selector(RowsView.zoomOut(_:)), "-"),
            item("Actual Size", #selector(RowsView.zoomActual(_:)), "0"),
            item("Zoom to Fit", #selector(ImageContentView.zoomFit(_:)), "9"),
            .separator(),
            appearance,
            web,
            {
                let i = item("Show Photo Folders as a Grid", #selector(togglePhotoGrid(_:)))
                i.target = self
                return i
            }(),
            {
                let i = item("Show Hidden Files", #selector(toggleHidden(_:)), ".", [.command, .shift])
                i.target = self
                return i
            }(),
            {
                let sorting = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
                let choices = NSMenu(title: "Sort By")
                for by in FolderSort.allCases {
                    let i = item(by.title, #selector(chooseSort(_:)))
                    i.target = self
                    i.representedObject = by.rawValue
                    choices.addItem(i)
                }
                sorting.submenu = choices
                return sorting
            }(),
            {
                let i = item("Stack RAW + JPEG Pairs", #selector(toggleStacking(_:)))
                i.target = self
                return i
            }(),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ]))
        // macOS adds Show Tab Bar, Merge All Windows and Move Tab to New Window to this menu itself.
        main.addItem(menu("Go", [
            item("Back", #selector(DocumentWindowController.goBack(_:)), "["),
            item("Forward", #selector(DocumentWindowController.goForward(_:)), "]"),
            item("Enclosing Folder", #selector(DocumentWindowController.goUp(_:)), String(UnicodeScalar(NSUpArrowFunctionKey)!)),
            .separator(),
            { let i = item("Home", #selector(goHome(_:)), "h", [.command, .shift]); i.target = self; return i }(),
            { let i = item("Desktop", #selector(goDesktop(_:)), "d", [.command, .shift]); i.target = self; return i }(),
            { let i = item("Documents", #selector(goDocuments(_:)), "o", [.command, .shift]); i.target = self; return i }(),
            { let i = item("Downloads", #selector(goDownloads(_:)), "l", [.command, .option]); i.target = self; return i }(),
            { let i = item("Computer", #selector(goComputer(_:)), "c", [.command, .shift]); i.target = self; return i }(),
            .separator(),
            item("Go to File…", #selector(DocumentWindowController.quickOpen(_:)), "p"),
            item("Search in Files…", #selector(DocumentWindowController.searchFiles(_:)), "f", [.command, .shift]),
        ]))
        let window = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Show Next Tab", #selector(NSWindow.selectNextTab(_:)), "}"),
            item("Show Previous Tab", #selector(NSWindow.selectPreviousTab(_:)), "{"),
            item("Show All Tabs", #selector(NSWindow.toggleTabOverview(_:)), "\\", [.command, .shift]),
        ])
        main.addItem(window)
        NSApp.windowsMenu = window.submenu
        return main
    }
}

// Windows are never restored, so macOS must not hold launch behind its
// "reopen windows after an unexpected quit?" prompt.
UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "NSQuitAlwaysKeepsWindows": false])
Trace.mark("main")
// The first renderer is launched while AppKit starts up, unless this run is a test of what the renderers do when first needed.
if !CommandLine.arguments.contains("--selftest"), !CommandLine.arguments.contains("--uitest") { Renderer.shared.warm() }
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
