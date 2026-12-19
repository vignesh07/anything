import AppKit
import Shared

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var welcome: NSWindow?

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

    @objc func chooseWebRendering(_ sender: NSMenuItem) {
        WebRendering.current = WebRendering(rawValue: sender.representedObject as? String ?? "") ?? .ask
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(chooseAppearance(_:)) {
            item.state = item.representedObject as? String == appearanceChoice ? .on : .off
        }
        if item.action == #selector(toggleOpenInTabs(_:)) { item.state = opensInTabs ? .on : .off }
        if item.action == #selector(togglePhotoGrid(_:)) { item.state = FolderModel.opensPhotoFoldersAsGrid ? .on : .off }
        if item.action == #selector(chooseWebRendering(_:)) {
            item.state = item.representedObject as? String == WebRendering.current.rawValue ? .on : .off
        }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        applyAppearance()
        if CommandLine.arguments.contains("--selftest") { return SelfTest.run() }
        if CommandLine.arguments.contains("--uitest") { return UITest.run() }
        if DocumentWindowController.all.isEmpty { showWelcome() }
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) { open(urls) }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !UITest.running }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { false }

    /// Files open as tabs of the frontmost document window unless the user prefers separate windows.
    private var opensInTabs: Bool { UserDefaults.standard.object(forKey: "OpenInTabs") as? Bool ?? true }

    @objc func toggleOpenInTabs(_ sender: Any?) { UserDefaults.standard.set(!opensInTabs, forKey: "OpenInTabs") }

    func open(_ urls: [URL]) {
        for url in urls {
            if let existing = DocumentWindowController.all.first(where: { $0.url == url }) {
                // Already open: bring its tab forward rather than opening it twice.
                existing.window?.makeKeyAndOrderFront(nil)
                continue
            }
            // The window that should receive the new tab, found before the new one exists.
            let host = (NSApp.keyWindow?.windowController as? DocumentWindowController)?.window
                ?? DocumentWindowController.all.last?.window
            let controller = DocumentWindowController(url: url)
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
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        }
        if !DocumentWindowController.all.isEmpty {
            welcome?.orderOut(nil)
            welcome = nil
        }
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

    private func showWelcome() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 380),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        let button = NSButton(title: "Open…", target: self, action: #selector(openDocument(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.keyEquivalent = "\r"
        let drop = DropView(frame: window.contentLayoutRect)
        let message = MessageView(
            symbol: "square.and.arrow.down.on.square", title: "Drop anything here",
            detail: "Any file, any size. It is read in a sandbox that has no network and no access to your disk.",
            buttons: [button])
        message.frame = drop.bounds
        message.autoresizingMask = [.width, .height]
        drop.addSubview(message)
        window.contentView = drop
        window.center()
        window.makeKeyAndOrderFront(nil)
        welcome = window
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

            App — draws the window, never parses files:
            \(app["network"] == true ? "•  allowed" : "✓ blocked")   Network access (needed by the HTML engine and updates)
            \(line("Reading your home folder", app["readHome"]))
            \(line("Writing to disk", app["writeDisk"]))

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
                let i = item("Open Files in Tabs", #selector(toggleOpenInTabs(_:)))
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
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ]))
        // macOS adds Show Tab Bar, Merge All Windows and Move Tab to New Window to this menu itself.
        main.addItem(menu("Go", [
            item("Back", #selector(DocumentWindowController.goBack(_:)), "["),
            item("Forward", #selector(DocumentWindowController.goForward(_:)), "]"),
            item("Enclosing Folder", #selector(DocumentWindowController.goUp(_:)), String(UnicodeScalar(NSUpArrowFunctionKey)!)),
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
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
