import AppKit
import Shared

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
    private var opensInTabs: Bool { UserDefaults.standard.object(forKey: "OpenInTabs") as? Bool ?? true }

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
        if reopensLastLocation, let last = RecentPlaces.all.first { browser.reopen(last, patience: patience) }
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
            item("Go to File…", #selector(DocumentWindowController.quickOpen(_:)), "p"),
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
