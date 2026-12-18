import AppKit
import CoreText

/// `Anything --uitest` drives the real views with synthesised clicks, drags and
/// keys, inside the real sandbox and against the real renderer, and checks what
/// ends up selected and copied. Copies go to a private pasteboard.
enum UITest {
    /// While the test runs, closing a window must not quit the app.
    static var running = false

    static func run() {
        running = true
        clipboard = NSPasteboard.withUniqueName()
        Thread.detachNewThread {
            var failures = 0
            func check(_ name: String, _ ok: Bool, _ detail: String = "") {
                print("\(ok ? "PASS" : "FAIL")  \(name)\(ok || detail.isEmpty ? "" : "  [\(detail)]")")
                if !ok { failures += 1 }
            }
            func main<T>(_ body: () -> T) -> T { DispatchQueue.main.sync(execute: body) }
            func wait(seconds: Double = 8, _ condition: @escaping () -> Bool) -> Bool {
                let deadline = Date().addingTimeInterval(seconds)
                while Date() < deadline {
                    if main(condition) { return true }
                    usleep(40_000)
                }
                return false
            }
            let tmp = FileManager.default.temporaryDirectory
            func file(_ name: String, _ text: String) -> URL {
                let url = tmp.appendingPathComponent(name)
                try? Data(text.utf8).write(to: url)
                return url
            }
            func open(_ url: URL) -> DocumentWindowController {
                main {
                    let c = DocumentWindowController(url: url)
                    c.showWindow(nil)
                    return c
                }
            }
            func content<T: NSView>(_ c: DocumentWindowController, _ type: T.Type) -> T? {
                var found: T?
                _ = wait { found = c.testContent as? T; return found != nil }
                return found
            }
            func event(_ type: NSEvent.EventType, _ view: NSView, at p: NSPoint, window: Bool = false,
                       clicks: Int = 1, flags: NSEvent.ModifierFlags = []) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: window ? p : view.convert(p, to: nil), modifierFlags: flags,
                                   timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                   eventNumber: 0, clickCount: clicks, pressure: 1)!
            }
            /// Triggers a copy and waits for the private pasteboard to change.
            func copied(_ action: @escaping () -> Void) -> String {
                let before = main { clipboard.changeCount }
                main(action)
                _ = wait(seconds: 4) { clipboard.changeCount != before }
                return main { clipboard.string(forType: .string) ?? "" }
            }
            func shut(_ c: DocumentWindowController) { main { c.window?.performClose(nil) } }

            // --- Text: drag selection, select all, search in both directions
            let textDoc = open(file("ui.txt", "alpha beta\ngamma delta\nepsilon\n"))
            if let v = content(textDoc, TextRowsView.self), wait({ v.testReady }) {
                main {
                    v.layoutSubtreeIfNeeded()
                    v.mouseDown(with: event(.leftMouseDown, v, at: v.testPoint(row: 0, col: 6)))
                    v.mouseDragged(with: event(.leftMouseDragged, v, at: v.testPoint(row: 1, col: 5)))
                }
                check("text: drag selects across lines", copied { v.copy(nil) } == "beta\ngamma")
                main { v.selectAll(nil) }
                check("text: select all copies the whole file", copied { v.copy(nil) } == "alpha beta\ngamma delta\nepsilon")
                main { v.find("DELTA", backwards: false) }
                usleep(300_000)
                check("text: find selects the match", copied { v.copy(nil) } == "delta")
                // Backwards from "delta" the nearest "a" is the last letter of "gamma" (line 2, column 4).
                main { v.find("a", backwards: true) }
                usleep(300_000)
                let back = copied { v.copy(nil) }
                check("text: backward find selects the previous match", back == "a", "copied \(back.debugDescription)")
                // Shift-click extends from that match, which proves where it was.
                main { v.mouseDown(with: event(.leftMouseDown, v, at: v.testPoint(row: 1, col: 7), flags: .shift)) }
                let extended = copied { v.copy(nil) }
                check("text: shift-click extends the selection", extended == "a d", "copied \(extended.debugDescription)")
            } else {
                check("text: view loads", false)
            }
            main { textDoc.showHex(nil) }
            check("hex: mode switch", content(textDoc, HexRowsView.self) != nil)
            shut(textDoc)

