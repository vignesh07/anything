import AppKit
import CoreText
import zlib

/// `Anything --uitest` drives the real views with synthesised clicks, drags and
/// keys, inside the real sandbox and against the real renderer, and checks what
/// ends up selected and copied. Copies go to a private pasteboard.
enum UITest {
    /// A ZIP archive with its members stored uncompressed: enough to exercise archive browsing
    /// from inside the sandbox, where no `zip` tool can be run.
    static func makeZip(_ files: [(String, Data)]) -> Data {
        func put(_ into: inout Data, _ value: Int, _ bytes: Int) {
            for k in 0..<bytes { into.append(UInt8((value >> (k * 8)) & 0xFF)) }
        }
        var out = Data(), central = Data()
        for (name, data) in files {
            let crc = Int(data.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) })
            let nameBytes = Data(name.utf8)
            let offset = out.count
            // Fields shared by the local header and the central directory entry.
            var shared = Data()
            for (value, bytes) in [(20, 2), (0, 2), (0, 2), (0, 2), (0x21, 2), (crc, 4), (data.count, 4), (data.count, 4), (nameBytes.count, 2), (0, 2)] {
                put(&shared, value, bytes)
            }
            put(&out, 0x0403_4B50, 4)
            out.append(shared)
            out.append(nameBytes)
            out.append(data)
            put(&central, 0x0201_4B50, 4)
            put(&central, 20, 2)
            central.append(shared)
            for (value, bytes) in [(0, 2), (0, 2), (0, 2), (0, 4), (offset, 4)] { put(&central, value, bytes) }
            central.append(nameBytes)
        }
        let directory = out.count
        out.append(central)
        for (value, bytes) in [(0x0605_4B50, 4), (0, 2), (0, 2), (files.count, 2), (files.count, 2), (central.count, 4), (directory, 4), (0, 2)] {
            put(&out, value, bytes)
        }
        return out
    }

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

            // --- Folder kinds: a link to a folder is a folder; a bundle is one item, whatever its extension
            let kinds = tmp.appendingPathComponent("ui-kinds")
            try? FileManager.default.removeItem(at: kinds)
            try? FileManager.default.createDirectory(at: kinds.appendingPathComponent("real-dir"), withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: kinds.appendingPathComponent("Helper.xpc"), withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: kinds.appendingPathComponent("My.app"), withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: kinds.appendingPathComponent("v1.2-notes"), withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(at: kinds.appendingPathComponent("link-to-dir"), withDestinationURL: kinds.appendingPathComponent("real-dir"))
            try? Data("x".utf8).write(to: kinds.appendingPathComponent("file.txt"))
            try? FileManager.default.createSymbolicLink(at: kinds.appendingPathComponent("link-to-file"), withDestinationURL: kinds.appendingPathComponent("file.txt"))
            let kindsDoc = open(kinds)
            if let k = content(kindsDoc, FolderContentView.self) {
                check("folder: symlinked folders and dotted folder names are folders; bundles are single items",
                      wait { k.testFolders == ["link-to-dir", "real-dir", "v1.2-notes"] && k.testNames.count == 7 },
                      "folders=\(main { k.testFolders }) all=\(main { k.testNames })")
            } else {
                check("folder kinds: view loads", false)
            }
            shut(kindsDoc)

            // --- Timings, on request: `--uitest-perf`
            if CommandLine.arguments.contains("--uitest-perf") {
                let big = tmp.appendingPathComponent("ui-100k")
                if ((try? FileManager.default.contentsOfDirectory(atPath: big.path))?.count ?? 0) < 100_000 {
                    try? FileManager.default.removeItem(at: big)
                    try? FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
                    let exts = ["txt", "png", "pdf", "swift", "json", "log", "csv", "md", "jpg", "zip"]
                    for i in 0..<100_000 { FileManager.default.createFile(atPath: big.appendingPathComponent("Report \((i * 7919) % 99_991) draft-\(i).\(exts[i % 10])").path, contents: nil) }
                }
                func timed(_ body: () -> Void) -> Double {
                    var best = Double.infinity
                    for _ in 0..<5 {
                        let t = Date()
                        body()
                        best = min(best, Date().timeIntervalSince(t) * 1000)
                    }
                    return best
                }
                var count = 0
                let scan = timed { count = DirectoryScanner.scan(big).entries.count }
                print(String(format: "PERF  read and sort a folder of %d files: %.0f ms (last run: read %.0f ms, sort %.0f ms)", count, scan,
                             DirectoryScanner.lastTimings.read, DirectoryScanner.lastTimings.sort))
                let bigDoc = open(big)
                if let f = content(bigDoc, FolderContentView.self), wait(seconds: 20, { f.testNames.count == 100_000 }) {
                    for (label, steps) in [("typing \"draft-12\" one key at a time", ["d", "dr", "dra", "draf", "draft", "draft-", "draft-1", "draft-12"]),
                                           ("a fresh 4-letter filter", ["", "json"]), ("a non-ASCII filter", ["", "é"])] {
                        var worst = 0.0
                        main { f.filter("") }
                        for step in steps {
                            let t = Date()
                            main { f.filter(step) }
                            worst = max(worst, Date().timeIntervalSince(t) * 1000)
                        }
                        print(String(format: "PERF  filter 100,000 names, %@: slowest keystroke %.1f ms", label, worst))
                    }
                }
                shut(bigDoc)
                // One frame of text: is redrawing every visible row each scroll tick affordable?
                var source = ""
                for i in 0..<4000 { source += "    let value\(i) = compute(input: \"row \(i)\", scale: \(i).5) // note \(i)\n" }
                let codeDoc = open(file("perf.swift", source))
                if let v = content(codeDoc, TextRowsView.self), wait({ v.testReady }) {
                    main {
                        codeDoc.window?.setContentSize(NSSize(width: 1400, height: 1000))
                        v.layoutSubtreeIfNeeded()
                    }
                    usleep(300_000)
                    let rows = main { v.visibleRows }
                    // Scroll a row at a time, as a slow fling does, redrawing fully each step.
                    var total = 0.0
                    let frames = 200
                    for step in 0..<frames {
                        main {
                            v.scroll(toTop: Double(step) * 0.5)
                            let t = Date()
                            v.display()
                            total += Date().timeIntervalSince(t) * 1000
                        }
                    }
                    print(String(format: "PERF  draw one frame of highlighted code (%d rows, 1400 x 1000): %.2f ms average over %d frames; a 120 Hz frame is 8.3 ms", rows, total / Double(frames), frames))
                }
                shut(codeDoc)
            }

            // --- Tabs: files opened through the app join one window; reopening one does not duplicate it
            let tabA = file("tab-a.txt", "first\n"), tabB = file("tab-b.txt", "second\n")
            main { (NSApp.delegate as? AppDelegate)?.open([tabA, tabB]) }
            let tabbed = main { DocumentWindowController.all.filter { [tabA, tabB].contains($0.url) } }
            check("tabs: two files open as two tabs of one window",
                  tabbed.count == 2 && wait { tabbed[0].window?.tabbedWindows?.count == 2 },
                  "tabs=\(main { tabbed.first?.window?.tabbedWindows?.count ?? 0 })")
            check("pool: two open files live in different renderer processes",
                  wait { tabbed[0].testDocument != 0 && tabbed[1].testDocument != 0 }
                      && main { Renderer.pool(of: tabbed[0].testDocument) != Renderer.pool(of: tabbed[1].testDocument) },
                  "pools=\(main { tabbed.map { Renderer.pool(of: $0.testDocument) } })")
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
                // Typing in the search field narrows the listing; clearing it restores everything.
                main { f.filter("ALPHA") }
                check("folder: filtering narrows the listing, ignoring case", main { f.testNames } == ["alpha 9.txt", "alpha 10.txt"])
                main { f.filter("") }
                check("folder: clearing the filter restores it", main { f.testNames.count } == 4)
                // A file created behind the app's back appears by itself, and disappears when removed.
                let added = folder.appendingPathComponent("gamma.txt")
                try? Data("g".utf8).write(to: added)
                check("folder: a new file appears without reloading", wait(seconds: 5) { f.testNames.contains("gamma.txt") })
                try? FileManager.default.removeItem(at: added)
                check("folder: a deleted file disappears", wait(seconds: 5) { !f.testNames.contains("gamma.txt") })
                // The same window is a browser: the tree mirrors the folder and drives the main pane.
                if let tree = main({ folderDoc.testSidebar }) {
                    check("browser: sidebar lists the folder", wait { tree.testVisibleNames == ["zeta-dir", "alpha 9.txt", "alpha 10.txt", "beta.txt"] },
                          "names=\(main { tree.testVisibleNames })")
                    main { tree.testSelect(named: "beta.txt") }
                    check("browser: selecting a file shows it in the same window",
                          content(folderDoc, TextRowsView.self) != nil && main { folderDoc.url.lastPathComponent } == "beta.txt")
                    check("browser: no extra window was opened", main { DocumentWindowController.all.filter { $0.url.path.contains("ui-folder") }.count } == 1)
                    main { folderDoc.goBack(nil) }
                    check("browser: Back returns to the folder", content(folderDoc, FolderContentView.self) != nil && main { folderDoc.url.lastPathComponent } == "ui-folder")
                    main { folderDoc.goForward(nil) }
                    check("browser: Forward returns to the file", content(folderDoc, TextRowsView.self) != nil && main { folderDoc.url.lastPathComponent } == "beta.txt")
                    main { folderDoc.goUp(nil) }
                    check("browser: Up goes to the enclosing folder, and stops at the root",
                          content(folderDoc, FolderContentView.self) != nil && main { folderDoc.goUp(nil); return folderDoc.url.lastPathComponent } == "ui-folder")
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
                        // Nothing may be answered from the window's recent-documents cache here:
                        // the point is a real request that goes stale in flight.
                        folderDoc.testDropKept()
                        folderDoc.testAfterSend = { tree.testSelect(named: "beta.txt") }
                        tree.testSelect(named: "alpha 9.txt")
                    }
                    _ = wait { folderDoc.url.lastPathComponent == "beta.txt" && folderDoc.testContent is TextRowsView }
                    usleep(600_000)
                    check("browser: a few recent files are kept open for instant return, never more than three",
                          main { folderDoc.testKeptCount } <= 3)
                    main { folderDoc.testDropKept() }
                    usleep(300_000)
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

            // --- Photos are marked by name during the scan, and only regular files can be photos
            let shots = tmp.appendingPathComponent("ui-shots")
            try? FileManager.default.removeItem(at: shots)
            try? FileManager.default.createDirectory(at: shots.appendingPathComponent("album.jpg"), withIntermediateDirectories: true)
            let longName = String(repeating: "n", count: 251) + ".jpg"
            let photoNames = ["a.JPG", "b.jpeg", "c.HeIc", "d.png", "e.cr3", "año.jpg", "f.tiff", "g.Rw2", longName]
            // Near misses and hostile names: no extension, a longer or shorter one, a trailing space,
            // a control character that differs from "2" only in the bit that case-folding sets,
            // full-width letters, and a bare extension with nothing before the dot (hidden anyway).
            let otherNames = ["notes.txt", "jpg", "x.jpgx", "x.jp", "y.jpg ", "z.cr\u{12}", "ｗ.ｊｐｇ", "v.jpg.txt", ".jpg", ".heic"]
            for name in photoNames + otherNames { try? Data("x".utf8).write(to: shots.appendingPathComponent(name)) }
            // Links are photos only when they lead to a regular file.
            try? FileManager.default.createSymbolicLink(at: shots.appendingPathComponent("link.jpg"), withDestinationURL: shots.appendingPathComponent("a.JPG"))
            try? FileManager.default.createSymbolicLink(at: shots.appendingPathComponent("dirlink.jpg"), withDestinationURL: shots.appendingPathComponent("album.jpg"))
            try? FileManager.default.createSymbolicLink(atPath: shots.appendingPathComponent("zero.png").path, withDestinationPath: "/dev/zero")
            try? FileManager.default.createSymbolicLink(atPath: shots.appendingPathComponent("dangling.heic").path, withDestinationPath: "/nowhere/at/all.heic")
            let madePipe = mkfifo(shots.appendingPathComponent("pipe.jpg").path, 0o600) == 0
            check("scan: fixture has a pipe named like a photo", madePipe)
            let scanned = DirectoryScanner.scan(shots)
            let marked = Set(scanned.entries.filter(\.isPhoto).map(\.name))
            check("scan: every entry is listed, hidden ones aside", scanned.entries.count == photoNames.count + otherNames.count - 2 + 6,
                  "count=\(scanned.entries.count)")
            check("scan: photos are marked by extension, in any case and any script", marked == Set(photoNames + ["link.jpg"]),
                  "extra=\(marked.subtracting(photoNames + ["link.jpg"]).sorted()) missing=\(Set(photoNames + ["link.jpg"]).subtracting(marked).sorted().map { $0.prefix(20) })")
            check("scan: a folder, a pipe, a device and a dangling link named like photos are not photos",
                  marked.isDisjoint(with: ["album.jpg", "dirlink.jpg", "pipe.jpg", "zero.png", "dangling.heic"]))
            check("scan: the photo count matches the marks", scanned.photos == marked.count, "photos=\(scanned.photos)")
            if let local = scanned.entries.first(where: { $0.name == "d.png" }) {
                let cloud = local.markedCloudOnly()
                check("scan: an entry can be marked cloud-only for tests", !local.isCloudOnly && cloud.isCloudOnly && cloud.isPhoto && cloud.name == "d.png")
            } else {
                check("scan: d.png is listed", false)
            }

            // --- Folder model: one reading of a folder, whatever shows it
            let previousChoice = UserDefaults.standard.object(forKey: "GridForPhotoFolders")
            UserDefaults.standard.removeObject(forKey: "GridForPhotoFolders")
            let mixed = tmp.appendingPathComponent("ui-model")
            try? FileManager.default.removeItem(at: mixed)
            for sub in ["one", "two", "three.png"] { try? FileManager.default.createDirectory(at: mixed.appendingPathComponent(sub), withIntermediateDirectories: true) }
            for i in 0..<4 {
                try? Data("p".utf8).write(to: mixed.appendingPathComponent("photo \(i).jpg"))
                try? Data("t".utf8).write(to: mixed.appendingPathComponent("text \(i).txt"))
            }
            var ready = 0, emptyAtFirst = false
            let model = main { () -> FolderModel in
                let m = FolderModel(url: mixed)
                m.whenLoaded { ready += 1 }
                emptyAtFirst = !m.isLoaded && ready == 0 && m.entries.isEmpty
                return m
            }
            check("model: nothing is reported before the folder is read", emptyAtFirst)
            check("model: whenLoaded runs once the first read lands", wait { model.isLoaded } && main { ready } == 1)
            main { model.whenLoaded { ready += 1 } }
            check("model: whenLoaded runs at once on a model already read", main { ready } == 2)
            check("model: counts items and photos", main { model.total == 11 && model.entries.count == 11 && model.photoCount == 4 },
                  "total=\(main { model.total }) photos=\(main { model.photoCount })")
            check("model: eight files, half of them photos, suggest the grid; folders do not count", main { model.suggestedMode == .grid })
            main { FolderModel.opensPhotoFoldersAsGrid = false }
            check("model: the grid is never suggested once the preference is off", main { model.suggestedMode == .list })
            main { FolderModel.opensPhotoFoldersAsGrid = true }
            var changes = 0
            main { model.onChange = { changes += 1 } }
            main { model.filter("PHOTO") }
            check("model: filtering narrows what is shown and says so once",
                  main { model.entries.map(\.name) == (0..<4).map { "photo \($0).jpg" } && model.all.count == 11 && changes == 1 })
            check("model: counts describe the whole folder, not the filter", main { model.photoCount == 4 && model.total == 11 && model.suggestedMode == .grid })
            main { model.filter("") }
            // Fewer than eight files: too few to call it a photo folder, even when every file is one.
            try? FileManager.default.removeItem(at: mixed.appendingPathComponent("text 0.txt"))
            check("model: follows the folder, and seven files suggest a list", wait(seconds: 5) { model.total == 10 && model.suggestedMode == .list })
            for name in ["text 0.txt", "text 4.txt"] { try? Data("t".utf8).write(to: mixed.appendingPathComponent(name)) }
            check("model: photos in the minority suggest a list", wait(seconds: 5) { model.total == 12 && model.photoCount == 4 } && main { model.suggestedMode == .list })
            try? Data("p".utf8).write(to: mixed.appendingPathComponent("photo 4.HEIC"))
            check("model: back to half, the grid again", wait(seconds: 5) { model.photoCount == 5 && model.suggestedMode == .grid })
            // A read that finds the same listing must not disturb whatever is showing it.
            usleep(400_000)
            var (scans, seen) = main { (model.testScans, model.testChanges) }
            main {
                changes = 0
                model.rescan()
            }
            check("model: a re-read that finds nothing new changes nothing",
                  wait { model.testScans > scans } && main { model.testChanges == seen && changes == 0 })
            // Rewriting a file in place sends the folder no event; the next read still notices.
            try? Data("a much longer text".utf8).write(to: mixed.appendingPathComponent("text 1.txt"))
            (scans, seen) = main { (model.testScans, model.testChanges) }
            main { model.rescan() }
            check("model: a re-read picks up a file that grew",
                  wait { model.testScans > scans } && main { model.testChanges == seen + 1 && model.entries.first { $0.name == "text 1.txt" }?.size == 18 })
            // Several requests while one read is running fold into one more, and all of them land.
            scans = main { model.testScans }
            main { for _ in 0..<5 { model.rescan() } }
            usleep(600_000)
            check("model: overlapping re-reads run one at a time", main { model.testScans } == scans + 2, "ran \(main { model.testScans } - scans)")
            let missing = main { FolderModel(url: tmp.appendingPathComponent("ui-no-such-folder")) }
            check("model: a folder that cannot be read is empty, not an error",
                  wait { missing.isLoaded } && main { missing.entries.isEmpty && missing.total == 0 && missing.suggestedMode == .list })
            if let previousChoice { UserDefaults.standard.set(previousChoice, forKey: "GridForPhotoFolders") } else { UserDefaults.standard.removeObject(forKey: "GridForPhotoFolders") }

            // --- The window keeps the model of the folder it last listed: coming back restores the listing
            final class Released { weak var model: FolderModel? }
            let released = Released()
            let many = tmp.appendingPathComponent("ui-kept")
            try? FileManager.default.removeItem(at: many)
            try? FileManager.default.createDirectory(at: many.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try? Data("inner\n".utf8).write(to: many.appendingPathComponent("sub/inner.txt"))
            try? Data("other\n".utf8).write(to: many.appendingPathComponent("sub/other.txt"))
            for i in 1...300 { try? Data("file \(i)\n".utf8).write(to: many.appendingPathComponent(String(format: "item %03d.txt", i))) }
            let keptDoc = open(many)
            // In its own scope, so that nothing here still holds the model when the window lets it go.
            listing: do {
                guard let list = content(keptDoc, FolderContentView.self), wait({ list.testNames.count == 301 }) else {
                    check("kept: view loads", false)
                    break listing
                }
                let model = main { list.testModel }
                released.model = model
                check("kept: the list shows the window's model", main { keptDoc.testFolderModel === model })
                var atRest = false
                main {
                    keptDoc.window?.layoutIfNeeded()
                    atRest = list.testTopRow == 0 && list.testRowUnderHeader == 0
                    list.testScroll(toRow: 180)
                    list.testSelect(["item 185.txt", "item 190.txt"])
                }
                check("kept: a new listing starts at the top", atRest)
                check("kept: the list scrolls", main { list.testTopRow == 180 && list.testRowUnderHeader == 180 },
                      "top=\(main { list.testTopRow }) on screen=\(main { list.testRowUnderHeader })")
                main { keptDoc.navigate(to: many.appendingPathComponent("item 185.txt")) }
                check("kept: a file opens in place of the list", content(keptDoc, TextRowsView.self) != nil)
                check("kept: the model stays with the window while a file is shown", main { keptDoc.testFolderModel === model })
                // While the list is away: one file arrives, and one is rewritten in place.
                try? Data("new\n".utf8).write(to: many.appendingPathComponent("item 999.txt"))
                try? Data("rewritten, and longer than before\n".utf8).write(to: many.appendingPathComponent("item 190.txt"))
                main { keptDoc.goBack(nil) }
                guard let again = content(keptDoc, FolderContentView.self) else {
                    check("kept: Back returns to a list", false)
                    break listing
                }
                check("kept: Back builds a new list over the same model", again !== list && main { again.testModel === model && keptDoc.testFolderModel === model })
                check("kept: the scroll position comes back", wait { again.testTopRow == 180 && again.testRowUnderHeader == 180 },
                      "top=\(main { again.testTopRow }) on screen=\(main { again.testRowUnderHeader })")
                check("kept: the selection comes back", main { again.testSelectedNames } == ["item 185.txt", "item 190.txt"], "selected=\(main { again.testSelectedNames })")
                check("kept: a file added while the list was away is in it", wait(seconds: 5) { again.testNames.contains("item 999.txt") })
                check("kept: a file rewritten while the list was away shows its new size",
                      wait(seconds: 5) { model.entries.first { $0.name == "item 190.txt" }?.size == 34 })
                check("kept: the refresh on return leaves scroll and selection alone",
                      main { again.testTopRow == 180 && again.testSelectedNames == ["item 185.txt", "item 190.txt"] })
                // A filter is part of where the listing was left.
                main { again.filter("item 29") }
                check("kept: filter narrows", main { again.testNames.count } == 10)
                main { keptDoc.navigate(to: many.appendingPathComponent("item 295.txt")) }
                check("kept: the search field is cleared for the file", content(keptDoc, TextRowsView.self) != nil && main { keptDoc.testSearchText.isEmpty })
                main { keptDoc.goUp(nil) }
                if let filtered = content(keptDoc, FolderContentView.self) {
                    check("kept: Up returns to the filtered list, and the field says what it is filtered by",
                          main { filtered.testNames.count == 10 && keptDoc.testSearchText == "item 29" },
                          "rows=\(main { filtered.testNames.count }) field=\(main { keptDoc.testSearchText })")
                    main { filtered.filter("") }
                    check("kept: clearing the filter restores the listing", main { filtered.testNames.count } == 302)
                } else {
                    check("kept: Up returns to a list", false)
                }
                // What was saved may no longer fit: the folder shrank, or a selected file is gone.
                main { keptDoc.navigate(to: many.appendingPathComponent("item 001.txt")) }
                check("kept: another file opens", content(keptDoc, TextRowsView.self) != nil)
                main {
                    model.top = 1_000_000
                    model.selectedNames = ["item 300.txt", "no longer here.txt"]
                    keptDoc.goBack(nil)
                }
                if let last = content(keptDoc, FolderContentView.self) {
                    check("kept: a saved position past the end lands on the last rows, and a vanished selection is dropped",
                          wait { last.testTopRow > 250 && last.testTopRow < 302 && last.testRowUnderHeader > 250 } && main { last.testSelectedNames } == ["item 300.txt"],
                          "top=\(main { last.testTopRow }) selected=\(main { last.testSelectedNames })")
                } else {
                    check("kept: Back returns to a list again", false)
                }
            }
            // Another folder takes the window: the first folder's model, and its watch on the disk, go.
            main {
                keptDoc.navigate(to: many.appendingPathComponent("sub"))
                // Typed at once, before the new folder can have been read.
                keptDoc.testType("INN")
            }
            // The list on screen until the new folder has been read is still the old one.
            var inner: FolderContentView?
            _ = wait { inner = keptDoc.testContent as? FolderContentView; return inner?.testModel.url.lastPathComponent == "sub" }
            if let inner {
                check("kept: text typed while a folder was being read filters it when it arrives",
                      main { inner.testNames == ["inner.txt"] && keptDoc.testSearchText == "INN" }, "names=\(main { inner.testNames })")
                main { keptDoc.testType("") }
                check("kept: clearing the field lists the whole folder", main { inner.testNames } == ["inner.txt", "other.txt"])
                check("kept: another folder gets its own model", main { keptDoc.testFolderModel === inner.testModel })
                check("kept: the model of the folder left behind is released", wait { released.model == nil })
            } else {
                check("kept: the other folder is listed", false)
            }
            // The folder vanishes while one of its files is on screen: going back must say so, not crash.
            main { keptDoc.navigate(to: many.appendingPathComponent("sub/inner.txt")) }
            check("kept: a file in the other folder opens", content(keptDoc, TextRowsView.self) != nil)
            try? FileManager.default.removeItem(at: many)
            main { keptDoc.goBack(nil) }
            check("kept: going back to a folder that was deleted shows a message", content(keptDoc, MessageView.self) != nil)
            shut(keptDoc)

            // --- Archives: look inside, and inside what is inside, without extracting anything
            let nested = makeZip([("deep.txt", Data("deep inside\n".utf8))])
            let zipURL = tmp.appendingPathComponent("ui.zip")
            try? makeZip([("inner/hello.txt", Data("hello there\n".utf8)), ("nested.zip", nested)]).write(to: zipURL)
            let zipDoc = open(zipURL)
            if let listing = content(zipDoc, ArchiveContentView.self) {
                check("archive: lists its contents", wait { listing.testNames == ["inner/hello.txt", "nested.zip"] }, "names=\(main { listing.testNames })")
                main { zipDoc.go(to: Location(url: zipURL, members: ["inner/hello.txt"])) }
                if let t = content(zipDoc, TextRowsView.self), wait({ t.testReady }) {
                    main { t.selectAll(nil) }
                    check("archive: a file inside opens in the same window", copied { t.copy(nil) } == "hello there")
                    check("archive: the window is titled after the item", main { zipDoc.window?.title } == "hello.txt")
                } else {
                    check("archive: a file inside opens", false)
                }
                main { zipDoc.goBack(nil) }
                check("archive: Back returns to the listing", content(zipDoc, ArchiveContentView.self) != nil)
                main { zipDoc.go(to: Location(url: zipURL, members: ["nested.zip", "deep.txt"])) }
                if let t = content(zipDoc, TextRowsView.self), wait({ t.testReady }) {
                    main { t.selectAll(nil) }
                    check("archive: a file inside an archive inside an archive opens", copied { t.copy(nil) } == "deep inside")
                } else {
                    check("archive: nested file opens", false)
                }
                main { zipDoc.goUp(nil) }
                if let inner = content(zipDoc, ArchiveContentView.self) {
                    check("archive: Up from a nested file lists the nested archive", wait { inner.testNames == ["deep.txt"] })
                } else {
                    check("archive: Up reaches the nested archive", false)
                }
                main { zipDoc.go(to: Location(url: zipURL, members: ["missing.txt"])) }
                check("archive: a missing item shows a message, not a crash", content(zipDoc, MessageView.self) != nil)
                main { zipDoc.goBack(nil) }
                _ = content(zipDoc, ArchiveContentView.self)
                usleep(500_000)
                // Going back into the nested archive reuses what is already open in the renderer.
                var before = -1
                let first = DispatchSemaphore(value: 0)
                main { Renderer.shared.proxy.openCount { before = $0; first.signal() } }
                _ = first.wait(timeout: .now() + 5)
                check("archive: the archive stays open while browsing inside it", before > 1, "renderer holds \(before)")
                main { zipDoc.testDropKept() }
                usleep(300_000)
                var open = -1
                let counted = DispatchSemaphore(value: 0)
                main { Renderer.shared.proxy.openCount { open = $0; counted.signal() } }
                _ = counted.wait(timeout: .now() + 5)
                check("archive: containers passed through are closed in the renderer", open == 1, "renderer holds \(open) documents")
            } else {
                check("archive: view loads", false)
            }
            shut(zipDoc)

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