            // --- Table: click, shift-click, arrow keys, column resize
            let tableDoc = open(file("ui.csv", "name,qty\napple,3\npear,5\nfig,8\n"))
            if let t = content(tableDoc, TableContentView.self), wait({ t.testGrid.testReady }) {
                let g = main { t.testGrid }
                main {
                    t.layoutSubtreeIfNeeded()
                    g.mouseDown(with: event(.leftMouseDown, g, at: g.testPoint(row: 0, col: 0)))
                    g.mouseDown(with: event(.leftMouseDown, g, at: g.testPoint(row: 1, col: 1), flags: .shift))
                }
                check("table: shift-click selects a block", copied { g.copy(nil) } == "apple\t3\npear\t5\n")
                main {
                    g.mouseDown(with: event(.leftMouseDown, g, at: g.testPoint(row: 1, col: 1)))
                    g.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: g.window?.windowNumber ?? 0, context: nil, characters: "",
                                                     charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125)!)
                }
                check("table: arrow key moves the selection", copied { g.copy(nil) } == "8")
                let before = main { g.testWidth(0) }
                main {
                    let edge = g.testEdgePoint(col: 0)
                    g.mouseDown(with: event(.leftMouseDown, g, at: edge))
                    g.mouseDragged(with: event(.leftMouseDragged, g, at: NSPoint(x: edge.x + 60, y: edge.y)))
                    g.mouseUp(with: event(.leftMouseUp, g, at: NSPoint(x: edge.x + 60, y: edge.y)))
                }
                check("table: dragging a header edge resizes the column", abs(main { g.testWidth(0) } - before - 60) < 1)
                main { t.find("PEAR", backwards: false) }
                usleep(400_000)
                check("table: find selects the cell", copied { g.copy(nil) } == "pear")
            } else {
                check("table: view loads", false)
            }
            shut(tableDoc)

            // --- PDF: select all, double-click a word
            let pdfURL = tmp.appendingPathComponent("ui.pdf")
            var box = CGRect(x: 0, y: 0, width: 400, height: 300)
            if let ctx = CGContext(pdfURL as CFURL, mediaBox: &box, nil) {
                ctx.beginPDFPage(nil)
                let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
                ctx.textPosition = CGPoint(x: 40, y: 200)
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(
                    string: "Hello brave world", attributes: [kCTFontAttributeName as NSAttributedString.Key: font])), ctx)
                ctx.endPDFPage()
                ctx.closePDF()
            }
            let pdfDoc = open(pdfURL)
            if let p = content(pdfDoc, PDFContentView.self), wait({ p.testHasText(0) }) {
                main { p.selectAll(nil) }
                check("pdf: select all copies the page text", copied { p.copy(nil) }.contains("Hello brave world"))
                main {
                    p.layoutSubtreeIfNeeded()
                    if let at = p.testWindowPoint(page: 0, index: 8) {
                        p.mouse(event(.leftMouseDown, p, at: at, window: true, clicks: 2), down: true)
                    }
                }
                check("pdf: double-click selects a word", copied { p.copy(nil) } == "brave")
                main {
                    if let a = p.testWindowPoint(page: 0, index: 0), let b = p.testWindowPoint(page: 0, index: 5) {
                        p.mouse(event(.leftMouseDown, p, at: a, window: true), down: true)
                        p.mouse(event(.leftMouseDragged, p, at: b, window: true), down: false)
                    }
                }
                check("pdf: drag selects characters", copied { p.copy(nil) } == "Hello")
            } else {
                check("pdf: text loads", false)
            }
            shut(pdfDoc)

            // --- JSON: the tree opens and expands
            let jsonDoc = open(file("ui.json", "{\"a\": [1, 2, 3], \"b\": {\"c\": true}}"))
            if let j = content(jsonDoc, JSONContentView.self) {
                // Root, its two keys, three array items and one nested key.
                check("json: small documents open expanded", wait { j.testRowCount == 7 }, "rows=\(main { j.testRowCount })")
            } else {
                check("json: view loads", false)
            }
            shut(jsonDoc)

            // --- Markdown renders
            let mdDoc = open(file("ui.md", "# Title\n\nSome **bold** text.\n"))
            if let m = content(mdDoc, MarkdownContentView.self) {
                check("markdown: renders text", wait { m.testString.contains("Title") && m.testString.contains("bold") })
            } else {
                check("markdown: view loads", false)
            }
            shut(mdDoc)

            // --- Tabs: files opened through the app join one window; reopening one does not duplicate it
            let tabA = file("tab-a.txt", "first\n"), tabB = file("tab-b.txt", "second\n")
            main { (NSApp.delegate as? AppDelegate)?.open([tabA, tabB]) }
            let tabbed = main { DocumentWindowController.all.filter { [tabA, tabB].contains($0.url) } }
            check("tabs: two files open as two tabs of one window",
                  tabbed.count == 2 && wait { tabbed[0].window?.tabbedWindows?.count == 2 },
                  "tabs=\(main { tabbed.first?.window?.tabbedWindows?.count ?? 0 })")
            check("tabs: the newest file is the selected tab", main { tabbed.first?.window?.tabGroup?.selectedWindow === tabbed.last?.window })
            main { (NSApp.delegate as? AppDelegate)?.open([tabA]) }
            check("tabs: reopening a file selects its tab instead of adding one",
                  main { DocumentWindowController.all.filter { $0.url == tabA }.count == 1 && tabbed[0].window?.tabGroup?.selectedWindow === tabbed[0].window })
            main { tabbed[1].window?.performClose(nil) }
            check("tabs: closing a tab leaves the other open", wait { DocumentWindowController.all.filter { [tabA, tabB].contains($0.url) }.count == 1 })
            tabbed.prefix(1).forEach(shut)

            // --- Folder: lists contents, folders first
            let folder = tmp.appendingPathComponent("ui-folder")
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent("zeta-dir"), withIntermediateDirectories: true)
            try? Data("a".utf8).write(to: folder.appendingPathComponent("beta.txt"))
            try? Data("b".utf8).write(to: folder.appendingPathComponent("alpha 10.txt"))
            try? Data("c".utf8).write(to: folder.appendingPathComponent("alpha 9.txt"))
            try? Data("h".utf8).write(to: folder.appendingPathComponent(".hidden"))
            let folderDoc = open(folder)
            if let f = content(folderDoc, FolderContentView.self) {
                check("folder: lists items, folders first, numbers in natural order",
                      wait { f.testNames == ["zeta-dir", "alpha 9.txt", "alpha 10.txt", "beta.txt"] }, "names=\(main { f.testNames })")
                // The same window is a browser: the tree mirrors the folder and drives the main pane.
                if let tree = main({ folderDoc.testSidebar }) {
                    check("browser: sidebar lists the folder", wait { tree.testVisibleNames == ["zeta-dir", "alpha 9.txt", "alpha 10.txt", "beta.txt"] },
                          "names=\(main { tree.testVisibleNames })")
                    main { tree.testSelect(named: "beta.txt") }
                    check("browser: selecting a file shows it in the same window",
                          content(folderDoc, TextRowsView.self) != nil && main { folderDoc.url.lastPathComponent } == "beta.txt")
                    check("browser: no extra window was opened", main { DocumentWindowController.all.filter { $0.url.path.contains("ui-folder") }.count } == 1)
                    // Arrowing through files: focus stays in the tree, and files passed over are released.
                    main {
                        tree.testFocus()
                        for name in ["alpha 9.txt", "alpha 10.txt", "beta.txt", "alpha 9.txt", "alpha 10.txt"] { tree.testSelect(named: name) }
                    }
                    check("browser: the last file selected is the one shown",
                          wait { folderDoc.url.lastPathComponent == "alpha 10.txt" && folderDoc.testContent is TextRowsView })
                    check("browser: keyboard focus stays in the sidebar", main { tree.testHasFocus })
                    // Switch files at the worst moment: after an open request has left for the renderer
                    // and before its reply. The renderer opens that file; it must be told to close it.
                    main {
                        folderDoc.testAfterSend = { tree.testSelect(named: "beta.txt") }
                        tree.testSelect(named: "alpha 9.txt")
                    }
                    _ = wait { folderDoc.url.lastPathComponent == "beta.txt" && folderDoc.testContent is TextRowsView }
                    usleep(600_000)
                    var held = -1
                    let asked = DispatchSemaphore(value: 0)
                    main { Renderer.shared.proxy.openCount { held = $0; asked.signal() } }
                    _ = asked.wait(timeout: .now() + 5)
                    check("browser: files skipped while scrubbing are closed in the renderer", held == 1, "renderer holds \(held) documents")
                    main { tree.testSelect(named: "zeta-dir") }
                    check("browser: selecting a folder lists it", content(folderDoc, FolderContentView.self) != nil)
                    main { folderDoc.toggleSidebar(nil) }
                    check("browser: the sidebar can be hidden", main { tree.superview?.isHidden } == true)
                } else {
                    check("browser: sidebar exists", false)
                }
            } else {
                check("folder: view loads", false)
            }
            shut(folderDoc)

            // --- Media: decoded in the sandbox, shown as surfaces, controlled from here
            let soundURL = tmp.appendingPathComponent("ui.aiff")
            try? FileManager.default.removeItem(at: soundURL)
            try? FileManager.default.copyItem(at: URL(fileURLWithPath: "/System/Library/Sounds/Glass.aiff"), to: soundURL)
            let audioDoc = open(soundURL)
            if let a = content(audioDoc, MediaContentView.self) {
                check("audio: opens in the sandboxed player", wait { a.testState.loaded && a.testState.duration > 0.2 })
                // Muted by seeking to the end first: this checks control flow without playing a sound aloud.
                main { a.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                        windowNumber: a.window?.windowNumber ?? 0, context: nil, characters: "",
                                                        charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124)!) }
                check("audio: arrow key seeks", wait { a.testState.time > 0.2 }, "time=\(main { a.testState.time })")
            } else {
                check("audio: view loads", false)
            }
            shut(audioDoc)

            let movieURL = tmp.appendingPathComponent("ui.mp4")
            if SelfTest.makeMovie(movieURL) {
                let videoDoc = open(movieURL)
                if let v = content(videoDoc, MediaContentView.self) {
                    check("video: first frame arrives while paused", wait { v.testState.loaded && v.testState.hasFrame })
                    check("video: does not start by itself", main { !v.testState.playing })
                    main { v.togglePlay() }
                    check("video: plays", wait { v.testState.playing || v.testState.time > 0.1 })
                    check("video: reaches the end and stops", wait { !v.testState.playing && v.testState.time > 0.8 },
                          "state=\(main { v.testState })")
                } else {
                    check("video: view loads", false)
                }
                shut(videoDoc)
            } else {
                check("video: fixture could be encoded", false)
            }

            // --- HTML: nothing reaches the web engine before consent
            UserDefaults.standard.set("ask", forKey: "WebRendering")
            let htmlDoc = open(file("ui.html", "<h1>Hello</h1>"))
            check("html: opens to the consent prompt, not the web view", content(htmlDoc, MessageView.self) != nil)
            check("html: no web view exists before consent", main { !(htmlDoc.testContent is WebContentView) })
            main { htmlDoc.renderOnce() }
            check("html: renders after consent", content(htmlDoc, WebContentView.self) != nil)
            shut(htmlDoc)
            UserDefaults.standard.removeObject(forKey: "WebRendering")

            print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }
    }
}
