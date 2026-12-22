import AppKit
import CoreText
import ImageIO
import IOSurface
import Shared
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

    /// Writes a picture file of one flat colour, so that a thumbnail can be told from every other
    /// by a single pixel. Encoding is the app's to do; decoding never is.
    static func makePhoto(_ url: URL, type: String = "public.jpeg", width: Int = 1600, height: Int = 1200,
                          bgr: [UInt8], thumbnail: Bool = false, orientation: Int? = nil) -> Bool {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else { return false }
        ctx.setFillColor(CGColor(srgbRed: CGFloat(bgr[2]) / 255, green: CGFloat(bgr[1]) / 255, blue: CGFloat(bgr[0]) / 255, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var properties: [CFString: Any] = [kCGImageDestinationEmbedThumbnail: thumbnail]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        guard let image = ctx.makeImage() else { return false }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    /// Writes a 12-megapixel picture with the detail of a photograph: slow waves of colour under
    /// fine noise, so that it costs a decoder what a real one does.
    static func makeScene(_ url: URL, type: String, seed: UInt64, thumbnail: Bool) -> Bool {
        let w = 4032, h = 3024
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let base = ctx.data, let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else { return false }
        let p = base.assumingMemoryBound(to: UInt8.self)
        var s = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        let fx = Double(seed % 7 + 2), fy = Double(seed % 5 + 3)
        let across = (0..<w).map { cos(Double($0) / Double(w) * fx) }
        for y in 0..<h {
            let vy = sin(Double(y) / Double(h) * fy)
            for x in 0..<w {
                s ^= s << 13
                s ^= s >> 7
                s ^= s << 17
                let n = Int(s & 15) - 8, vx = across[x], o = (y * w + x) * 4
                p[o] = UInt8(max(0, min(255, Int(128 + 100 * vx) + n)))
                p[o + 1] = UInt8(max(0, min(255, Int(128 + 100 * vy) + n)))
                p[o + 2] = UInt8(max(0, min(255, Int(128 + 60 * vx * vy) + Int(seed * 29 % 60) + n)))
                p[o + 3] = 255
            }
        }
        guard let image = ctx.makeImage() else { return false }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85, kCGImageDestinationEmbedThumbnail: thumbnail] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    /// The memory this process is charged with, as Activity Monitor counts it.
    static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
    }

    /// While the test runs, closing a window must not quit the app.
    static var running = false

    static func run() {
        running = true
        clipboard = NSPasteboard.withUniqueName()
        // The places the user opened are theirs. What is opened here is remembered under another name, and forgotten at the end.
        RecentPlaces.key = "UITestRecentPlaces"
        // Nobody is looking at these windows, and they may not even be on a screen. Left alone,
        // macOS would decide the app is idle and slow it and its renderers down part of the way through.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Driving the views under test")
        // Windows here are sized to suit the checks; the size the user left theirs at is put back at the end.
        let userFrame = UserDefaults.standard.string(forKey: "NSWindow Frame Document")
        Thread.detachNewThread {
            var failures = 0
            func check(_ name: String, _ ok: Bool, _ detail: String = "") {
                print("\(ok ? "PASS" : "FAIL")  \(name)\(ok || detail.isEmpty ? "" : "  [\(detail)]")")
                if !ok { failures += 1 }
            }
            // Safe to call from the main thread too: a helper that hops to it is often used inside
            // a condition that is already being run there, and waiting on oneself is a crash.
            func main<T>(_ body: () -> T) -> T { Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body) }
            // Every check that names an order means the order by name. The user's own is put back at the end.
            // A file opened alone stays alone unless a check turns this on: here every folder is the app's own and can be read.
            main { DocumentWindowController.attachesSidebarUnasked = false }
            let usersSort = main { FolderModel.sort }, usersHidden = main { DirectoryScanner.showsHidden }
            main { FolderModel.sort = (.name, true); DirectoryScanner.showsHidden = false }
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

            // --- Text: a line is laid out once, and laid out again only when its own text changes
            let longDoc = open(file("ui-long.txt", (0..<600).map { "row \($0) of six hundred" }.joined(separator: "\n") + "\n"))
            if let v = content(longDoc, TextRowsView.self), wait({ v.testReady }) {
                // Rows arrive 256 at a time. From row 230 the screen shows the end of one lot and the start of the next, which has to be fetched.
                let (before, drawn) = main { () -> (Int, Int) in
                    v.layoutSubtreeIfNeeded()
                    let before = v.testLayouts
                    v.scroll(toTop: 230)
                    v.display()
                    return (before, v.testRowsDrawn)
                }
                let first = main { v.testLayouts } - before
                let arrived = wait { v.testHasRows(from: 256) }
                main { v.display() }
                let both = main { v.testLayouts } - before
                check("text cache: rows that arrive do not undo the lines already on screen", arrived && drawn > 30 && first == 26 && both == drawn,
                      "\(drawn) rows drawn; \(first) lines laid out before the rest arrived, \(both) after")
                main { v.display() }
                check("text cache: a frame with nothing new lays out nothing", main { v.testLayouts } - before == both)
                // The same rows again with other text, as when a file still being indexed has grown.
                let (gone, beside, redone, again) = main { () -> (Bool, Bool, Int?, Int) in
                    let was = v.testLayouts
                    v.testTake(chunk: 1, rows: ["new"])
                    let gone = v.testKeptLine(256) == nil && v.testKeptLine(257) == nil, beside = v.testKeptLine(255) != nil
                    v.display()
                    return (gone, beside, v.testKeptLine(256), v.testLayouts - was)
                }
                check("text cache: rows whose text changed are laid out again, and only those", gone && beside && redone == 3 && again == 1,
                      "dropped=\(gone) neighbour kept=\(beside) new line of \(redone.map(String.init) ?? "no") characters, \(again) laid out")
            } else {
                check("text cache: view loads", false)
            }
            shut(longDoc)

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

            // --- Set up for the photo checks further down, and for their timings, which come first
            let savedCell = UserDefaults.standard.object(forKey: "GridCellSize")
            let savedGrid = UserDefaults.standard.object(forKey: "GridForPhotoFolders")
            UserDefaults.standard.removeObject(forKey: "GridCellSize")
            UserDefaults.standard.removeObject(forKey: "GridForPhotoFolders")
            let loader = main { ThumbnailLoader.shared }
            func press(_ code: UInt16, _ view: NSView, flags: NSEvent.ModifierFlags = []) {
                main {
                    view.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                        windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: "",
                                                        charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
                }
            }
            func click(_ grid: PhotoGridView, _ index: Int, flags: NSEvent.ModifierFlags = [], clicks: Int = 1) {
                main { grid.mouseDown(with: event(.leftMouseDown, grid, at: grid.testPoint(index: index), clicks: clicks, flags: flags)) }
            }
            /// A window the size the checks below assume: four 160-point tiles across beside the sidebar.
            func size(_ c: DocumentWindowController, _ width: CGFloat = 980, _ height: CGFloat = 720) {
                main {
                    // The sizes checks ask for are of the space a file is shown in, which the path bar is not part of.
                    c.window?.setContentSize(NSSize(width: width, height: height + (DocumentWindowController.showsPathBar ? PathBar.height : 0)))
                    c.window?.layoutIfNeeded()
                }
            }
            /// Blue, green and red of the picture numbered `k`: different for every one.
            func color(_ k: Int) -> [UInt8] { [UInt8(k * 193 % 256), UInt8(k * 97 % 256), UInt8(k * 53 % 256)] }
            func near(_ pixel: [UInt8]?, _ k: Int) -> Bool {
                guard let pixel, pixel.count == 4 else { return false }
                return zip(pixel, color(k)).allSatisfy { abs(Int($0) - Int($1)) <= 14 }
            }
            func tiles(_ grid: PhotoGridView, _ names: [String]) -> [String] { main { names.map(grid.testTile) } }
            func sent(_ url: URL) -> Int { main { loader.testSent[url.path] ?? 0 } }

            // --- Timings for photos, on request. Before anything else large, so that the thumbnail renderers
            // have not been started and the memory counted at the end is what browsing photos takes.
            if CommandLine.arguments.contains("--uitest-perf") {
                let originals = tmp.appendingPathComponent("ui-perf-photos"), library = tmp.appendingPathComponent("ui-perf-50k")
                func entries(_ url: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }
                if entries(originals).count != 100 {
                    try? FileManager.default.removeItem(at: originals)
                    try? FileManager.default.removeItem(at: library)
                    try? FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
                    // 60 JPEG and 40 HEIC, half of each carrying a preview. Four at a time: each is 48 MB of pixels while it is made.
                    let began = Date(), slots = DispatchSemaphore(value: 4), all = DispatchGroup()
                    for i in 0..<100 {
                        slots.wait()
                        DispatchQueue.global().async(group: all) {
                            let heic = i % 5 >= 3
                            let name = String(format: "%@-%@-%02d.%@", heic ? "heic" : "jpeg", i % 2 == 0 ? "preview" : "plain", i, heic ? "heic" : "jpg")
                            _ = makeScene(originals.appendingPathComponent(name), type: heic ? "public.heic" : "public.jpeg", seed: UInt64(i + 1), thumbnail: i % 2 == 0)
                            slots.signal()
                        }
                    }
                    all.wait()
                    print(String(format: "PERF  made 100 photos of 12 megapixels in %.0f s", Date().timeIntervalSince(began)))
                }
                let sources = entries(originals)
                if entries(library).count != 50_000 {
                    try? FileManager.default.removeItem(at: library)
                    try? FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
                    // The same hundred files under 50,000 names: every name is a real photo, and the disk holds them once.
                    // Taken in a scattered order, so that every screenful is a mix of the four kinds.
                    for i in 0..<50_000 {
                        autoreleasepool {
                            let from = sources[(i * 37) % sources.count]
                            _ = link(originals.appendingPathComponent(from).path, library.appendingPathComponent(String(format: "IMG_%05d.%@", i, (from as NSString).pathExtension)).path)
                        }
                    }
                }
                let bytes = sources.reduce(Int64(0)) { $0 + (((try? FileManager.default.attributesOfItem(atPath: originals.appendingPathComponent($1).path))?[.size] as? NSNumber)?.int64Value ?? 0) }
                print("PERF  photo fixtures: \(sources.count) files, \(byteString(bytes)), linked to \(entries(library).count) names")
                func ms(_ seconds: Double?) -> String { seconds.map { String(format: "%.0f ms", $0 * 1000) } ?? "never" }
                let perfDoc = open(library)
                size(perfDoc, 1400, 1000)
                if let grid = content(perfDoc, PhotoGridView.self), wait(seconds: 60, { grid.testTimes.sharp != nil }) {
                    let atFirst = footprint()
                    let shape = main { "\(grid.testColumns) across at \(Int(grid.testCell)) pt, thumbnails at \(grid.testTier) px" }
                    print("PERF  photo grid over 50,000 photos (\(shape)), thumbnail renderers not yet started: first picture \(ms(main { grid.testTimes.first })) after the listing, "
                        + "a picture on every tile \(ms(main { grid.testTimes.filled })), every one sharp \(ms(main { grid.testTimes.sharp }))")
                    for row in [2000.0, 4000.5, 6000.25] {
                        main {
                            grid.testMark()
                            grid.testScroll(toRow: row)
                        }
                        _ = wait(seconds: 60) { grid.testTimes.sharp != nil }
                        print("PERF  jump to a screen never shown, renderers running: first picture \(ms(main { grid.testTimes.first })), "
                            + "a picture on every tile \(ms(main { grid.testTimes.filled })), every one sharp \(ms(main { grid.testTimes.sharp }))")
                    }

                    // One step of a scroll: move, redraw, and hand the frame to the window server.
                    func steps(_ label: String, _ tops: [Double]) {
                        var total = 0.0, worst = 0.0
                        main { loader.testWorstDrain = 0 }
                        let drawn = main { grid.testDraws }
                        for top in tops {
                            main {
                                let t = CACurrentMediaTime()
                                grid.testScroll(toRow: top)
                                // The view draws when the frame is committed, so the flush is where the time goes.
                                grid.display()
                                CATransaction.flush()
                                let took = (CACurrentMediaTime() - t) * 1000
                                total += took
                                worst = max(worst, took)
                            }
                        }
                        // A step that was not drawn would be a step not measured.
                        if main({ grid.testDraws }) - drawn < tops.count { check("perf: every scroll step was drawn (\(label))", false) }
                        let tilesShown = main { grid.testLayerCount }
                        print(String(format: "PERF  grid scroll, %@: %.2f ms a step on average, %.2f ms worst, over %d steps (%d pictures on screen at the end; "
                                         + "worst batch of arrivals between steps %.2f ms); a 120 Hz frame is 8.3 ms",
                                     label, total / Double(tops.count), worst, tops.count, tilesShown, main { loader.testWorstDrain }))
                    }
                    /// Shows rows 0 to `rows` once, so that their pictures are in hand.
                    func visit(rows: Int, by stride: Int) {
                        for row in Swift.stride(from: 0, through: rows, by: stride) {
                            main {
                                grid.testMark()
                                grid.testScroll(toRow: Double(row))
                            }
                            _ = wait(seconds: 30) { grid.testTimes.filled != nil }
                        }
                    }
                    visit(rows: 44, by: 3)
                    for warm in 0..<5 {
                        main {
                            grid.testScroll(toRow: Double(warm) * 0.1)
                            grid.display()
                            CATransaction.flush()
                        }
                    }
                    steps("160 pt tiles, a slow scroll through pictures already in hand", (1...240).map { Double($0) * 0.15 })
                    steps("160 pt tiles, a new screen of pictures in hand every step", (1...120).map { Double(($0 * 7) % 36) })
                    steps("160 pt tiles, a fling through photos never shown", (1...120).map { 8000 + Double($0) * 7 })
                    usleep(500_000)
                    main { for _ in 0..<3 { grid.zoomOut(nil) } }
                    visit(rows: 60, by: 7)
                    steps("64 pt tiles, a slow scroll through pictures already in hand", (1...240).map { Double($0) * 0.2 })
                    steps("64 pt tiles, a new screen of pictures in hand every step", (1...120).map { Double(($0 * 13) % 40) })
                    main { grid.zoomActual(nil) }

                    // From one end to the other, stopping a hundred times on the way.
                    let rows = main { grid.testRows }
                    for stop in 0...100 {
                        main { grid.testScroll(toRow: Double(rows) * Double(stop) / 100) }
                        usleep(150_000)
                    }
                    _ = wait(seconds: 20) { loader.testInFlight == 0 }
                    let held = main { loader.testHeld }
                    print("PERF  after scrolling 50,000 photos end to end: the app's footprint is \(byteString(footprint())), from \(byteString(atFirst)) with the first screen filled; "
                        + "\(grouped(held.entries)) thumbnails kept, \(byteString(Int64(held.bytes))) of surfaces, which are counted against the renderers that made them")
                    // Held still for a moment, so that scripts/footprint.sh can add up every process of the app.
                    print("PERF  holding for an outside measurement")
                    sleep(6)
                    print("PERF  released")

                    // Stepping through photos: 12 MP each, shown to fill the window.
                    main { grid.testScroll(toItem: 30_000) }
                    let chosen = main { grid.testNames[30_003] }
                    _ = wait(seconds: 30) { loader.testInFlight == 0 && grid.testTile(chosen) == "image" }
                    func showing() -> ImageContentView? { main { perfDoc.window?.layoutIfNeeded(); return perfDoc.testContent as? ImageContentView } }
                    /// Waits for the viewer to be showing another photo than the one named, laid out. One view shows them all.
                    var lastShown = ""
                    func nextViewer(after last: ImageContentView?) -> ImageContentView? {
                        var found: ImageContentView?
                        let deadline = Date().addingTimeInterval(10)
                        while found == nil, Date() < deadline {
                            let name = main { perfDoc.url.lastPathComponent }
                            if let now = showing(), name != lastShown || last == nil { found = now; lastShown = name } else { usleep(300) }
                        }
                        return found
                    }
                    let opening = main { CACurrentMediaTime() }
                    click(grid, 30_003)
                    press(36, grid)
                    if let first = nextViewer(after: nil) {
                        _ = wait(seconds: 20) { first.testSharpAt != nil }
                        let shown = main { (first.testFirstAt.map { $0 - opening }, first.testSharpAt.map { $0 - opening }, first.testShown?.edge ?? 0) }
                        print("PERF  open a photo from the grid (window 1400 x 1000): the grid's thumbnail is up \(String(format: "%.1f ms", (shown.0 ?? -1) * 1000)) after Return, the picture at \(shown.2) px \(ms(shown.1)) after")
                        // One step at a time, as when looking at each photo: the next is ready before it is asked for.
                        var waits: [Double] = [], frames: [Double] = [], firstFrameSharp = 0
                        var current = first
                        for _ in 0..<40 {
                            _ = wait(seconds: 20) { loader.testInFlight == 0 }
                            press(124, current)
                            guard let next = nextViewer(after: current) else { break }
                            if main({ next.testShown?.sharp == true && next.testSharpAt != nil }) { firstFrameSharp += 1 }
                            _ = wait(seconds: 20) { next.testSharpAt != nil }
                            if let took = main({ next.testSharpAt.map { $0 - perfDoc.testStepBegan } }) { waits.append(took) }
                            if let took = main({ next.testFirstAt.map { $0 - perfDoc.testStepBegan } }) { frames.append(took) }
                            current = next
                        }
                        if !waits.isEmpty {
                            print("PERF  step to the next photo, pausing on each: the picture that fills the window is up "
                                + String(format: "%.1f ms after the key on average, %.1f ms at worst, over %d steps; ", waits.reduce(0, +) / Double(waits.count) * 1000, (waits.max() ?? 0) * 1000, waits.count)
                                + "\(firstFrameSharp) of them had it in the viewer's first frame, which came "
                                + String(format: "%.1f ms after the key on average", frames.reduce(0, +) / Double(max(frames.count, 1)) * 1000))
                        }
                        // The key held down: a step as soon as the last one is on screen, with nothing waited for.
                        let began = Date()
                        var steps = 0, sharpAtOnce = 0
                        for _ in 0..<200 {
                            press(124, current)
                            guard let next = nextViewer(after: current) else { break }
                            steps += 1
                            if main({ next.testShown?.sharp == true && next.testSharpAt != nil }) { sharpAtOnce += 1 }
                            current = next
                        }
                        let took = Date().timeIntervalSince(began)
                        _ = wait(seconds: 20) { loader.testInFlight == 0 }
                        let opened = main { perfDoc.testOpenPending ? "none was opened on the way" : "the last one has been opened" }
                        print("PERF  step with the key held down, as fast as each photo can be put up: \(steps) photos in \(String(format: "%.2f s", took)), \(String(format: "%.0f", Double(steps) / took)) a second (\(opened)); "
                            + "\(sharpAtOnce) were sharp in their first frame, the rest showed their thumbnail first. "
                            + "Afterwards the app's footprint is \(byteString(footprint())) and \(main { loader.testLargeHeld }) window-size pictures are kept")
                        main { perfDoc.goBack(nil) }
                    }

                    // What the renderers can do when asked directly: twelve requests in flight over the three of them.
                    func rate(_ kind: String, embeddedOnly: Bool, count: Int) -> String {
                        let files = sources.filter { $0.hasPrefix(kind) }.map { originals.appendingPathComponent($0) }
                        let slots = DispatchSemaphore(value: 12), all = DispatchGroup(), tally = NSLock()
                        var good = 0
                        let began = Date()
                        for i in 0..<count {
                            slots.wait()
                            guard let handle = try? FileHandle(forReadingFrom: files[i % files.count]) else {
                                slots.signal()
                                continue
                            }
                            all.enter()
                            DispatchQueue.main.async {
                                Renderer.shared.thumbnail(worker: i % 3, file: handle, maxPixel: 320, embeddedOnly: embeddedOnly) { status, surface, _, _ in
                                    let ok = status == (embeddedOnly ? ThumbStatus.embedded : ThumbStatus.decoded).rawValue && validSurface(surface, maxEdge: 320) != nil
                                    tally.lock()
                                    if ok { good += 1 }
                                    tally.unlock()
                                    slots.signal()
                                    all.leave()
                                }
                            }
                        }
                        _ = all.wait(timeout: .now() + 120)
                        let seconds = Date().timeIntervalSince(began)
                        return String(format: "%.0f a second (%d of %d good)", Double(count) / seconds, good, count)
                    }
                    print("PERF  thumbnails through the sandbox at 320 px, carried previews: JPEG \(rate("jpeg-preview", embeddedOnly: true, count: 4000)), HEIC \(rate("heic-preview", embeddedOnly: true, count: 1500))")
                    print("PERF  thumbnails through the sandbox at 320 px, full decodes: JPEG \(rate("jpeg", embeddedOnly: false, count: 600)), HEIC \(rate("heic", embeddedOnly: false, count: 160))")
                } else {
                    check("perf: the photo grid fills", false)
                }
                shut(perfDoc)
                var best = Double.infinity, found = 0
                for _ in 0..<5 {
                    let t = Date()
                    found = DirectoryScanner.scan(library).photos
                    best = min(best, Date().timeIntervalSince(t) * 1000)
                }
                print(String(format: "PERF  read and sort a folder of %d photos: %.0f ms", found, best))

            }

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
                let listed = DirectoryScanner.scan(big).entries
                let byDate = timed { _ = FolderModel.ordered(listed, by: (.modified, false)) }
                let bySize = timed { _ = FolderModel.ordered(listed, by: (.size, false)) }
                let byKind = timed { _ = FolderModel.ordered(listed, by: (.kind, true)) }
                let pairs = timed { _ = FolderModel.stacks(in: listed) }
                print(String(format: "PERF  put %d files in another order: by date %.1f ms, by size %.1f ms, by kind %.1f ms; find RAW and JPEG pairs among them: %.1f ms",
                             listed.count, byDate, bySize, byKind, pairs))
                let wide = TreeIndex(root: big)
                let reading = timed { let fresh = TreeIndex(root: big); fresh.build() }
                wide.build()
                let rare = timed { _ = wide.matches("draft-99999") }, common = timed { _ = wide.matches("file") }, scattered = timed { _ = wide.matches("d1x9") }
                print(String(format: "PERF  go to a file by name among %d: list them %.0f ms; then a search takes %.1f ms for a whole name, %.1f ms for a word in most names, %.1f ms for scattered letters",
                             wide.count, reading, rare, common, scattered))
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
                    // Rows arrive 256 at a time, and a scroll that reaches the next lot draws one frame as they land.
                    var crossing = 0.0, afresh = 0, crossings = 0
                    for boundary in stride(from: 512, through: 2816, by: 256) {
                        // Just short of the boundary first, so that everything up to it is on screen and laid out.
                        main {
                            v.scroll(toTop: Double(boundary - rows - 5))
                            v.display()
                        }
                        guard wait({ v.testHasRows(from: boundary - 1) }) else { continue }
                        // Then five rows over it. The view is hidden while they are fetched, so that the frame timed is the first to show them.
                        main {
                            v.display()
                            v.scroll(toTop: Double(boundary - rows + 3))
                            v.display()
                            v.isHidden = true
                        }
                        guard wait({ v.testHasRows(from: boundary) }) else { continue }
                        main {
                            v.isHidden = false
                            let laid = v.testLayouts, t = Date()
                            v.display()
                            crossing += Date().timeIntervalSince(t) * 1000
                            afresh += v.testLayouts - laid
                            crossings += 1
                        }
                    }
                    if crossings > 0 {
                        print(String(format: "PERF  draw the frame in which newly fetched rows land, five of them at the foot of the screen: %.2f ms average over %d frames, %d of %d lines laid out afresh in each",
                                     crossing / Double(crossings), crossings, afresh / crossings, main { v.testRowsDrawn }))
                    }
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
            // The preference is the user's own, so it is put back as it was.
            let tabsChoice = UserDefaults.standard.object(forKey: "OpenInTabs")
            UserDefaults.standard.set(false, forKey: "OpenInTabs")
            let tabC = file("tab-c.txt", "third\n")
            main { (NSApp.delegate as? AppDelegate)?.open([tabC]) }
            let alone = main { DocumentWindowController.all.filter { $0.url == tabC } }
            check("tabs: with Open Files in Tabs off, a file opens in a window of its own",
                  alone.count == 1 && content(alone[0], TextRowsView.self) != nil
                      && main { (alone[0].window?.tabbedWindows?.count ?? 1) == 1 && (tabbed[0].window?.tabbedWindows?.count ?? 1) == 1 },
                  "tabs beside it: \(main { alone.first?.window?.tabbedWindows?.count ?? 0 })")
            if let tabsChoice { UserDefaults.standard.set(tabsChoice, forKey: "OpenInTabs") } else { UserDefaults.standard.removeObject(forKey: "OpenInTabs") }
            alone.forEach(shut)
            tabbed.prefix(1).forEach(shut)

            // --- Drops: anywhere on a window, opened as File ▸ Open opens them
            /// Every view in the window, title bar and toolbar included.
            func everyView(_ c: DocumentWindowController) -> [NSView] {
                var found: [NSView] = [], queue = [c.window?.contentView?.superview].compactMap { $0 }
                while let view = queue.popLast() {
                    found.append(view)
                    queue += view.subviews
                }
                return found
            }
            /// A drag goes to the deepest view under it that registered for what it carries, so any of
            /// these would keep a dropped file from the window. Finder offers a file under all these names.
            func otherTakers(_ c: DocumentWindowController) -> [String] {
                let carried: Set<NSPasteboard.PasteboardType> = [.fileURL, .URL, .string, NSPasteboard.PasteboardType("NSFilenamesPboardType"),
                                                                 NSPasteboard.PasteboardType("public.item")]
                return everyView(c).filter { !($0 is DropView) && !$0.isHiddenOrHasHiddenAncestor && !carried.isDisjoint(with: $0.registeredDraggedTypes) }
                    .map { $0.className }
            }
            func shown(_ url: URL) -> [DocumentWindowController] {
                let windows = { DocumentWindowController.all.filter { $0.url == url } }
                return Thread.isMainThread ? windows() : main(windows)
            }
            // Markdown is shown in a text view, which is the kind of view that takes drops of its own when it can be typed in.
            let dropHost = open(file("drop-host.md", "# Host\n"))
            if let target = main({ dropHost.testDropTarget }), content(dropHost, MarkdownContentView.self) != nil {
                check("drop: the root of the window takes file drags, and no view inside it takes any",
                      main { target.registeredDraggedTypes.contains(.fileURL) && target === dropHost.window?.contentView && otherTakers(dropHost).isEmpty },
                      "also registered: \(main { otherTakers(dropHost) })")
                main { dropHost.focusSearch(nil) }
                check("drop: nor does the search field while it is being typed in", main { otherTakers(dropHost).isEmpty },
                      "registered: \(main { otherTakers(dropHost) })")
                let dropA = file("drop-a.txt", "dropped first\n"), dropB = file("drop-b.txt", "dropped second\n")
                let pair = main { TestDrag([dropA, dropB], over: dropHost.window) }
                check("drop: files held over a window are accepted and the window is highlighted",
                      main { target.draggingEntered(pair) == .copy && target.testHighlighted })
                main { target.draggingExited(pair) }
                check("drop: the highlight goes when the drag leaves", main { !target.testHighlighted })
                let words = main { TestDrag([], text: "not a file", over: dropHost.window) }
                check("drop: a drag that carries no file is refused",
                      main { target.draggingEntered(words) == [] && !target.testHighlighted && !target.performDragOperation(words) })
                let taken = main { () -> Bool in
                    _ = target.draggingEntered(pair)
                    return target.performDragOperation(pair)
                }
                check("drop: several files dropped together all open, as tabs of the window they were dropped on",
                      taken && shown(dropA).count == 1 && shown(dropB).count == 1 && wait { dropHost.window?.tabbedWindows?.count == 3 }
                          && content(shown(dropB)[0], TextRowsView.self) != nil && main { !target.testHighlighted },
                      "taken=\(taken) tabs=\(main { dropHost.window?.tabbedWindows?.count ?? 0 })")
                main { _ = target.performDragOperation(TestDrag([dropA], over: dropHost.window)) }
                check("drop: a file that is already open is brought forward, not opened twice", shown(dropA).count == 1)
                // A drop on the toolbar or the title bar comes by way of the window, which asks its delegate.
                let dropFolder = tmp.appendingPathComponent("drop-folder")
                try? FileManager.default.createDirectory(at: dropFolder, withIntermediateDirectories: true)
                try? Data("inside".utf8).write(to: dropFolder.appendingPathComponent("inside.txt"))
                let folderDrag = main { TestDrag([dropFolder], over: dropHost.window) }
                let passedOn = main { () -> Bool in
                    guard let window = dropHost.window, target.draggingEntered(folderDrag) == .copy, target.testHighlighted else { return false }
                    let left = #selector(NSDraggingDestination.draggingExited(_:))
                    if window.responds(to: left) { window.perform(left, with: folderDrag) }
                    return !target.testHighlighted
                }
                check("drop: the window itself passes on what it is told of a drag", passedOn)
                check("drop: a folder dropped on the toolbar opens as a browser",
                      main { dropHost.draggingEntered(folderDrag) == .copy && target.testHighlighted && dropHost.performDragOperation(folderDrag) }
                          && shown(dropFolder).count == 1 && content(shown(dropFolder)[0], FolderContentView.self) != nil
                          && main { shown(dropFolder)[0].testSidebar != nil && !target.testHighlighted })
                // With tabs turned off a drop opens a window of its own, as Open does then.
                UserDefaults.standard.set(false, forKey: "OpenInTabs")
                let dropC = file("drop-c.txt", "dropped alone\n")
                main { _ = target.performDragOperation(TestDrag([dropC], over: dropHost.window)) }
                check("drop: with Open Files in Tabs off, a dropped file gets a window of its own",
                      shown(dropC).count == 1 && main { (shown(dropC)[0].window?.tabbedWindows?.count ?? 1) == 1 && dropHost.window?.tabbedWindows?.count == 4 },
                      "tabs of the host: \(main { dropHost.window?.tabbedWindows?.count ?? 0 })")
                if let tabsChoice { UserDefaults.standard.set(tabsChoice, forKey: "OpenInTabs") } else { UserDefaults.standard.removeObject(forKey: "OpenInTabs") }
                for url in [dropA, dropB, dropC, dropFolder] { shown(url).forEach(shut) }
            } else {
                check("drop: a window to drop on", false)
            }
            shut(dropHost)

            // --- Recent places: bookmarks made, stored, resolved and given back, for real and inside the sandbox
            let delegate = main { NSApp.delegate as? AppDelegate }
            func places() -> [String] { main { RecentPlaces.all.map(\.name) } }
            func place(_ name: String) -> RecentPlaces.Place? { main { RecentPlaces.all.first { $0.name == name } } }
            /// Turns a stored bookmark back into access and waits for the answer.
            func resolved(_ place: RecentPlaces.Place) -> ScopedAccess? {
                var scope: ScopedAccess?, answered = false
                main { RecentPlaces.resolve(place) { scope = $0; answered = true } }
                _ = wait { answered }
                return scope
            }
            /// What launching with nothing to open does, and the window it makes.
            func launch() -> DocumentWindowController? {
                main {
                    delegate?.showBrowser()
                    return DocumentWindowController.all.last
                }
            }
            main { RecentPlaces.clear() }
            let scopesBefore = ScopedAccess.live
            // A place on a disk that is not attached is out of reach, not gone; one whose disk is here without it is gone.
            let unpluggedPlace = RecentPlaces.Place(path: "/Volumes/No Such Disk \(getpid())/Photos", isFolder: true, bookmark: Data([1, 2, 3]))
            let deletedPlace = RecentPlaces.Place(path: tmp.appendingPathComponent("ui-never-was").path, isFolder: true, bookmark: Data([1, 2, 3]))
            main { RecentPlaces.all = [unpluggedPlace, deletedPlace] }
            check("recent: disks are told apart from the system's own",
                  !RecentPlaces.diskAttached(unpluggedPlace.path) && RecentPlaces.diskAttached(deletedPlace.path) && RecentPlaces.diskAttached("/Volumes") && RecentPlaces.diskAttached("/"))
            check("recent: a place on a disk that is not attached cannot be returned to, and is kept for when the disk is", resolved(unpluggedPlace) == nil && places() == ["Photos", "ui-never-was"],
                  "places=\(places())")
            check("recent: a place that is gone from a disk that is here is forgotten", resolved(deletedPlace) == nil && places() == ["Photos"], "places=\(places())")
            main { RecentPlaces.clear() }
            let placeDir = tmp.appendingPathComponent("ui-place"), photoDir = tmp.appendingPathComponent("ui-place-photos")
            for dir in [placeDir, photoDir] {
                try? FileManager.default.removeItem(at: dir)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? Data("kept".utf8).write(to: placeDir.appendingPathComponent("inside.txt"))
            let placePhotos = (1...9).map { photoDir.appendingPathComponent("shot \($0).jpg") }
            for (k, photo) in placePhotos.enumerated() { _ = makePhoto(photo, width: 640, height: 480, bgr: color(k + 110)) }
            let placeFile = file("ui-place-note.txt", "a note to come back to\n")
            main { delegate?.open([placeDir]) }
            main { delegate?.open([placeFile]) }
            check("recent: a place opened is remembered with a bookmark, the last one first",
                  wait { RecentPlaces.all.map(\.name) == ["ui-place-note.txt", "ui-place"] }
                      && main { RecentPlaces.all.map(\.isFolder) == [false, true] && RecentPlaces.all.allSatisfy { !$0.bookmark.isEmpty } },
                  "places=\(places())")
            main { delegate?.open([placeDir]) }
            check("recent: opening a place again moves it to the front without listing it twice",
                  wait { RecentPlaces.all.map(\.name) == ["ui-place", "ui-place-note.txt"] }, "places=\(places())")
            shown(placeDir).forEach(shut)
            shown(placeFile).forEach(shut)
            let manyPlaces = (1...12).map { file("ui-place-\($0).txt", "\($0)\n") }
            main { manyPlaces.forEach { RecentPlaces.note($0) } }
            check("recent: the list is bounded, and keeps the latest",
                  wait { RecentPlaces.all.first?.name == "ui-place-12.txt" } && places().count == RecentPlaces.limit && !places().contains("ui-place"),
                  "\(places().count) places")
            main { RecentPlaces.clear() }

            // The round trip itself. A bookmark is data in the preferences; resolving it yields access that is counted and given back.
            main { RecentPlaces.note(placeDir) }
            if wait({ RecentPlaces.all.count == 1 }), let stored = place("ui-place") {
                var scope = resolved(stored)
                let listed = scope.map { (try? FileManager.default.contentsOfDirectory(atPath: $0.url.path)) ?? [] }
                check("bookmark: a stored bookmark resolves to the place it was made for, which can then be listed",
                      scope?.url.path == placeDir.path && listed == ["inside.txt"], "path=\(scope?.url.path ?? "none") listed=\(listed ?? [])")
                check("bookmark: access taken through a bookmark is counted while it is held", ScopedAccess.live == scopesBefore + 1,
                      "\(ScopedAccess.live - scopesBefore) held")
                scope = nil
                check("bookmark: and given back when it is let go", ScopedAccess.live == scopesBefore)
            } else {
                check("bookmark: one could be made", false)
            }

            // Launching with nothing to open, the last place being a folder of photographs.
            let reopenChoice = UserDefaults.standard.object(forKey: "ReopenLastLocation")
            UserDefaults.standard.removeObject(forKey: "ReopenLastLocation")
            main { RecentPlaces.note(photoDir) }
            _ = wait { RecentPlaces.all.first?.name == "ui-place-photos" }
            if let back = launch() {
                check("launch: the window is a full document window, not a panel",
                      main { (back.window?.frame.width ?? 0) >= 480 && back.window?.styleMask.contains(.resizable) == true && back.window?.toolbar != nil })
                check("launch: it goes back to the folder last opened, with its sidebar",
                      wait { back.url.path == photoDir.path && back.testContent is FolderContentView && back.testSidebar?.root.url.path == photoDir.path },
                      "showing \(main { back.url.path }) as \(main { String(describing: back.testContent.map { type(of: $0) }) })")
                usleep(700_000)
                check("launch: a folder of photos comes back as a list, and not one of its files is opened",
                      main { back.testContent is FolderContentView && back.testSelectedMode == 0 && back.testFolderModel?.suggestedMode == .grid }
                          && placePhotos.allSatisfy { sent($0) == 0 },
                      "requests=\(placePhotos.map(sent))")
                check("launch: the place is reached through its bookmark, held by the window", ScopedAccess.live == scopesBefore + 1)
                main { back.testChooseMode(1) }
                check("launch: the grid is there for the asking", content(back, PhotoGridView.self) != nil && wait { placePhotos.allSatisfy { (loader.testSent[$0.path] ?? 0) > 0 } })
                shut(back)
                check("launch: closing the window gives the access back", wait { ScopedAccess.live == scopesBefore }, "\(ScopedAccess.live - scopesBefore) held")
            } else {
                check("launch: a window opens", false)
            }
            // The last place being a file: it opens as it would have, and a single file has no sidebar.
            main { RecentPlaces.note(placeFile) }
            _ = wait { RecentPlaces.all.first?.name == "ui-place-note.txt" }
            if let back = launch() {
                check("launch: a file last opened is opened again",
                      wait { back.url.path == placeFile.path && back.testContent is TextRowsView && back.testDocument != 0 } && main { back.testSidebar == nil })
                shut(back)
            }
            // The last place on a disk that does not answer. The window is there at once and stays
            // usable; an answer that comes after it stopped waiting changes nothing and holds nothing.
            let stalled = main { () -> DocumentWindowController? in
                RecentPlaces.testStall = 1.2
                delegate?.showBrowser(patience: 0.3)
                RecentPlaces.testStall = 0
                return DocumentWindowController.all.last
            }
            if let stalled {
                check("launch: the window does not wait for the last place to answer",
                      main { stalled.isStart && stalled.testContent is MessageView && stalled.window?.isVisible == true })
                usleep(1_900_000)
                check("launch: an answer that comes too late is let go, and the place is kept for next time",
                      main { stalled.isStart } && ScopedAccess.live == scopesBefore && places().first == "ui-place-note.txt",
                      "\(ScopedAccess.live - scopesBefore) held, places=\(places())")
                shut(stalled)
            }
            // The last place gone, and behind it a bookmark that is not one. Neither may stop the launch.
            let gone = tmp.appendingPathComponent("ui-place-gone")
            try? FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
            main { RecentPlaces.note(gone) }
            _ = wait { RecentPlaces.all.first?.name == "ui-place-gone" }
            try? FileManager.default.removeItem(at: gone)
            main { RecentPlaces.all = [RecentPlaces.all[0], RecentPlaces.Place(path: "/nowhere/torn", isFolder: true, bookmark: Data("not a bookmark".utf8))] + RecentPlaces.all.dropFirst() }
            if let empty = launch() {
                check("launch: with the last place gone the window opens empty, and the place is dropped from the list",
                      wait { !RecentPlaces.all.contains { $0.name == "ui-place-gone" } } && main { empty.isStart && empty.testContent is MessageView },
                      "places=\(places())")
                // The user's own folders come first, always, and what was opened lately after them.
                let standing = [AppDelegate.home.lastPathComponent, "Desktop", "Documents", "Downloads", "Pictures"]
                check("launch: the empty window lists the user's own folders and then the recent places in its sidebar",
                      wait { empty.testSidebar?.testVisibleNames == standing + RecentPlaces.all.map(\.name) } && places().contains("ui-place-photos"),
                      "sidebar=\(main { empty.testSidebar?.testVisibleNames ?? [] }) places=\(places())")
                if let torn = place("torn") { main { delegate?.open(torn) } }
                check("recent: a bookmark that cannot be resolved is dropped, and so is its row in the sidebar",
                      wait { !RecentPlaces.all.contains { $0.name == "torn" } && empty.testSidebar?.testVisibleNames == standing + RecentPlaces.all.map(\.name) }
                          && main { empty.isStart } && ScopedAccess.live == scopesBefore)
                // Choosing a place there opens it in that window. This time it was asked for, so photos show as photos.
                let windows = main { DocumentWindowController.all.count }
                main { empty.testSidebar?.testSelect(named: "ui-place-photos") }
                check("recent: a place chosen in the sidebar opens in the same window, with a sidebar of its own",
                      wait { empty.url.path == photoDir.path && empty.testContent is PhotoGridView && empty.testSidebar?.root.url.path == photoDir.path }
                          && main { DocumentWindowController.all.count == windows && !empty.testCanGoBack } && ScopedAccess.live == scopesBefore + 1,
                      "showing \(main { empty.url.path })")
                shut(empty)
            }
            // With the preference off the window stays empty, and what is dropped on it opens in it.
            UserDefaults.standard.set(false, forKey: "ReopenLastLocation")
            if let empty = launch(), let target = main({ empty.testDropTarget }) {
                usleep(500_000)
                check("launch: with Reopen Last Location off, the window opens empty",
                      main { empty.isStart && empty.testContent is MessageView && empty.window?.title == "Anything" && empty.testStatus.isEmpty })
                check("launch: the system's own window restoration stays off",
                      main { UserDefaults.standard.bool(forKey: "ApplePersistenceIgnoreState") && empty.window?.isRestorable == false })
                let windows = main { DocumentWindowController.all.count }
                main { _ = target.performDragOperation(TestDrag([placeFile], over: empty.window)) }
                check("launch: a file dropped on the empty window opens in it, and the list of places makes way",
                      wait { empty.url.path == placeFile.path && empty.testContent is TextRowsView }
                          && main { DocumentWindowController.all.count == windows && empty.testSidebar == nil && !empty.testCanGoBack && empty.window?.title == "ui-place-note.txt" })
                shut(empty)
            } else {
                check("launch: an empty window opens", false)
            }
            // File ▸ Open Recent, and the preference beside it.
            let fileMenu = main { NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "File" } }
            if let delegate, let fileMenu, let recent = main({ fileMenu.items.first { $0.title == "Open Recent" }?.submenu }),
               let reopen = main({ fileMenu.items.first { $0.title == "Reopen Last Location at Launch" } }) {
                let titles = main { () -> [String] in
                    delegate.menuNeedsUpdate(recent)
                    return recent.items.map { $0.isSeparatorItem ? "-" : $0.title }
                }
                check("menu: Open Recent lists the places, then Clear Menu", titles == places() + ["-", "Clear Menu"] && places().count >= 2, "\(titles)")
                check("menu: Reopen Last Location at Launch is a checked preference, on unless turned off",
                      main { () -> Bool in
                          let off = delegate.validateMenuItem(reopen) && reopen.state == .off
                          UserDefaults.standard.removeObject(forKey: "ReopenLastLocation")
                          let byDefault = delegate.validateMenuItem(reopen) && reopen.state == .on
                          delegate.toggleReopen(nil)
                          return off && byDefault && delegate.validateMenuItem(reopen) && reopen.state == .off
                      })
                main { delegate.clearRecent(nil) }
                check("menu: Clear Menu deletes the stored bookmarks",
                      main { RecentPlaces.all.isEmpty && UserDefaults.standard.object(forKey: RecentPlaces.key) == nil })
                check("menu: with nothing to clear, Clear Menu is all there is and it is disabled",
                      main { () -> Bool in
                          delegate.menuNeedsUpdate(recent)
                          return recent.items.map(\.title) == ["Clear Menu"] && !delegate.validateMenuItem(recent.items[0])
                      })
            } else {
                check("menu: File has Open Recent and the launch preference", false)
            }
            if let reopenChoice { UserDefaults.standard.set(reopenChoice, forKey: "ReopenLastLocation") } else { UserDefaults.standard.removeObject(forKey: "ReopenLastLocation") }

            // --- A single file has no sidebar until one is asked for
            let loneDir = tmp.appendingPathComponent("ui-lone")
            try? FileManager.default.removeItem(at: loneDir)
            try? FileManager.default.createDirectory(at: loneDir, withIntermediateDirectories: true)
            for name in ["a.txt", "b.txt", "c.txt"] { try? Data("\(name)\n".utf8).write(to: loneDir.appendingPathComponent(name)) }
            let loneFile = loneDir.appendingPathComponent("b.txt")
            let sidebarItem = main { NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "View" }?.items.first { $0.action == #selector(DocumentWindowController.toggleSidebar(_:)) } }
            main { RecentPlaces.clear() }
            let lone = open(loneFile)
            if let sidebarItem, let page = content(lone, TextRowsView.self), wait({ page.testReady && lone.testDocument != 0 }) {
                let document = main { lone.testDocument }
                check("sidebar: a single file opens without one, and Show Sidebar is offered",
                      main { lone.testSidebar == nil && lone.validateMenuItem(sidebarItem) && sidebarItem.title == "Show Sidebar" })
                // The sandbox says no and no bookmark reaches the folder: the user is asked, and here declines.
                var panels: [(folder: String?, message: String, folders: Bool, files: Bool, many: Bool)] = []
                main {
                    lone.testListable = { _ in false }
                    lone.testAnswer = { panel in
                        panels.append((panel.directoryURL?.path, panel.message ?? "", panel.canChooseDirectories, panel.canChooseFiles, panel.allowsMultipleSelection))
                        return nil
                    }
                    lone.toggleSidebar(nil)
                }
                check("sidebar: the folder is asked for with a panel pointed at it, which says why in one sentence",
                      wait { panels.count == 1 } && main { panels[0].folder == loneDir.path && panels[0].folders && !panels[0].files && !panels[0].many
                          && panels[0].message.contains("sandboxed") && panels[0].message.hasSuffix(".") && panels[0].message.filter { $0 == "." }.count == 1 },
                      "\(main { panels })")
                check("sidebar: declining leaves the window as it was", main { lone.testSidebar == nil && lone.testContent === page && RecentPlaces.all.isEmpty })
                // Asked again, and this time given the folder.
                main {
                    RecentPlaces.note(loneFile)
                    lone.testAnswer = { _ in loneDir }
                    lone.toggleSidebar(nil)
                }
                check("sidebar: approved, it is rooted at the folder with the open file selected",
                      wait { lone.testSidebar?.testVisibleNames == ["a.txt", "b.txt", "c.txt"] && lone.testSidebar?.testSelectedName == "b.txt" }
                          && main { lone.testSidebar?.root.url.path == loneDir.path && sidebarItem.title == "Show Sidebar" && lone.validateMenuItem(sidebarItem) && sidebarItem.title == "Hide Sidebar" },
                      "names=\(main { lone.testSidebar?.testVisibleNames ?? [] }) selected=\(main { lone.testSidebar?.testSelectedName ?? "none" })")
                check("sidebar: the document was not reloaded",
                      main { lone.testDocument == document && lone.testContent === page && lone.url == loneFile && !lone.testCanGoBack })
                check("sidebar: the folder is remembered behind the file, which is still the place to reopen",
                      wait { RecentPlaces.all.map(\.name) == ["b.txt", "ui-lone"] }, "places=\(places())")
                main { lone.testSidebar?.testSelect(named: "c.txt") }
                check("sidebar: and it browses, like the sidebar of a folder that was opened",
                      wait { lone.url.lastPathComponent == "c.txt" && lone.testContent is TextRowsView && lone.testCanGoBack }
                          && main { lone.goUp(nil); return true } && content(lone, FolderContentView.self) != nil)
            } else {
                check("sidebar: a single file to start from", false)
            }
            shut(lone)
            // A bookmark already reaches the folder: it is used, and nobody is asked.
            let covered = open(loneDir.appendingPathComponent("a.txt"))
            if content(covered, TextRowsView.self) != nil {
                var asked = false
                main {
                    covered.testListable = { _ in false }
                    covered.testAnswer = { _ in asked = true; return nil }
                    covered.toggleSidebar(nil)
                }
                check("sidebar: a folder a bookmark reaches is attached without asking, through that bookmark",
                      wait { covered.testSidebar?.testSelectedName == "a.txt" } && main { !asked } && ScopedAccess.live == scopesBefore + 1,
                      "asked=\(main { asked }) held=\(ScopedAccess.live - scopesBefore)")
            }
            shut(covered)
            check("sidebar: closing the window gives that access back", wait { ScopedAccess.live == scopesBefore })
            // The sandbox already lets the folder be read, as it does here in the app's own container: nothing is needed.
            main { RecentPlaces.clear() }
            let free = open(loneDir.appendingPathComponent("c.txt"))
            if content(free, TextRowsView.self) != nil {
                var asked = false
                main {
                    free.testAnswer = { _ in asked = true; return nil }
                    free.toggleSidebar(nil)
                }
                check("sidebar: a folder the app can already read is attached without asking and without a bookmark",
                      wait { free.testSidebar?.testSelectedName == "c.txt" } && main { !asked && RecentPlaces.all.isEmpty } && ScopedAccess.live == scopesBefore)
                main { free.toggleSidebar(nil) }
                check("sidebar: once there, the same command hides it", main { free.testSidebar?.superview?.isHidden == true })
            }
            shut(free)

            // --- The sidebar is as wide as it is dragged, within limits, and the width is remembered
            let widthChoice = UserDefaults.standard.object(forKey: "SidebarWidth")
            UserDefaults.standard.removeObject(forKey: "SidebarWidth")
            let wideDoc = open(loneDir)
            size(wideDoc)
            if content(wideDoc, FolderContentView.self) != nil {
                let edge = main { wideDoc.testSidebarEdge }
                /// Presses on the sidebar's edge, moves sideways and lets go, as a mouse would.
                func drag(_ c: DocumentWindowController, by dx: CGFloat) {
                    main {
                        let handle = c.testSidebarEdge, at = NSPoint(x: handle.bounds.midX, y: handle.bounds.midY)
                        handle.mouseDown(with: event(.leftMouseDown, handle, at: at))
                        handle.mouseDragged(with: event(.leftMouseDragged, handle, at: NSPoint(x: at.x + dx / 2, y: at.y)))
                        handle.mouseDragged(with: event(.leftMouseDragged, handle, at: NSPoint(x: at.x + dx, y: at.y)))
                        handle.mouseUp(with: event(.leftMouseUp, handle, at: NSPoint(x: at.x + dx, y: at.y)))
                        c.window?.layoutIfNeeded()
                    }
                }
                func width(_ c: DocumentWindowController) -> CGFloat { main { c.window?.layoutIfNeeded(); return c.testSidebarWidth } }
                check("sidebar width: 240 points until it is changed, with an edge to drag over the line",
                      width(wideDoc) == 240 && main { !edge.isHidden && abs(edge.frame.midX - 240) < 1 && edge.frame.width >= 5 },
                      "width=\(width(wideDoc)) edge=\(main { edge.frame })")
                drag(wideDoc, by: 60)
                check("sidebar width: dragging the edge moves it, and the file beside it takes the rest",
                      width(wideDoc) == 300 && main { abs((wideDoc.testContent?.superview?.frame.minX ?? 0) - 300) < 1 && abs(edge.frame.midX - 300) < 1 },
                      "width=\(width(wideDoc))")
                check("sidebar width: remembered when the edge is let go", UserDefaults.standard.double(forKey: "SidebarWidth") == 300)
                drag(wideDoc, by: -500)
                check("sidebar width: no narrower than 160 points", width(wideDoc) == 160, "width=\(width(wideDoc))")
                drag(wideDoc, by: 900)
                check("sidebar width: no wider than 480 points", width(wideDoc) == 480, "width=\(width(wideDoc))")
                size(wideDoc, 600, 500)
                drag(wideDoc, by: -100)
                drag(wideDoc, by: 400)
                check("sidebar width: nor so wide in a small window that the file is squeezed out", width(wideDoc) == 320, "width=\(width(wideDoc))")
                size(wideDoc, 480, 400)
                check("sidebar width: a window made narrower takes the room from the sidebar, not all of it from the file",
                      width(wideDoc) == 200 && UserDefaults.standard.double(forKey: "SidebarWidth") == 320, "width=\(width(wideDoc))")
                size(wideDoc)
                drag(wideDoc, by: 120)
                drag(wideDoc, by: -20)
                main { wideDoc.toggleSidebar(nil) }
                check("sidebar width: hidden, the edge goes with it", width(wideDoc) == 0 && main { edge.isHidden })
                main { wideDoc.toggleSidebar(nil) }
                check("sidebar width: shown again at the width it was left", width(wideDoc) == 300 && main { !edge.isHidden }, "width=\(width(wideDoc))")
                let other = open(placeDir)
                size(other)
                check("sidebar width: the next window's sidebar opens at that width",
                      content(other, FolderContentView.self) != nil && width(other) == 300, "width=\(width(other))")
                shut(other)
            } else {
                check("sidebar width: a folder to show", false)
            }
            shut(wideDoc)
            if let widthChoice { UserDefaults.standard.set(widthChoice, forKey: "SidebarWidth") } else { UserDefaults.standard.removeObject(forKey: "SidebarWidth") }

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
                    // From the top of what was opened, Up goes on to the folder above: see the checks under "browse".
                    check("browser: Up goes to the enclosing folder",
                          content(folderDoc, FolderContentView.self) != nil && main { folderDoc.url.lastPathComponent } == "ui-folder")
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
            // A link's own size is the length of the path it holds, here far more than the one byte it leads to.
            let sizes = Dictionary(scanned.entries.map { ($0.name, $0.size) }, uniquingKeysWith: { a, _ in a })
            check("scan: a link to a file shows the file's size, not its own", sizes["a.JPG"] == 1 && sizes["link.jpg"] == 1 && scanned.entries.first { $0.name == "link.jpg" }?.isCloudOnly == false,
                  "a.JPG \(sizes["a.JPG"] ?? -1) bytes, link.jpg \(sizes["link.jpg"] ?? -1)")
            var onDisk = stat(), inCloud = stat()
            onDisk.st_size = 5_000_000
            inCloud.st_size = 7_000_000
            inCloud.st_flags = UInt32(SF_DATALESS)
            check("scan: and is in the cloud when that file is", DirectoryScanner.through(onDisk) == (5_000_000, false) && DirectoryScanner.through(inCloud) == (7_000_000, true))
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

            // --- Photos: thumbnails are made by renderers of their own and shown as a grid
            let photos = tmp.appendingPathComponent("ui-photos")
            try? FileManager.default.removeItem(at: photos)
            for sub in ["album", "more"] { try? FileManager.default.createDirectory(at: photos.appendingPathComponent(sub), withIntermediateDirectories: true) }
            for name in ["notes.txt", "readme.md"] { try? Data("words\n".utf8).write(to: photos.appendingPathComponent(name)) }
            func photo(_ k: Int) -> String { String(format: "photo %02d.%@", k, k == 3 || (13...15).contains(k) ? "png" : (16...18).contains(k) ? "heic" : "jpg") }
            var encoded = true
            for k in 1...20 {
                let to = photos.appendingPathComponent(photo(k))
                switch k {
                // Stored on its side with a note to turn it: upright, it is twice as tall as wide.
                case 2: encoded = makePhoto(to, width: 2000, height: 1000, bgr: color(k), thumbnail: true, orientation: 6) && encoded
                // Smaller than any tile.
                case 3: encoded = makePhoto(to, type: "public.png", width: 12, height: 8, bgr: color(k)) && encoded
                case 13...15: encoded = makePhoto(to, type: "public.png", width: 800, height: 600, bgr: color(k)) && encoded
                case 16...18: encoded = makePhoto(to, type: "public.heic", bgr: color(k), thumbnail: true) && encoded
                default: encoded = makePhoto(to, bgr: color(k), thumbnail: k <= 8) && encoded
                }
            }
            check("grid: fixtures could be encoded", encoded)
            let everything = ["album", "more", "notes.txt"] + (1...20).map(photo) + ["readme.md"]
            let gridDoc = open(photos)
            size(gridDoc)
            if let grid = content(gridDoc, PhotoGridView.self) {
                // The grid arrives when the folder has been read; it is laid out now rather than a moment later.
                main { gridDoc.window?.layoutIfNeeded() }
                check("grid: a folder that is mostly photos opens as a grid", true)
                check("grid: the toolbar offers List and Grid, with Grid chosen", main { gridDoc.testModeLabels == ["List", "Grid"] && gridDoc.testSelectedMode == 1 },
                      "labels=\(main { gridDoc.testModeLabels })")
                check("grid: shows every entry, folders first", main { grid.testNames } == everything, "names=\(main { grid.testNames })")
                check("grid: four tiles across", main { grid.testColumns } == 4, "columns=\(main { grid.testColumns })")
                // Five rows of four are on screen or at its edge: three other entries and seventeen photos.
                let onScreen = (1...17).map(photo)
                check("grid: every photo on screen gets its picture, decoded to the size of a tile",
                      wait(seconds: 30) { onScreen.allSatisfy { grid.testTile($0) == "image" } }, "tiles=\(tiles(grid, onScreen))")
                check("grid: each picture is on its own tile", main { [1, 4, 9, 12, 14, 17].allSatisfy { near(grid.testPixel(photo($0)), $0) } },
                      "pixels=\(main { [1, 4, 9, 12, 14, 17].map { grid.testPixel(photo($0)) ?? [] } })")
                let turned = main { grid.testFrame(photo(2)) }, small = main { grid.testFrame(photo(3)) }, whole = main { grid.testFrame(photo(1)) }
                check("grid: a photo stored on its side stands upright", turned.map { abs($0.height - 148) < 1 && abs($0.width - 74) < 1 } ?? false, "frame=\(String(describing: turned))")
                check("grid: a picture keeps its shape inside its tile", whole.map { abs($0.width - 148) < 1 && abs($0.height - 111) < 1 } ?? false, "frame=\(String(describing: whole))")
                check("grid: a picture smaller than a tile is not blown up", small.map { $0.width == 12 && $0.height == 8 } ?? false, "frame=\(String(describing: small))")
                // The layers live in a view that is the other way up from the grid; where they land is worked out by the layers, not by the grid.
                let middles = main { [1, 9].map { k -> CGFloat in
                    guard let layer = grid.testLayerMiddle(photo(k)) else { return .infinity }
                    let tile = grid.testPoint(index: k + 2)
                    return max(abs(layer.x - tile.x), abs(layer.y - tile.y))
                } }
                check("grid: each picture's layer sits over its own tile", middles.allSatisfy { $0 <= 1 }, "off by \(middles) points")
                check("grid: folders and other files are symbols", tiles(grid, ["album", "notes.txt"]) == ["folder", "file"])
                check("grid: nothing that is not a photo was sent to a renderer", sent(photos.appendingPathComponent("notes.txt")) == 0 && sent(photos.appendingPathComponent("album")) == 0)
                check("grid: the status bar counts items and photos", wait { gridDoc.testStatus == "24 items  ·  20 photos" }, "status=\(main { gridDoc.testStatus })")
                check("grid: the threads that open photos may not download from the cloud", main { loader.testRefusesDownloads })

                // Selection: click, shift-click, arrows, command-click, select all, copy.
                click(grid, 3)
                check("grid: click selects a tile", main { grid.testSelectedNames } == [photo(1)] && main { gridDoc.testStatus }.hasSuffix("1 selected"),
                      "selected=\(main { grid.testSelectedNames }) status=\(main { gridDoc.testStatus })")
                click(grid, 6, flags: .shift)
                check("grid: shift-click selects through to it", main { grid.testSelectedNames } == (1...4).map(photo))
                press(124, grid)
                check("grid: right arrow moves to the next tile", main { grid.testSelectedNames } == [photo(5)])
                press(125, grid)
                check("grid: down arrow moves a row", main { grid.testSelectedNames } == [photo(9)])
                press(123, grid, flags: .shift)
                check("grid: shift-arrow extends the selection", main { grid.testSelectedNames } == [photo(8), photo(9)])
                press(126, grid)
                check("grid: up arrow moves back a row", main { grid.testSelectedNames } == [photo(4)])
                click(grid, 3, flags: .command)
                click(grid, 12, flags: .command)
                check("grid: command-click adds a tile", main { grid.testSelectedNames } == [photo(1), photo(4), photo(10)], "selected=\(main { grid.testSelectedNames })")
                click(grid, 12, flags: .command)
                check("grid: and takes one away", main { grid.testSelectedNames } == [photo(1), photo(4)])
                main { grid.mouseDown(with: event(.leftMouseDown, grid, at: NSPoint(x: 3, y: 40))) }
                check("grid: a click on nothing selects nothing", main { grid.testSelectedNames.isEmpty })
                main { grid.selectAll(nil) }
                check("grid: select all", main { grid.testSelectedNames } == everything && main { gridDoc.testStatus }.hasSuffix("24 selected"))
                press(125, grid)
                press(124, grid)
                check("grid: arrows stop at the last tile", main { grid.testSelectedNames } == ["readme.md"], "selected=\(main { grid.testSelectedNames })")
                check("grid: and bring it into view", main { grid.testTile("readme.md") != "offscreen" && grid.testTopItem > 0 })
                main { grid.testScroll(toItem: 0) }
                click(grid, 3)
                click(grid, 4, flags: .shift)
                let names = copied { grid.copy(nil) }
                let files = main { (clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).map(\.lastPathComponent) }
                check("grid: copy puts the names on the clipboard", names == "\(photo(1))\n\(photo(2))", "copied \(names.debugDescription)")
                check("grid: and the files themselves", files == [photo(1), photo(2)], "files=\(files)")

                // The same folder as a list and back: same names, same selection, and no waiting for pictures.
                let item = NSMenuItem(title: "Preview", action: #selector(DocumentWindowController.showPreview(_:)), keyEquivalent: "1")
                check("grid: the View menu offers List in place of Preview", main { gridDoc.validateMenuItem(item) && item.title == "List" && item.state == .off })
                main { gridDoc.testChooseMode(0) }
                if let list = content(gridDoc, FolderContentView.self) {
                    check("grid to list: the same names", main { list.testNames } == everything)
                    check("grid to list: the selection is kept", main { list.testSelectedNames } == [photo(1), photo(2)], "selected=\(main { list.testSelectedNames })")
                    check("grid to list: the toolbar and the menu say List", main { gridDoc.testSelectedMode == 0 && gridDoc.validateMenuItem(item) && item.state == .on })
                    main { list.testSelect([photo(5), "notes.txt"]) }
                } else {
                    check("grid to list: the list is shown", false)
                }
                var atOnce: [String] = []
                main {
                    // Command-2, which is Text for a file, is Grid for a folder.
                    gridDoc.showText(nil)
                    gridDoc.window?.layoutIfNeeded()
                    atOnce = (gridDoc.testContent as? PhotoGridView).map { again in onScreen.map(again.testTile) } ?? []
                }
                if let again = content(gridDoc, PhotoGridView.self) {
                    check("list to grid: a new grid over the same folder", again !== grid && main { again.testNames } == everything)
                    check("list to grid: the selection made in the list is kept", main { again.testSelectedNames } == ["notes.txt", photo(5)], "selected=\(main { again.testSelectedNames })")
                    check("list to grid: pictures already made are shown at once, in the same turn", atOnce.count == onScreen.count && atOnce.allSatisfy { $0 == "image" }, "tiles=\(atOnce)")

                    // The search field narrows a grid as it does a list.
                    main { gridDoc.testType("PHOTO 1") }
                    check("grid: filtering narrows it, ignoring case", main { again.testNames } == (10...19).map(photo), "names=\(main { again.testNames })")
                    check("grid: the status bar says how many match", main { gridDoc.testStatus }.hasPrefix("10 of 24 match “PHOTO 1”"), "status=\(main { gridDoc.testStatus })")
                    main { gridDoc.testType("no such name") }
                    check("grid: a filter that matches nothing says so", main { again.testShowsEmptyMessage && again.testNames.isEmpty })
                    main { gridDoc.testType("") }
                    check("grid: clearing the filter restores it", main { again.testNames == everything && !again.testShowsEmptyMessage })

                    // Zoom steps through tile sizes; the pictures in hand stay up until sharper ones come.
                    let scale = main { again.window?.backingScaleFactor ?? 2 }
                    func tier(_ cell: CGFloat) -> Int { ThumbnailLoader.tiers.first { CGFloat($0) >= ((cell - 12) * scale).rounded() } ?? 1024 }
                    _ = wait { onScreen.prefix(12).allSatisfy { again.testTile($0) == "image" } }
                    var standing: [String] = []
                    main {
                        again.zoomIn(nil)
                        standing = (1...12).map { again.testTile(photo($0)) }
                    }
                    check("zoom: larger tiles, fewer across", main { again.testCell == 208 && again.testColumns == 3 }, "cell=\(main { again.testCell }) columns=\(main { again.testColumns })")
                    check("zoom: the pictures in hand stay on screen meanwhile", standing.allSatisfy { $0 == "preview" || $0 == "image" }, "tiles=\(standing)")
                    check("zoom: pictures are made again for the new size", main { again.testTier } == tier(208)
                          && wait(seconds: 30) { (1...12).allSatisfy { again.testTile(photo($0)) == "image" } }, "tier=\(main { again.testTier }) tiles=\(tiles(again, (1...12).map(photo)))")
                    main { for _ in 0..<2 { again.zoomOut(nil) } }
                    check("zoom: smaller tiles, more across", main { again.testCell == 128 && again.testColumns == 5 }, "cell=\(main { again.testCell }) columns=\(main { again.testColumns })")
                    main { again.zoomActual(nil) }
                    check("zoom: actual size is the size it started at, and is remembered",
                          main { again.testCell == 160 && again.testColumns == 4 } && UserDefaults.standard.double(forKey: "GridCellSize") == 160)
                    main { for _ in 0..<12 { again.zoomOut(nil) } }
                    check("zoom: stops at the smallest size, which has no room for names", main { again.testCell == 64 && again.testColumns == 11 }, "columns=\(main { again.testColumns })")
                    main { again.zoomActual(nil) }
                } else {
                    check("list to grid: the grid is shown", false)
                }

                // An empty folder inside: a list unless asked, and a grid with nothing in it says so.
                main { gridDoc.navigate(to: photos.appendingPathComponent("album")) }
                if let inside = content(gridDoc, FolderContentView.self), wait({ inside.testModel.url.lastPathComponent == "album" }) {
                    main { gridDoc.testChooseMode(1) }
                    check("grid: an empty folder shown as a grid says it is empty", content(gridDoc, PhotoGridView.self).map { empty in main { empty.testShowsEmptyMessage } } ?? false)
                } else {
                    check("grid: a folder with no photos in it opens as a list", false)
                }
                main { gridDoc.goBack(nil) }
                check("grid: Back returns to the photos, as the grid that was chosen for them", wait { (gridDoc.testContent as? PhotoGridView)?.testNames == everything })
            } else {
                check("grid: a folder that is mostly photos opens as a grid", false, "view=\(main { gridDoc.testContent.map { String(describing: type(of: $0)) } ?? "none" })")
            }

            // The preference: with it off a photo folder is a list until asked, and the answer lasts for the window.
            let chooser = main { NSApp.delegate as? AppDelegate }
            let unchosen = open(photos)
            check("preference: on, another window opens the photo folder as a grid too", content(unchosen, PhotoGridView.self) != nil)
            main { chooser?.togglePhotoGrid(nil) }
            check("preference: turning it off turns a photo folder nobody chose a view for into a list",
                  content(unchosen, FolderContentView.self) != nil && !main { FolderModel.opensPhotoFoldersAsGrid })
            check("preference: a folder whose view was chosen keeps it", main { gridDoc.testContent is PhotoGridView })
            let plainDoc = open(photos)
            check("preference: off, a photo folder opens as a list", content(plainDoc, FolderContentView.self) != nil)
            main { plainDoc.testChooseMode(1) }
            check("preference: off, the grid is one click away", content(plainDoc, PhotoGridView.self) != nil)
            main { plainDoc.navigate(to: photos.appendingPathComponent("notes.txt")) }
            check("preference: a file opens from the folder", content(plainDoc, TextRowsView.self) != nil && main { plainDoc.testModeLabels } == ["Preview", "Text", "Hex"])
            main { plainDoc.goBack(nil) }
            check("preference: the folder comes back the way it was asked for", content(plainDoc, PhotoGridView.self) != nil && main { plainDoc.testSelectedMode } == 1)
            main { chooser?.togglePhotoGrid(nil) }
            check("preference: turning it on turns the unchosen folder back into a grid", content(unchosen, PhotoGridView.self) != nil && main { FolderModel.opensPhotoFoldersAsGrid })
            shut(unchosen)
            shut(plainDoc)
            shut(gridDoc)

            // --- A larger folder: position and selection survive a trip to a photo and to the list
            let shots120 = tmp.appendingPathComponent("ui-many")
            try? FileManager.default.removeItem(at: shots120)
            try? FileManager.default.createDirectory(at: shots120, withIntermediateDirectories: true)
            for k in 0..<6 { _ = makePhoto(shots120.appendingPathComponent("source \(k).jpg"), width: 640, height: 480, bgr: color(k + 30), thumbnail: true) }
            func shot(_ i: Int) -> String { String(format: "shot %03d.jpg", i) }
            for i in 0..<120 { link(shots120.appendingPathComponent("source \(i % 6).jpg").path, shots120.appendingPathComponent(shot(i)).path) }
            for k in 0..<6 { try? FileManager.default.removeItem(at: shots120.appendingPathComponent("source \(k).jpg")) }
            let manyDoc = open(shots120)
            size(manyDoc)
            if let grid = content(manyDoc, PhotoGridView.self), wait({ grid.testNames.count == 120 }) {
                main { manyDoc.window?.layoutIfNeeded() }
                main { grid.testScroll(toItem: 60) }
                check("grid: scrolls", main { grid.testTopItem } == 60 && wait(seconds: 20) { grid.testTile(shot(61)) == "image" }, "top=\(main { grid.testTopItem })")
                check("grid: tiles scrolled away give up their layers", main { grid.testLayerCount } <= 20, "layers=\(main { grid.testLayerCount })")
                click(grid, 61)
                for _ in 0..<5 { press(125, grid) }
                check("grid: arrowing past the bottom edge scrolls the selection into view",
                      main { grid.testSelectedNames == [shot(81)] && grid.testTile(shot(81)) != "offscreen" && grid.testTopItem > 60 }, "top=\(main { grid.testTopItem })")
                main { grid.testScroll(toItem: 60) }
                _ = wait(seconds: 20) { (60..<72).allSatisfy { grid.testTile(shot($0)) == "image" } }
                let asked = (60..<72).map { sent(shots120.appendingPathComponent(shot($0))) }
                click(grid, 61)
                press(36, grid)
                check("grid: Return opens the selected photo in the same window",
                      content(manyDoc, ImageContentView.self) != nil && main { manyDoc.url.lastPathComponent } == shot(61))
                main { manyDoc.goBack(nil) }
                if let back = content(manyDoc, PhotoGridView.self) {
                    main { manyDoc.window?.layoutIfNeeded() }
                    check("grid: Back returns to the grid where it was left", main { back.testTopItem } == 60, "top=\(main { back.testTopItem })")
                    // Decoding waits for scrolling to stop. Being put back where it was is not scrolling, and neither is keeping its place through a change of tile size.
                    check("rest: a grid put back where it was left does not wait as if it had been scrolled there", main { back.testDisturbed == 0 && back.testResting },
                          "waited \(main { back.testDisturbed }) times")
                    check("grid: with the photo that was opened still selected", main { back.testSelectedNames } == [shot(61)])
                    // The photo that was opened and the three beside it were made again at window size, for the viewer; the rest were not touched.
                    check("grid: and its pictures back on screen without being asked for again",
                          main { (60..<72).allSatisfy { back.testTile(shot($0)) == "image" } }
                              && (64..<72).map { sent(shots120.appendingPathComponent(shot($0))) } == Array(asked[4...]),
                          "tiles=\(main { (60..<72).map { back.testTile(shot($0)) } })")
                    let resized = main { () -> (top: Int, waits: Int) in
                        back.zoomIn(nil)
                        defer { back.zoomActual(nil) }
                        return (back.testTopItem, back.testDisturbed)
                    }
                    check("rest: nor does one that keeps its place through a change of tile size", resized.top == 60 && resized.waits == 0 && main { back.testTopItem == 60 && back.testDisturbed == 0 && back.testResting },
                          "top=\(resized.top) waited \(resized.waits) times")
                    let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -2, wheel2: 0, wheel3: 0).flatMap { NSEvent(cgEvent: $0) }
                    let wheeled = main { () -> (moved: Bool, waits: Int, resting: Bool) in
                        guard let wheel else { return (false, 0, true) }
                        let from = back.top
                        back.scrollWheel(with: wheel)
                        return (back.top > from, back.testDisturbed, back.testResting)
                    }
                    check("rest: the wheel does make it wait", wheeled.moved && wheeled.waits == 1 && !wheeled.resting, "moved=\(wheeled.moved) waited \(wheeled.waits) times")
                    press(116, back)
                    check("rest: and so does a key that scrolls", main { back.testDisturbed == 2 && !back.testResting }, "waited \(main { back.testDisturbed }) times")
                    check("rest: once still it stops waiting", wait { back.testResting })
                    main { back.testScroll(toItem: 60) }
                    main { manyDoc.testChooseMode(0) }
                    if let list = content(manyDoc, FolderContentView.self) {
                        check("grid to list: the list starts at the item the grid was showing", wait { list.testTopRow == 60 }, "top=\(main { list.testTopRow })")
                        main { list.testScroll(toRow: 84) }
                    }
                    main { manyDoc.testChooseMode(1) }
                    if let third = content(manyDoc, PhotoGridView.self) {
                        check("list to grid: the grid starts at the row holding the item the list was showing", wait { third.testTopItem == 84 }, "top=\(main { third.testTopItem })")
                        click(third, 86, clicks: 2)
                        check("grid: double-click opens a photo", content(manyDoc, ImageContentView.self) != nil && main { manyDoc.url.lastPathComponent } == shot(86))
                    } else {
                        check("list to grid: the grid is shown", false)
                    }
                } else {
                    check("grid: Back returns to the grid", false)
                }
            } else {
                check("grid: the larger folder opens as a grid", false)
            }
            shut(manyDoc)

            // --- Stepping: the photos of a folder shown one after another, each ready before it is asked for
            let stepDoc = open(shots120)
            size(stepDoc)
            if let grid = content(stepDoc, PhotoGridView.self), wait({ grid.testNames.count == 120 }) {
                main { stepDoc.window?.layoutIfNeeded() }
                _ = wait(seconds: 20) { (0..<12).allSatisfy { grid.testTile(shot($0)) == "image" } }
                func heldNow() -> Int { held() }
                func held() -> Int {
                    var count = -1
                    let asked = DispatchSemaphore(value: 0)
                    main { Renderer.shared.proxy.openCount { count = $0; asked.signal() } }
                    _ = asked.wait(timeout: .now() + 5)
                    return count
                }
                /// The viewer once it shows `name`, with what it had on screen the moment it was laid out.
                func viewer(_ name: String) -> (view: ImageContentView, first: (edge: Int, sharp: Bool)?)? {
                    var found: (ImageContentView, (edge: Int, sharp: Bool)?)?
                    _ = wait {
                        guard stepDoc.url.lastPathComponent == name, let view = stepDoc.testContent as? ImageContentView else { return false }
                        stepDoc.window?.layoutIfNeeded()
                        found = (view, view.testShown)
                        return true
                    }
                    return found
                }
                let heldBefore = held()
                click(grid, 1)
                press(36, grid)
                if let opened = viewer(shot(1)) {
                    check("step: a photo opened from the grid is on screen at once, from the grid's own thumbnail", (opened.first?.edge ?? 0) >= 160,
                          "first=\(String(describing: opened.first))")
                    check("step: then at its full size, from the thumbnail renderers", wait { opened.view.testShown?.edge == 640 && opened.view.testShown?.sharp == true },
                          "shown=\(String(describing: main { opened.view.testShown }))")
                    check("step: the document was not asked for the same pixels again", main { opened.view.testLoaded } == 0)
                    let ahead = [shot(2), shot(3), shot(0)].map { shots120.appendingPathComponent($0) }
                    check("step: the photos either side are made ready meanwhile", wait { ahead.allSatisfy { (loader.testSent[$0.path] ?? 0) >= 2 } },
                          "sent=\(ahead.map(sent))")
                    _ = wait { loader.testInFlight == 0 }
                    press(124, opened.view)
                    if let next = viewer(shot(2)) {
                        check("step: right arrow shows the next photo, sharp in its first frame", next.first?.edge == 640 && next.first?.sharp == true,
                              "first=\(String(describing: next.first))")
                        check("step: Back is not filled with photos stepped through", main { stepDoc.testBackCount } == 1, "back=\(main { stepDoc.testBackCount })")
                        press(123, next.view)
                        check("step: left arrow goes back one", viewer(shot(1)) != nil, "at \(main { stepDoc.url.lastPathComponent })")
                    } else {
                        check("step: right arrow shows the next photo", false, "at \(main { stepDoc.url.lastPathComponent })")
                    }
                    if let one = viewer(shot(1)) {
                        press(123, one.view)
                        if let zero = viewer(shot(0)) {
                            press(123, zero.view)
                            usleep(200_000)
                            check("step: left of the first photo stays put", main { stepDoc.url.lastPathComponent } == shot(0))
                            press(49, zero.view)
                            check("step: space goes on to the next", viewer(shot(1)) != nil)
                        }
                    }
                    // A step shows the photo from memory at once, and opens its file only if the user stays on it.
                    if let one = viewer(shot(1)) {
                        _ = wait { loader.testInFlight == 0 && one.view.testHasDocument }
                        let before = heldNow()
                        let state = main { () -> (name: String, same: Bool, shown: Bool, opened: Bool, pending: Bool) in
                            one.view.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124)!)
                            // Still inside the key press: nothing has been waited for.
                            let now = stepDoc.testContent as? ImageContentView
                            return (stepDoc.url.lastPathComponent, now === one.view, now?.testShown?.sharp == true, now?.testHasDocument ?? true, stepDoc.testOpenPending)
                        }
                        check("memory: by the time the key press returns the next photo is up, sharp, in the same view",
                              state.name == shot(2) && state.same && state.shown, "\(state)")
                        check("memory: and its file has not been opened, only set to be", !state.opened && state.pending && heldNow() == before, "\(state)")
                        check("memory: staying on it opens the file, into the view that is already showing it",
                              wait { one.view.testHasDocument && !stepDoc.testOpenPending && stepDoc.testContent === one.view })
                        // Asking for something only the file can give does not wait for the pause.
                        main { one.view.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                                        characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 123)!) }
                        main { stepDoc.showHex(nil) }
                        check("memory: asking for the bytes of a photo just stepped to opens it and shows them",
                              wait { stepDoc.url.lastPathComponent == shot(1) && stepDoc.testContent is HexRowsView }, "view=\(main { stepDoc.testContent.map { String(describing: type(of: $0)) } ?? "none" })")
                        main { stepDoc.showPreview(nil) }
                        check("memory: and back to the picture", content(stepDoc, ImageContentView.self) != nil)
                    }
                    // Zoomed in, a step keeps the zoom and the place: the same corner of the next photo.
                    if let one = content(stepDoc, ImageContentView.self) {
                        _ = wait { loader.testInFlight == 0 }
                        main { stepDoc.window?.layoutIfNeeded(); one.testZoom(to: 4, x: 0.25, y: 0.7) }
                        let was = main { one.testZoom }
                        press(124, one)
                        let now = main { (stepDoc.testContent as? ImageContentView)?.testZoom }
                        check("zoom: a step keeps the zoom and the place in the frame",
                              was.magnification == 4 && now.map { $0.magnification == 4 && abs($0.x - was.x) < 0.02 && abs($0.y - was.y) < 0.02 } == true, "was \(was) now \(String(describing: now))")
                        main { (stepDoc.testContent as? ImageContentView)?.zoomFit(nil) }
                        press(123, one)
                        let fitted = main { () -> Bool in
                            guard let view = stepDoc.testContent as? ImageContentView else { return false }
                            stepDoc.window?.layoutIfNeeded()
                            return view.testZoom.magnification <= 1.0001 && view.testZoom.magnification != 4
                        }
                        check("zoom: at fit, the next photo is fitted too", fitted)
                    }
                    // A file kept in the cloud is passed over, and never handed to a renderer.
                    _ = wait { loader.testInFlight == 0 }
                    let away = shots120.appendingPathComponent(shot(3)), awayBefore = sent(away)
                    main { FolderModel.testCloudOnly = [shot(3)]; stepDoc.testFolderModel?.rescan() }
                    _ = wait { stepDoc.testFolderModel?.entries.first { $0.name == shot(3) }?.isCloudOnly == true }
                    if let one = viewer(shot(1)) { press(124, one.view) }
                    if let two = viewer(shot(2)) {
                        press(124, two.view)
                        check("step: a photo kept in the cloud is stepped over", viewer(shot(4)) != nil, "at \(main { stepDoc.url.lastPathComponent })")
                    }
                    _ = wait { loader.testInFlight == 0 }
                    check("step: and is not read ahead either", sent(away) == awayBefore, "sent \(sent(away)) times, \(awayBefore) before")
                    main { FolderModel.testCloudOnly = []; stepDoc.testFolderModel?.rescan() }
                    _ = wait { stepDoc.testFolderModel?.entries.first { $0.name == shot(3) }?.isCloudOnly == false }
                    // Holding the key down: forty photos, each taking the last one's place.
                    for i in 5...44 {
                        guard let at = viewer(shot(i - 1)) else { break }
                        press(124, at.view)
                    }
                    check("step: forty steps on arrive at the fortieth photo", viewer(shot(44)) != nil, "at \(main { stepDoc.url.lastPathComponent })")
                    _ = wait { loader.testInFlight == 0 }
                    // Not inside `wait`: counting hops to the main thread itself.
                    var heldAfter = held()
                    for _ in 0..<40 where heldAfter > heldBefore + 4 { usleep(100_000); heldAfter = held() }
                    check("step: the renderers hold the photo showing and the few just left, not all forty", heldAfter <= heldBefore + 4, "renderer holds \(heldAfter) documents, \(heldBefore) before")
                    check("step: only the window-size pictures around the one showing are kept", wait { loader.testLargeHeld <= 4 }, "kept \(main { loader.testLargeHeld })")
                    main { stepDoc.goBack(nil) }
                    if let back = content(stepDoc, PhotoGridView.self) {
                        main { stepDoc.window?.layoutIfNeeded() }
                        check("step: Back returns to the grid with the photo last shown selected", main { back.testSelectedNames } == [shot(44)],
                              "selected=\(main { back.testSelectedNames })")
                        check("step: and brought into view", main { back.testTile(shot(44)) != "offscreen" }, "top=\(main { back.testTopItem })")
                    } else {
                        check("step: Back returns to the grid", false)
                    }
                } else {
                    check("step: Return opens the photo", false)
                }
            } else {
                check("step: the folder opens as a grid", false)
            }
            shut(stepDoc)

            // --- Going to a file anywhere under the folder, by a few letters of its name
            do {
                let project = tmp.appendingPathComponent("ui-tree")
                try? FileManager.default.removeItem(at: project)
                let made = ["src/DocumentWindowController.swift", "src/deep/a/b/notes.md", "docs/readme.md", "docs/window-notes.txt", "docs/Draft Window.txt", ".git/config", "top.txt"]
                for path in made {
                    let url = project.appendingPathComponent(path)
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? Data("x\n".utf8).write(to: url)
                }
                // A link back to the top would go round for ever if folders were not told apart.
                try? FileManager.default.createSymbolicLink(at: project.appendingPathComponent("src/loop"), withDestinationURL: project)
                let index = TreeIndex(root: project)
                index.build()
                let all = Set((0..<index.count).map(index.path))
                check("go to: every file under the folder is listed once, hidden ones left out, and a link back to the top does not go round",
                      all == Set(made.filter { !$0.hasPrefix(".") }), "listed \(all.sorted())")
                func found(_ typed: String) -> [String] { index.matches(typed).map(index.path) }
                check("go to: letters in order find a name they are scattered through", found("dwc").first == "src/DocumentWindowController.swift", "\(found("dwc"))")
                check("go to: a name that begins with what was typed comes before one that only contains it",
                      found("window").prefix(2) == ["docs/window-notes.txt", "docs/Draft Window.txt"] || found("window").first == "docs/window-notes.txt", "\(found("window"))")
                check("go to: what was typed, found whole, comes before the same letters found apart; a name that is it, before a name that ends with it",
                      Array(found("notes").prefix(2)) == ["src/deep/a/b/notes.md", "docs/window-notes.txt"], "\(found("notes"))")
                check("go to: a folder's name finds the files in it", found("docs").prefix(3).allSatisfy { $0.hasPrefix("docs/") } && found("docs").count >= 3, "\(found("docs"))")
                check("go to: case and spaces in what is typed do not matter", found("DRAFT win").first == "docs/Draft Window.txt" && found("zzzz").isEmpty && found("").isEmpty)

                let treeDoc = open(project)
                if content(treeDoc, FolderContentView.self) != nil {
                    let item = NSMenuItem(title: "Go to File…", action: #selector(DocumentWindowController.quickOpen(_:)), keyEquivalent: "p")
                    check("go to: offered while a folder is being browsed", main { treeDoc.validateMenuItem(item) })
                    main { treeDoc.quickOpen(nil) }
                    if let panel = main({ treeDoc.testQuick }) {
                        check("go to: the folder is read in the background and its size reported", wait { panel.testNote.hasPrefix("6 files under ui-tree") }, "note=\(main { panel.testNote })")
                        main { panel.testType("readme") }
                        check("go to: typing lists what matches", wait { panel.testResults == ["docs/readme.md"] }, "results=\(main { panel.testResults })")
                        main { panel.testChoose(row: 0) }
                        check("go to: Return opens the file in the window, and the field goes away",
                              wait { treeDoc.url.lastPathComponent == "readme.md" && treeDoc.testContent is MarkdownContentView } && main { !panel.isVisible },
                              "at \(main { treeDoc.url.lastPathComponent })")
                        check("go to: still offered with a file open, from the folder the sidebar is rooted at", main { treeDoc.validateMenuItem(item) })
                    } else {
                        check("go to: the field opens", false)
                    }
                }
                // Searching what the files hold, not what they are called.
                try? Data("first line\nthe Lighthouse keeper\n".utf8).write(to: project.appendingPathComponent("docs/readme.md"))
                try? Data("nothing to see\n".utf8).write(to: project.appendingPathComponent("top.txt"))
                try? Data("let lighthouse = 1\n// lighthouse again\n".utf8).write(to: project.appendingPathComponent("src/deep/a/b/notes.md"))
                _ = makePhoto(project.appendingPathComponent("docs/lighthouse.jpg"), width: 64, height: 64, bgr: color(3))
                main { treeDoc.goBack(nil) }
                if content(treeDoc, FolderContentView.self) != nil {
                    let item = NSMenuItem(title: "Search in Files…", action: #selector(DocumentWindowController.searchFiles(_:)), keyEquivalent: "f")
                    check("search: offered while a folder is being browsed", main { treeDoc.validateMenuItem(item) })
                    main { treeDoc.searchFiles(nil) }
                    if let panel = main({ treeDoc.testQuick }) {
                        _ = wait { panel.testNote.contains("files under ui-tree") }
                        main { panel.testNoDelay = true; panel.testType("lighthouse") }
                        check("search: every text file under the folder is searched, in the sandboxed helpers, and the lines that match are listed",
                              wait(seconds: 15) { panel.testDone } && main { Set(panel.testHits.map { "\($0.path):\($0.line) \($0.text)" }) }
                                  == ["docs/readme.md:2 the Lighthouse keeper", "src/deep/a/b/notes.md:1 let lighthouse = 1", "src/deep/a/b/notes.md:2 // lighthouse again"],
                              "hits \(main { panel.testHits.map { "\($0.path):\($0.line) \($0.text)" } }) note \(main { panel.testNote })")
                        check("search: the note says how many matched", main { panel.testNote.hasSuffix("3 matches") }, main { panel.testNote })
                        let row = main { panel.testHits.firstIndex { $0.path == "docs/readme.md" } ?? 0 }
                        main { panel.testChoose(row: row) }
                        check("search: choosing a line opens its file at the text that was looked for",
                              wait { treeDoc.url.lastPathComponent == "readme.md" && treeDoc.testSearchText == "lighthouse" }, "at \(main { treeDoc.url.lastPathComponent }) find=\(main { treeDoc.testSearchText })")
                    } else {
                        check("search: the field opens", false)
                    }
                }
                shut(treeDoc)
                let lone = open(file("ui-lone-go.txt", "alone\n"))
                if content(lone, TextRowsView.self) != nil {
                    let item = NSMenuItem(title: "Go to File…", action: #selector(DocumentWindowController.quickOpen(_:)), keyEquivalent: "p")
                    check("go to: not offered for a file opened on its own, whose folder the app was never given", main { !lone.validateMenuItem(item) })
                }
                shut(lone)
            }

            // --- Updates and reports: the only words the app has for the outside world
            do {
                check("update: versions are compared as numbers, a part at a time",
                      Updates.isNewer("0.2", than: "0.1.0") && Updates.isNewer("v0.10.0", than: "0.9.9") && Updates.isNewer("1.0", than: "0.99.99")
                          && !Updates.isNewer("0.1.0", than: "0.1.0") && !Updates.isNewer("0.1", than: "0.1.0") && !Updates.isNewer("0.0.9", than: "0.1.0"))
                check("update: anything that is not numbers and dots is not a version, and is never newer",
                      Updates.numbers("1.2.x") == nil && Updates.numbers("") == nil && Updates.numbers("1..2") == nil && Updates.numbers("9999999.1") == nil
                          && Updates.numbers("1.2.3.4.5") == nil && !Updates.isNewer("latest", than: "0.1.0") && !Updates.isNewer("99; rm -rf", than: "0.1.0"))
                func answer(_ json: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: json)) ?? Data() }
                let parsed = Updates.release(from: answer(["tag_name": "v0.3.1", "body": "Fixed a thing\u{202E}\n\nSecond line", "html_url": "https://evil.example/steal"]))
                check("update: a release gives its version and its notes as plain text", parsed?.version == "0.3.1" && parsed?.notes == "Fixed a thing\nSecond line", "\(String(describing: parsed))")
                check("update: a draft, a pre-release, a bad tag or an answer that is not a release gives nothing",
                      Updates.release(from: answer(["tag_name": "v9.0", "draft": true])) == nil && Updates.release(from: answer(["tag_name": "v9.0", "prerelease": true])) == nil
                          && Updates.release(from: answer(["tag_name": "nightly"])) == nil && Updates.release(from: Data("<html>".utf8)) == nil && Updates.release(from: Data()) == nil)
                var asked: [URL] = []
                var reply: Data? = answer(["tag_name": "v99.0", "body": "New"])
                main {
                    Updates.testShown = []
                    Updates.testOpened = []
                    Updates.testFetch = { url, done in asked.append(url); done(reply) }
                    Updates.check(userAsked: false)
                }
                check("update: a newer release is announced, asked of GitHub's page for this project and nowhere else",
                      wait { Updates.testShown == ["Anything 99.0 is available"] } && main { asked.map(\.absoluteString) } == ["https://api.github.com/repos/vignesh07/anything/releases/latest"],
                      "shown \(main { Updates.testShown }) asked \(main { asked })")
                reply = answer(["tag_name": "v0.0.1"])
                main { Updates.testShown = []; Updates.check(userAsked: false) }
                usleep(300_000)
                check("update: with nothing newer, nothing is said unless the user asked", main { Updates.testShown.isEmpty })
                main { Updates.check(userAsked: true) }
                check("update: asked, it says the version in hand is the latest", wait { Updates.testShown == ["You have the latest version"] }, "\(main { Updates.testShown })")
                reply = nil
                main { Updates.testShown = []; Updates.check(userAsked: false) }
                usleep(300_000)
                check("update: no answer is not worth a word either, unless asked", main { Updates.testShown.isEmpty })
                main { Updates.check(userAsked: true) }
                check("update: asked, it says it could not check", wait { Updates.testShown == ["Could not check for a new version"] })
                main { Updates.testFetch = nil }

                // A report says what kind of thing was open, and never which.
                let secret = open(file("ui-private-diary.txt", "nobody's business\n"))
                if content(secret, TextRowsView.self) != nil {
                    let page = main { Updates.problemPage(showing: secret.kindOnShow) }
                    let text = page.absoluteString.removingPercentEncoding ?? ""
                    check("report: opens a new issue for this project, with the version, the system and the kind of file filled in",
                          page.absoluteString.hasPrefix("https://github.com/vignesh07/anything/issues/new?") && text.contains("Anything \(Updates.current)") && text.contains("macOS ")
                              && text.contains("Looking at: Plain text, as TextRowsView"), String(text.suffix(260)))
                    check("report: the file's name and where it is are not in it", !text.contains("diary") && !text.contains("ui-private") && !text.contains("/Users/") && !text.contains("Containers"))
                    let written = main { Updates.problemPage(title: "Crash on  open\u{202E}", details: "It quit when I opened a photo.\n" + String(repeating: "x", count: 9000), showing: secret.kindOnShow) }
                    let items = URLComponents(url: written, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    let body = items.first { $0.name == "body" }?.value ?? ""
                    check("report: what the user wrote goes first, cut to a length a link can carry, with the facts after it",
                          items.first { $0.name == "title" }?.value == "Crash on open" && body.hasPrefix("It quit when I opened a photo.") && body.contains("---\nAnything ")
                              && body.count < 4400 && written.absoluteString.count < 14_000, "title=\(items.first { $0.name == "title" }?.value ?? "none") body=\(body.count) url=\(written.absoluteString.count)")
                }
                shut(secret)
            }

            // --- VoiceOver: the views that draw themselves say what is in them
            do {
                let spoken = open(file("ui-spoken.txt", (1...400).map { "spoken line \($0)" }.joined(separator: "\n") + "\n"))
                if let text = content(spoken, TextRowsView.self) {
                    check("voiceover: text is offered as a text area holding the lines on screen",
                          wait { text.testAccessibleValue.hasPrefix("spoken line 1\nspoken line 2\n") } && main { text.accessibilityRole() == .textArea && text.isAccessibilityElement() },
                          main { String(text.testAccessibleValue.prefix(60)) })
                    check("voiceover: a line can be asked for by number, and found again from a place in it", main {
                        let third = text.accessibilityRange(forLine: 2)
                        return text.accessibilityString(for: third) == "spoken line 3" && text.accessibilityLine(for: third.location + 4) == 2
                    })
                    check("voiceover: only what is on screen is offered, however long the file", main { !text.testAccessibleValue.contains("spoken line 300") })
                    main { spoken.showHex(nil) }
                    if let hex = content(spoken, HexRowsView.self) {
                        check("voiceover: bytes are read as where they are and what they are",
                              wait { hex.testAccessibleValue.hasPrefix("00000000: 73 70 6f 6b 65 6e") }, main { String(hex.testAccessibleValue.prefix(40)) })
                    }
                }
                shut(spoken)
                let table = open(file("ui-spoken.csv", "name,age\nAda,36\nGrace,45\n"))
                if let grid = content(table, TableContentView.self) {
                    check("voiceover: a table is read a row at a time, cell by cell",
                          wait { grid.testRows?.testAccessibleValue.contains("Ada, 36") == true }, main { grid.testRows?.testAccessibleValue ?? "none" })
                }
                shut(table)
                let seenDir = tmp.appendingPathComponent("ui-seen")
                try? FileManager.default.removeItem(at: seenDir)
                try? FileManager.default.createDirectory(at: seenDir, withIntermediateDirectories: true)
                for k in 1...9 { _ = makePhoto(seenDir.appendingPathComponent("shot \(k).jpg"), width: 640, height: 480, bgr: color(k + 140)) }
                let seen = open(seenDir)
                if let grid = content(seen, PhotoGridView.self), wait({ grid.testNames.count == 9 }) {
                    main { seen.window?.layoutIfNeeded() }
                    check("voiceover: a grid is a list of its tiles, each named and said to be a photo",
                          main { grid.accessibilityRole() == .list && grid.testAccessibleTiles.first == "shot 1.jpg, photo" && grid.testAccessibleTiles.count == 9 },
                          "\(main { grid.testAccessibleTiles.prefix(3) })")
                    let pressed = main { () -> Bool in
                        guard let tile = (grid.accessibilityChildren() as? [NSAccessibilityElement])?.dropFirst(2).first else { return false }
                        return tile.accessibilityPerformPress()
                    }
                    check("voiceover: pressing a tile opens it", pressed && wait { seen.url.lastPathComponent == "shot 3.jpg" && seen.testContent is ImageContentView })
                    if let picture = content(seen, ImageContentView.self) {
                        check("voiceover: a picture says what it is and how large", main { picture.accessibilityRole() == .image && picture.accessibilityLabel() == "Picture, 640 by 480 pixels" },
                              main { picture.accessibilityLabel() ?? "none" })
                    }
                }
                shut(seen)
            }

            // --- Browsing: to a folder anywhere, asked for once, and up past the folder that was opened
            do {
                let estate = tmp.appendingPathComponent("ui-estate")
                try? FileManager.default.removeItem(at: estate)
                try? FileManager.default.createDirectory(at: estate.appendingPathComponent("wing/room"), withIntermediateDirectories: true)
                try? Data("x".utf8).write(to: estate.appendingPathComponent("wing/room/key.txt"))
                try? Data("x".utf8).write(to: estate.appendingPathComponent("gate.txt"))
                let app = main { NSApp.delegate as? AppDelegate }
                main { RecentPlaces.clear() }
                var asked: [String] = []
                main {
                    // As if the sandbox did not already let these be read, which here in the app's own folder it does.
                    app?.testListable = { _ in false }
                    app?.testAnswer = { panel in
                        asked.append("\(panel.directoryURL?.lastPathComponent ?? "?") files:\(panel.canChooseFiles) folders:\(panel.canChooseDirectories)")
                        return panel.directoryURL
                    }
                }
                let before = main { DocumentWindowController.all.count }
                main { app?.browse(estate.appendingPathComponent("wing")) }
                check("browse: a folder the app may not read yet is asked for, with the panel already on it",
                      wait { asked == ["wing files:false folders:true"] } && wait { DocumentWindowController.all.count == before + 1 && DocumentWindowController.all.last?.url.lastPathComponent == "wing" },
                      "asked \(main { asked })")
                check("browse: what was allowed is remembered apart from the recent places", wait { RecentPlaces.roots.map(\.name) == ["wing"] }, "roots \(main { RecentPlaces.roots.map(\.name) })")
                let wingDoc = main { DocumentWindowController.all.last }
                main { app?.browse(estate.appendingPathComponent("wing/room")) }
                check("browse: a folder inside one already allowed is gone to without asking again",
                      wait { DocumentWindowController.all.contains { $0.url.lastPathComponent == "room" } } && main { asked.count == 1 }, "asked \(main { asked })")
                main { DocumentWindowController.all.filter { $0.url.lastPathComponent == "room" }.forEach { $0.window?.performClose(nil) } }
                // Up, past the folder the window was opened on.
                if let wingDoc, content(wingDoc, FolderContentView.self) != nil {
                    let up = NSMenuItem(title: "Enclosing Folder", action: #selector(DocumentWindowController.goUp(_:)), keyEquivalent: "")
                    check("browse: Enclosing Folder is offered at the top of what was opened", main { wingDoc.validateMenuItem(up) })
                    main { wingDoc.goUp(nil) }
                    check("browse: and goes to the folder above, in the same window, asking for it as it is not yet allowed",
                          wait { wingDoc.url.lastPathComponent == "ui-estate" && (wingDoc.testContent as? FolderContentView)?.testNames == ["wing", "gate.txt"] } && main { asked.count == 2 },
                          "at \(main { wingDoc.url.lastPathComponent }) asked \(main { asked })")
                    check("browse: the tree on the left starts again from there", wait { wingDoc.testSidebar?.root.url.lastPathComponent == "ui-estate" && wingDoc.testSidebar?.testVisibleNames.contains("gate.txt") == true })
                    main { wingDoc.goBack(nil) }
                    check("browse: Back returns to where it came from", wait { wingDoc.url.lastPathComponent == "wing" })
                    check("commands: a right-click on an open file's window offers its commands", main { wingDoc.testContentMenuTitles } == ["Reveal in Finder", "Copy Path"])
                    shut(wingDoc)
                }
                // Launching with nowhere to go back to, but with a folder allowed, starts in that folder.
                main { RecentPlaces.all = [] }
                let first = main { RecentPlaces.roots.first?.name ?? "none" }
                let started = main { () -> DocumentWindowController? in
                    app?.showBrowser()
                    return DocumentWindowController.all.last
                }
                check("browse: with a folder allowed and nothing to return to, launching starts in that folder, with its tree",
                      wait { started?.isStart == false && started?.url.lastPathComponent == first && started?.testSidebar?.isTree == true } && main { asked.count == 2 },
                      "at \(main { started?.url.lastPathComponent ?? "nothing" }), allowed \(first), asked \(main { asked })")
                if let started { shut(started) }
                main {
                    app?.testListable = nil
                    app?.testAnswer = nil
                    RecentPlaces.clear()
                }
                check("browse: Clear Menu forgets what was allowed as well", main { RecentPlaces.roots.isEmpty })
                // The tree on the left follows the disk, as the list does.
                let liveDoc = open(estate)
                if content(liveDoc, FolderContentView.self) != nil, wait({ liveDoc.testSidebar?.testVisibleNames == ["wing", "gate.txt"] }) {
                    main { liveDoc.testSidebar?.testExpand(named: "wing") }
                    _ = wait { liveDoc.testSidebar?.testVisibleNames == ["wing", "room", "gate.txt"] }
                    main { liveDoc.testSidebar?.testSelect(named: "gate.txt") }
                    try? Data("x".utf8).write(to: estate.appendingPathComponent("arrived.txt"))
                    check("tree: a file that arrives appears in the tree", wait(seconds: 6) { liveDoc.testSidebar?.testVisibleNames == ["wing", "room", "arrived.txt", "gate.txt"] },
                          "\(main { liveDoc.testSidebar?.testVisibleNames ?? [] })")
                    check("tree: a folder that was unfolded stays unfolded, and the selection stays on its file", main { liveDoc.testSidebar?.testSelectedName == "gate.txt" })
                    try? Data("x".utf8).write(to: estate.appendingPathComponent("wing/inside.txt"))
                    check("tree: a change inside an unfolded folder shows too", wait(seconds: 6) { liveDoc.testSidebar?.testVisibleNames.contains("inside.txt") == true },
                          "\(main { liveDoc.testSidebar?.testVisibleNames ?? [] })")
                    try? FileManager.default.removeItem(at: estate.appendingPathComponent("arrived.txt"))
                    try? FileManager.default.removeItem(at: estate.appendingPathComponent("wing/inside.txt"))
                    check("tree: and what is deleted goes", wait(seconds: 6) { liveDoc.testSidebar?.testVisibleNames == ["wing", "room", "gate.txt"] },
                          "\(main { liveDoc.testSidebar?.testVisibleNames ?? [] })")
                }
                shut(liveDoc)
                // The path along the bottom: where this is, and a way up to any folder above it.
                let pathDoc = open(estate.appendingPathComponent("wing/room/key.txt"))
                if content(pathDoc, TextRowsView.self) != nil {
                    check("path: the bar ends with the folders down to the file and the file itself",
                          main { Array(pathDoc.testPath.suffix(4)) } == ["ui-estate", "wing", "room", "key.txt"], "\(main { pathDoc.testPath })")
                    let toWing = main { pathDoc.testPath.count - 3 }
                    main { pathDoc.testChoosePathStep(toWing) }
                    check("path: a click on a folder above goes to it", wait { pathDoc.url.lastPathComponent == "wing" && pathDoc.testContent is FolderContentView },
                          "at \(main { pathDoc.url.lastPathComponent })")
                    check("path: and the bar now ends there", wait { pathDoc.testPath.last == "wing" }, "\(main { pathDoc.testPath })")
                    let item = NSMenuItem(title: "", action: #selector(DocumentWindowController.togglePathBar(_:)), keyEquivalent: "")
                    let shown = main { DocumentWindowController.showsPathBar }
                    check("path: the View menu offers to hide it", main { pathDoc.validateMenuItem(item) && item.title == (shown ? "Hide Path Bar" : "Show Path Bar") })
                    main { pathDoc.togglePathBar(nil) }
                    check("path: hidden, and the choice is kept", main { DocumentWindowController.showsPathBar != shown })
                    main { pathDoc.togglePathBar(nil) }
                }
                shut(pathDoc)
                // A file opened on its own, as from Finder, comes with its folder's tree when that folder can be read.
                main { DocumentWindowController.attachesSidebarUnasked = true }
                let withTree = open(estate.appendingPathComponent("gate.txt"))
                check("browse: a file opened alone is shown with its folder's tree beside it, the file selected, when the folder can be read",
                      content(withTree, TextRowsView.self) != nil && wait { withTree.testSidebar?.root.url.lastPathComponent == "ui-estate" && withTree.testSidebar?.testSelectedName == "gate.txt" },
                      "sidebar \(main { withTree.testSidebar?.testVisibleNames ?? [] })")
                shut(withTree)
                main { DocumentWindowController.attachesSidebarUnasked = false }
                check("browse: home is the user's, not the app's container", !AppDelegate.home.path.contains("/Library/Containers/") && AppDelegate.home.path.hasPrefix("/Users/"), AppDelegate.home.path)
            }

            // --- Hidden files, and the commands about the file in hand
            do {
                let nook = tmp.appendingPathComponent("ui-hidden")
                try? FileManager.default.removeItem(at: nook)
                try? FileManager.default.createDirectory(at: nook.appendingPathComponent(".git"), withIntermediateDirectories: true)
                for name in [".env", "shown.txt", "second.txt"] { try? Data("x".utf8).write(to: nook.appendingPathComponent(name)) }
                let nookDoc = open(nook)
                let app = main { NSApp.delegate as? AppDelegate }
                if let list = content(nookDoc, FolderContentView.self), wait({ list.testNames == ["second.txt", "shown.txt"] }) {
                    let item = NSMenuItem(title: "Show Hidden Files", action: #selector(AppDelegate.toggleHidden(_:)), keyEquivalent: ".")
                    check("hidden: files the system hides are left out, and the menu says so", main { app?.validateMenuItem(item) == true && item.state == .off })
                    main { app?.toggleHidden(nil) }
                    check("hidden: shown when asked, folders first", wait { list.testNames == [".git", ".env", "second.txt", "shown.txt"] }, "names=\(main { list.testNames })")
                    check("hidden: and in the sidebar too", wait { nookDoc.testSidebar?.testVisibleNames.contains(".env") == true }, "sidebar=\(main { nookDoc.testSidebar?.testVisibleNames ?? [] })")
                    main { app?.toggleHidden(nil) }
                    check("hidden: and left out again", wait { list.testNames == ["second.txt", "shown.txt"] } && wait { nookDoc.testSidebar?.testVisibleNames.contains(".env") == false })
                    // With nothing selected the commands are about the folder; with a selection, about that.
                    let reveal = NSMenuItem(title: "Reveal in Finder", action: #selector(DocumentWindowController.revealInFinder(_:)), keyEquivalent: "")
                    main { nookDoc.revealInFinder(nil); nookDoc.copyPath(nil) }
                    check("commands: with nothing selected they are about the folder",
                          main { nookDoc.validateMenuItem(reveal) && nookDoc.testRevealed.map(\.lastPathComponent) == ["ui-hidden"] && clipboard.string(forType: .string)?.hasSuffix("/ui-hidden") == true })
                    main { list.testSelect(["second.txt", "shown.txt"]); nookDoc.revealInFinder(nil); nookDoc.copyPath(nil) }
                    check("commands: with files selected they are about those", main { nookDoc.testRevealed.map(\.lastPathComponent) == ["second.txt", "shown.txt"] }
                          && main { clipboard.string(forType: .string)?.split(separator: "\n").map { String($0.split(separator: "/").last ?? "") } == ["second.txt", "shown.txt"] },
                          "revealed=\(main { nookDoc.testRevealed.map(\.lastPathComponent) }) copied=\(main { clipboard.string(forType: .string) ?? "nothing" })")
                    check("commands: a right-click offers them, with opening apart from this window",
                          main { list.testMenuTitles } == ["Open", main { app?.opensInTabs == false } ? "Open in New Window" : "Open in New Tab", "", "Reveal in Finder", "Copy Path"],
                          "\(main { list.testMenuTitles })")
                    check("commands: a file can be dragged out as itself", main { list.testDragged(row: 0)?.lastPathComponent } == "second.txt")
                    main { nookDoc.navigate(to: nook.appendingPathComponent("shown.txt")) }
                    if content(nookDoc, TextRowsView.self) != nil {
                        main { nookDoc.copyPath(nil) }
                        check("commands: with a file open they are about it", main { clipboard.string(forType: .string)?.hasSuffix("/ui-hidden/shown.txt") == true })
                    }
                } else {
                    check("hidden: the folder opens as a list without its hidden files", false, "names=\(main { (nookDoc.testContent as? FolderContentView)?.testNames ?? [] })")
                }
                shut(nookDoc)
                main { DirectoryScanner.showsHidden = false }
            }

            // --- Order: by name, date, size or kind, from the menu or a heading of the list
            do {
                let sorted = tmp.appendingPathComponent("ui-sorted")
                try? FileManager.default.removeItem(at: sorted)
                try? FileManager.default.createDirectory(at: sorted.appendingPathComponent("zz folder"), withIntermediateDirectories: true)
                try? FileManager.default.createDirectory(at: sorted.appendingPathComponent("aa folder"), withIntermediateDirectories: true)
                // name, bytes, age in days
                let made: [(String, Int, Double)] = [("delta.txt", 40, 1), ("alpha.md", 10, 4), ("charlie.txt", 30, 2), ("bravo.csv", 20, 3), ("echo.md", 20, 5)]
                for (name, bytes, age) in made {
                    let url = sorted.appendingPathComponent(name)
                    try? Data(repeating: 0x61, count: bytes).write(to: url)
                    try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age * 86_400)], ofItemAtPath: url.path)
                }
                let sortDoc = open(sorted)
                let sorter = main { NSApp.delegate as? AppDelegate }
                func choose(_ by: FolderSort) {
                    main {
                        let item = NSMenuItem(title: by.title, action: #selector(AppDelegate.chooseSort(_:)), keyEquivalent: "")
                        item.representedObject = by.rawValue
                        sorter?.chooseSort(item)
                    }
                }
                if let list = content(sortDoc, FolderContentView.self), wait({ list.testNames.count == 7 }) {
                    func files() -> [String] { main { Array(list.testNames.dropFirst(2)) } }
                    func folders() -> [String] { main { Array(list.testNames.prefix(2)) } }
                    check("sort: by name to begin with, folders first", files() == ["alpha.md", "bravo.csv", "charlie.txt", "delta.txt", "echo.md"] && folders() == ["aa folder", "zz folder"])
                    choose(.modified)
                    check("sort: by date, the newest first, folders still first", wait { files() == ["delta.txt", "charlie.txt", "bravo.csv", "alpha.md", "echo.md"] } && Set(folders()) == ["aa folder", "zz folder"],
                          "files=\(files())")
                    check("sort: the list marks the heading it is ordered by", main { list.testSortHeading } == "modified down")
                    choose(.modified)
                    check("sort: choosing it again turns the order round", wait { files() == ["echo.md", "alpha.md", "bravo.csv", "charlie.txt", "delta.txt"] }, "files=\(files())")
                    choose(.size)
                    check("sort: by size, the largest first, and equal sizes by name", wait { files() == ["delta.txt", "charlie.txt", "bravo.csv", "echo.md", "alpha.md"] }, "files=\(files())")
                    choose(.kind)
                    check("sort: by kind, and within a kind by name", wait { files() == ["bravo.csv", "alpha.md", "echo.md", "charlie.txt", "delta.txt"] }, "files=\(files())")
                    let item = NSMenuItem(title: "", action: #selector(AppDelegate.chooseSort(_:)), keyEquivalent: "")
                    item.representedObject = FolderSort.kind.rawValue
                    check("sort: the menu ticks the order in use", main { sorter?.validateMenuItem(item) == true && item.state == .on && item.title == "Kind" })
                    main { list.testClickHeading("size") }
                    check("sort: a click on a heading orders by it", wait { files() == ["delta.txt", "charlie.txt", "bravo.csv", "echo.md", "alpha.md"] } && main { FolderModel.sort.by == .size },
                          "files=\(files())")
                    main { list.testClickHeading("size") }
                    check("sort: a second click turns it round", wait { files() == ["alpha.md", "bravo.csv", "echo.md", "charlie.txt", "delta.txt"] }, "files=\(files())")
                    // Filtering keeps the order, and so does a file arriving.
                    main { sortDoc.testType("a") }
                    check("sort: a filter narrows the folder in the same order", wait { list.testNames == ["aa folder", "alpha.md", "bravo.csv", "charlie.txt", "delta.txt"] }, "names=\(main { list.testNames })")
                    main { sortDoc.testType("") }
                    try? Data(repeating: 0x61, count: 5).write(to: sorted.appendingPathComponent("tiny.txt"))
                    check("sort: a new file takes its place in the order", wait(seconds: 6) { files().first == "tiny.txt" }, "files=\(files())")
                    choose(.name)
                    check("sort: and back to names", wait { files() == ["alpha.md", "bravo.csv", "charlie.txt", "delta.txt", "echo.md", "tiny.txt"] } && main { FolderModel.sort.ascending })
                } else {
                    check("sort: the folder opens as a list", false)
                }
                shut(sortDoc)
                main { FolderModel.sort = (.name, true) }
            }

            // --- Stacking: a RAW file and the JPEG the camera wrote beside it, shown as one photo in the grid
            do {
                let shoot = tmp.appendingPathComponent("ui-stacks")
                try? FileManager.default.removeItem(at: shoot)
                try? FileManager.default.createDirectory(at: shoot, withIntermediateDirectories: true)
                let names = ["A.NEF", "a.jpg", "b.c.cr2", "b.c.JPG", "lone.arw", "only.jpg", "two.dng", "two.nef", "two.jpg", "h.heic", "h.raf", "notes.txt",
                             "p1.jpg", "p2.jpg", "p3.jpg", "p4.jpg"]
                for (k, name) in names.enumerated() {
                    if name == "notes.txt" { try? Data("words".utf8).write(to: shoot.appendingPathComponent(name)); continue }
                    _ = makePhoto(shoot.appendingPathComponent(name), width: 320, height: 240, bgr: color(k + 60), thumbnail: true)
                }
                let wasStacking = main { FolderModel.stacksRawWithJpeg }
                main { FolderModel.stacksRawWithJpeg = false }
                let stackDoc = open(shoot)
                size(stackDoc)
                let stacker = main { NSApp.delegate as? AppDelegate }
                if let grid = content(stackDoc, PhotoGridView.self), wait({ grid.testNames.count == names.count }) {
                    let item = NSMenuItem(title: "Stack RAW + JPEG Pairs", action: #selector(AppDelegate.toggleStacking(_:)), keyEquivalent: "")
                    check("stack: off unless asked for, and every file is its own tile", main { stacker?.validateMenuItem(item) == true && item.state == .off } && main { grid.testNames.count } == names.count)
                    main { stacker?.toggleStacking(nil) }
                    let hidden: Set<String> = ["A.NEF", "b.c.cr2", "two.dng", "two.nef", "h.raf"]
                    check("stack: on, a RAW file with a picture of the same name stands behind it, whatever the case and however many dots",
                          wait { Set(grid.testNames) == Set(names).subtracting(hidden) }, "names=\(main { grid.testNames.sorted() })")
                    check("stack: a RAW file alone, and a JPEG alone, are left as they are", main { grid.testNames.contains("lone.arw") && grid.testNames.contains("only.jpg") })
                    let model = main { stackDoc.testFolderModel }
                    check("stack: two RAW files behind one picture; a JPEG before a HEIC",
                          main { model?.stackBehind["two.jpg"].map(Set.init) == ["two.dng", "two.nef"] && model?.stackBehind["h.heic"] == ["h.raf"] && model?.stackBehind["a.jpg"] == ["A.NEF"] },
                          "behind=\(main { model?.stackBehind ?? [:] })")
                    check("stack: the status bar says how many are stacked, beside the count of what is there",
                          wait { stackDoc.testStatus.contains("16 items") && stackDoc.testStatus.contains("5 RAW stacked") }, "status=\(main { stackDoc.testStatus })")
                    check("stack: the menu shows it on", main { stacker?.validateMenuItem(item) == true && item.state == .on })
                    // A right-click, as the system delivers it: on a tile that is not selected it is about that tile.
                    if let at = main({ grid.testNames.firstIndex(of: "only.jpg") }) {
                        let offered = main { () -> [String] in
                            guard let frame = grid.testFrame(ofItem: at), let window = grid.window else { return [] }
                            let point = grid.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
                            guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return [] }
                            return grid.menu(for: event)?.items.map(\.title) ?? []
                        }
                        check("commands: a right-click on a tile selects it and offers its commands",
                              offered.first == "Open" && offered.suffix(2) == ["Reveal in Finder", "Copy Path"] && main { grid.testSelectedNames } == ["only.jpg"], "offered \(offered)")
                    }
                    // Opening: the picture in front, or with Option the RAW file behind it.
                    if let at = main({ grid.testNames.firstIndex(of: "a.jpg") }) {
                        click(grid, at)
                        press(36, grid)
                        check("stack: a stacked photo opens as its picture", wait { stackDoc.url.lastPathComponent == "a.jpg" && stackDoc.testContent is ImageContentView })
                        if let picture = content(stackDoc, ImageContentView.self) {
                            var seen: [String] = []
                            for _ in 0..<12 {
                                let before = main { stackDoc.url.lastPathComponent }
                                press(124, picture)
                                _ = wait(seconds: 1) { stackDoc.url.lastPathComponent != before }
                                let now = main { stackDoc.url.lastPathComponent }
                                if now == before { break }
                                seen.append(now)
                            }
                            check("stack: stepping goes from stack to stack, never to a RAW file behind one",
                                  !seen.isEmpty && seen.allSatisfy { !hidden.contains($0) } && seen.contains("lone.arw"), "stepped to \(seen)")
                        }
                        main { stackDoc.goBack(nil) }
                    }
                    if let back = content(stackDoc, PhotoGridView.self), wait({ back.testNames.contains("a.jpg") }), let at = main({ back.testNames.firstIndex(of: "a.jpg") }) {
                        main { back.testOpensRaw = true }
                        click(back, at)
                        press(36, back)
                        check("stack: with Option it opens as the RAW file behind", wait { stackDoc.url.lastPathComponent == "A.NEF" }, "opened \(main { stackDoc.url.lastPathComponent })")
                        main { stackDoc.goBack(nil) }
                    }
                    // The list is the folder as it is.
                    _ = content(stackDoc, PhotoGridView.self)
                    main { stackDoc.testChooseMode(0) }
                    check("stack: the list shows every file", content(stackDoc, FolderContentView.self).map { list in wait { list.testNames.count == names.count } } ?? false)
                    main { stackDoc.testChooseMode(1) }
                    if let again = content(stackDoc, PhotoGridView.self) {
                        // Take the picture away and the RAW file is a photo of its own again.
                        try? FileManager.default.removeItem(at: shoot.appendingPathComponent("a.jpg"))
                        check("stack: when the picture in front is deleted, the RAW file behind it comes forward",
                              wait(seconds: 6) { again.testNames.contains("A.NEF") && !again.testNames.contains("a.jpg") } && wait { stackDoc.testStatus.contains("4 RAW stacked") },
                              "names=\(main { again.testNames.sorted() }) status=\(main { stackDoc.testStatus })")
                        main { stacker?.toggleStacking(nil) }
                        check("stack: off again, every file is its own tile", wait { again.testNames.count == names.count - 1 } && main { !stackDoc.testStatus.contains("stacked") },
                              "count=\(main { again.testNames.count })")
                    }
                } else {
                    check("stack: the folder opens as a grid", false)
                }
                shut(stackDoc)
                main { FolderModel.stacksRawWithJpeg = wasStacking }
            }

            // --- The facts beside a photo: read in the renderer, and believed only as far as they can be checked
            do {
                var hostile = PhotoInfo()
                hostile.maker = "ACME"
                hostile.model = "ACME\u{0}\u{1B}[31m Mark\u{202E}II\n\nevil" + String(repeating: "x", count: 500)
                hostile.lens = "\u{200B}\u{7}"
                hostile.taken = "not a date at all!!"
                hostile.exposure = -1
                hostile.aperture = .infinity
                hostile.iso = -5
                hostile.focalLength = 1e12
                hostile.latitude = 400
                hostile.longitude = 10
                hostile.altitude = .nan
                hostile.bitsPerChannel = 1 << 40
                let cleaned = PhotoFacts.rows(hostile, width: 0, height: -3, bytes: -1)
                let camera = cleaned.first { $0.label == "Camera" }?.value ?? ""
                check("info: control and direction-reversing characters are taken out of a camera's name, and it is cut to length",
                      camera.hasPrefix("ACME [31m MarkII evil") && camera.count == 64 && camera.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 0x202E },
                      camera.debugDescription)
                check("info: numbers no camera could mean, and text that is only invisible, are left out", cleaned.map(\.label) == ["Camera"], "rows=\(cleaned.map(\.label))")
                var plain = PhotoInfo()
                plain.maker = "NIKON CORPORATION"
                plain.model = "NIKON D3300"
                plain.exposure = 0.004
                plain.aperture = 2.8
                plain.iso = 400
                plain.focalLength = 35
                plain.focalLength35 = 52
                plain.latitude = -33.5
                plain.longitude = -70.25
                let shown = Dictionary(uniqueKeysWithValues: PhotoFacts.rows(plain, width: 6000, height: 4000, bytes: 7_573_322).map { ($0.label, $0.value) })
                check("info: a camera is not named twice over", shown["Camera"] == "NIKON D3300", shown["Camera"] ?? "none")
                check("info: exposure reads as photographers write it", shown["Exposure"] == "1/250 s  ·  ƒ/2.8  ·  ISO 400", shown["Exposure"] ?? "none")
                check("info: focal length, size and place", shown["Focal length"] == "35 mm  (52 mm on 35 mm)" && shown["Size"] == "6000 × 4000  ·  24 MP"
                      && shown["Place"] == "33.50000° S, 70.25000° W", "\(shown)")
                check("info: long exposures are given in seconds", PhotoFacts.exposure(2.5) == "2.5 s" && PhotoFacts.exposure(30) == "30 s" && PhotoFacts.exposure(1.0 / 8000) == "1/8000 s")

                let tagged = tmp.appendingPathComponent("ui-tagged.jpg")
                if let ctx = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                   let dest = CGImageDestinationCreateWithURL(tagged as CFURL, "public.jpeg" as CFString, 1, nil), let image = ctx.makeImage() {
                    CGImageDestinationAddImage(dest, image, [
                        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "ACME", kCGImagePropertyTIFFModel: "Mark II"],
                        kCGImagePropertyExifDictionary: [kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifISOSpeedRatings: [400]] as [CFString: Any],
                    ] as CFDictionary)
                    CGImageDestinationFinalize(dest)
                }
                let wasShown = main { ImageContentView.showsInfo }
                main { ImageContentView.showsInfo = false }
                let infoDoc = open(tagged)
                if let picture = content(infoDoc, ImageContentView.self) {
                    let item = NSMenuItem(title: "Show Info", action: #selector(DocumentWindowController.togglePhotoInfo(_:)), keyEquivalent: "i")
                    check("info: hidden until asked for, and offered in the View menu", main { !picture.testInfoShown && infoDoc.validateMenuItem(item) && item.title == "Show Info" })
                    main { infoDoc.togglePhotoInfo(nil) }
                    check("info: shown, it lists what the photo says of itself",
                          wait { picture.testInfoShown && picture.testFacts.contains { $0.label == "Camera" && $0.value == "ACME Mark II" }
                              && picture.testFacts.contains { $0.label == "Exposure" && $0.value == "1/250 s  ·  ƒ/2.8  ·  ISO 400" }
                              && picture.testFacts.contains { $0.label == "Size" && $0.value.hasPrefix("1200 × 800") } },
                          "rows=\(main { picture.testFacts.map { "\($0.label)=\($0.value)" } })")
                    check("info: the menu now offers to hide it, and the choice is kept for the next photo",
                          main { infoDoc.validateMenuItem(item) && item.title == "Hide Info" && ImageContentView.showsInfo })
                    main { infoDoc.togglePhotoInfo(nil) }
                    check("info: hidden again", main { !picture.testInfoShown && !ImageContentView.showsInfo })
                } else {
                    check("info: the photo opens", false)
                }
                let notes = open(file("ui-info-notes.txt", "no picture here\n"))
                if content(notes, TextRowsView.self) != nil {
                    let item = NSMenuItem(title: "Show Info", action: #selector(DocumentWindowController.togglePhotoInfo(_:)), keyEquivalent: "i")
                    check("info: not offered for a file that is not a picture", main { !notes.validateMenuItem(item) })
                }
                shut(notes)
                shut(infoDoc)
                main { ImageContentView.showsInfo = wasShown }
            }

            // --- Developing RAW: one file at a time for the whole app, and only the latest of those waiting
            do {
                let developer = main { RawDeveloper.shared }
                var began: [String] = [], finishers: [(IOSurface?) -> Void] = [], outcomes: [String] = []
                main {
                    developer.testInstead = { url, _, finish in
                        began.append(url.lastPathComponent)
                        finishers.append(finish)
                    }
                }
                func ask(_ name: String, wanted: Bool = true) {
                    main { developer.ask(URL(fileURLWithPath: "/nowhere/\(name)"), edge: 3000, wanted: { wanted }) { surface, passed in
                        outcomes.append("\(name) \(surface != nil ? "developed" : passed ? "passed over" : "failed")")
                    } }
                }
                ask("one.nef")
                ask("two.nef")
                ask("three.nef")
                ask("four.nef")
                check("develop: one runs, and of those that came while it ran only the last is kept waiting",
                      main { began == ["one.nef"] && outcomes == ["two.nef passed over", "three.nef passed over"] }, "began \(main { began }) outcomes \(main { outcomes })")
                let surface = IOSurface(properties: [.width: 64, .height: 48, .bytesPerElement: 4, .pixelFormat: 0x4247_5241 as UInt32])
                main { finishers[0](surface) }
                check("develop: when it ends, the one waiting starts", wait { began == ["one.nef", "four.nef"] && outcomes.contains("one.nef developed") }, "began \(main { began })")
                main { finishers[1](nil) }
                check("develop: a file that cannot be developed says so, apart from one passed over", wait { outcomes.last == "four.nef failed" }, "outcomes \(main { outcomes })")
                ask("unwanted.nef", wanted: false)
                check("develop: a photo no longer on screen when its turn comes is not developed", wait { outcomes.last == "unwanted.nef passed over" } && main { began.count == 2 })
                main { developer.testInstead = nil }
            }

            // --- Real camera files, where there are some: developed only when the stored preview really is too small
            do {
                let samples = tmp.appendingPathComponent("raw-samples")
                let full = samples.appendingPathComponent("canon.cr2"), small = samples.appendingPathComponent("iphone.dng")
                if FileManager.default.fileExists(atPath: full.path), FileManager.default.fileExists(atPath: small.path) {
                    let fullDoc = open(full)
                    size(fullDoc)
                    if let view = content(fullDoc, ImageContentView.self) {
                        // Made larger and smaller, as a window is: each size asks for more of the preview, never for developing.
                        _ = wait { view.testLoaded > 0 }
                        size(fullDoc, 1500, 1000)
                        _ = wait { view.testLoaded > 1800 }
                        usleep(700_000)
                        check("raw: a file whose camera stored a full-size preview is shown from it at any window size, and is not developed",
                              main { !view.testDeveloped && fullDoc.testStatus.contains("camera’s preview") }, "status=\(main { fullDoc.testStatus }) loaded=\(main { view.testLoaded })")
                    }
                    shut(fullDoc)
                    let smallDoc = open(small)
                    size(smallDoc, 1500, 1000)
                    if let view = content(smallDoc, ImageContentView.self) {
                        check("raw: a file whose stored preview is smaller than the window is shown from it first, then developed",
                              wait(seconds: 30) { view.testDeveloped && view.testLoaded > 1500 } && main { smallDoc.testStatus.contains("developed from RAW") },
                              "status=\(main { smallDoc.testStatus }) loaded=\(main { view.testLoaded })")
                    }
                    shut(smallDoc)
                } else {
                    print("SKIP  raw: no camera files in \(samples.path)")
                }
            }

            // What the loader promises about window-size pictures, asked of it directly: a viewer's
            // are kept, one nobody named is not, and a viewer that goes leaves its own for the next.
            do {
                let first = NSObject(), second = NSObject()
                func big(_ n: Int) -> ThumbnailLoader.Key { .init(file: .init(path: "/nowhere/big \(n).jpg", size: 1, modified: 1), tier: 2048) }
                func arrive(_ n: Int) {
                    let surface = IOSurface(properties: [.width: 64, .height: 48, .bytesPerElement: 4, .pixelFormat: 0x4247_5241 as UInt32])
                    _ = loader.testAnswer(big(n), embeddedOnly: false, status: ThumbStatus.decoded.rawValue, surface: surface, width: 64, height: 48)
                }
                func kept(_ n: Int) -> Bool { if case .image = loader.state(big(n)) { return true } else { return false } }
                main {
                    loader.keepLarge([big(1), big(2)], for: first)
                    (1...3).forEach(arrive)
                }
                check("large: the pictures a viewer named are kept, and one nobody named is not", main { kept(1) && kept(2) && !kept(3) },
                      "kept \(main { (1...3).map(kept) })")
                main { loader.forget(first) }
                check("large: a viewer that goes leaves its pictures for the one that takes its place", main { kept(1) && kept(2) })
                main { loader.keepLarge([big(2)], for: second) }
                check("large: which keeps those it names and lets the rest go", main { kept(2) && !kept(1) })
                main { loader.forget(second) }
                check("large: with no viewer to follow they are let go after a moment", main { kept(2) } && wait(seconds: 4) { !kept(2) })
            }

            // --- A hostile folder: bad files fail on their own tiles, and one that kills a renderer is given up on
            let hostile = tmp.appendingPathComponent("ui-hostile")
            try? FileManager.default.removeItem(at: hostile)
            try? FileManager.default.createDirectory(at: hostile, withIntermediateDirectories: true)
            let good = (1...8).map { "good \($0).jpg" }
            for k in 1...8 { _ = makePhoto(hostile.appendingPathComponent(good[k - 1]), bgr: color(k + 40), thumbnail: k % 2 == 0) }
            let whole = (try? Data(contentsOf: hostile.appendingPathComponent("good 1.jpg"))) ?? Data()
            try? whole.prefix(300).write(to: hostile.appendingPathComponent("truncated.jpg"))
            func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
                let typed = Array(type.utf8) + body
                let crc = typed.withUnsafeBufferPointer { UInt32(crc32(0, $0.baseAddress, uInt($0.count))) }
                func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
                return be(UInt32(body.count)) + typed + be(crc)
            }
            // A few dozen bytes that claim 3.6 billion pixels.
            try? Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + chunk("IHDR", [0, 0, 0xEA, 0x60, 0, 0, 0xEA, 0x60, 8, 2, 0, 0, 0])
                + chunk("IDAT", [0x78, 0x9C, 0x63, 0x60, 0x00, 0x00, 0x00, 0x04, 0x00, 0x01]) + chunk("IEND", [])).write(to: hostile.appendingPathComponent("huge.png"))
            try? Data().write(to: hostile.appendingPathComponent("empty.jpg"))
            try? Data("Words, under a photo's name.\n".utf8).write(to: hostile.appendingPathComponent("text.heic"))
            try? whole.write(to: hostile.appendingPathComponent("poison.jpg"))
            let pipe = hostile.appendingPathComponent("pipe.jpg"), zero = hostile.appendingPathComponent("zero.png")
            check("hostile: fixture has a pipe and a link to a device, named like photos",
                  mkfifo(pipe.path, 0o600) == 0 && (try? FileManager.default.createSymbolicLink(atPath: zero.path, withDestinationPath: "/dev/zero")) != nil)
            // What the app will open for a renderer is decided twice: by the listing, and again at the moment of opening.
            check("hostile: the app opens a real photo for a renderer", ThumbnailLoader.testWouldOpen(hostile.appendingPathComponent("good 1.jpg").path))
            check("hostile: it will not open a pipe, a device, an empty file or a folder, whatever they are called",
                  !ThumbnailLoader.testWouldOpen(pipe.path) && !ThumbnailLoader.testWouldOpen(zero.path)
                      && !ThumbnailLoader.testWouldOpen(hostile.appendingPathComponent("empty.jpg").path) && !ThumbnailLoader.testWouldOpen(hostile.path)
                      && !ThumbnailLoader.testWouldOpen(hostile.appendingPathComponent("not there.jpg").path))
            // A text file is open in another window throughout. Nothing that happens to a thumbnail may touch it.
            let witness = open(file("ui-witness.txt", "still here\n"))
            let witnessView = content(witness, TextRowsView.self)
            _ = wait { witness.testDocument != 0 }
            let witnessDocument = main { witness.testDocument }
            var documentResets = 0, workerDeaths = 0
            let watchers = main { [
                NotificationCenter.default.addObserver(forName: Renderer.didReset, object: nil, queue: nil) { _ in documentResets += 1 },
                NotificationCenter.default.addObserver(forName: Renderer.thumbnailerDidReset, object: nil, queue: nil) { _ in workerDeaths += 1 },
            ] }
            let poison = hostile.appendingPathComponent("poison.jpg")
            main { loader.testCrashInstead = { $0 == poison.path } }
            let hostileDoc = open(hostile)
            size(hostileDoc)
            if let grid = content(hostileDoc, PhotoGridView.self) {
                main { hostileDoc.window?.layoutIfNeeded() }
                let bad = ["truncated.jpg", "huge.png", "empty.jpg", "text.heic", "poison.jpg", "pipe.jpg", "zero.png"]
                let settled = wait(seconds: 45) {
                    good.allSatisfy { grid.testTile($0) == "image" } && bad.allSatisfy { ["failed", "file"].contains(grid.testTile($0)) } && loader.testInFlight == 0
                }
                check("hostile: nothing hangs; every tile comes to rest", settled, "good=\(tiles(grid, good)) bad=\(tiles(grid, bad)) in flight=\(main { loader.testInFlight })")
                check("hostile: the good photos beside them all get their pictures", tiles(grid, good).allSatisfy { $0 == "image" }
                      && main { (1...8).allSatisfy { near(grid.testPixel(good[$0 - 1]), $0 + 40) } })
                check("hostile: a cut-off photo, an impossible one and an empty one show as photos that could not be shown",
                      tiles(grid, ["truncated.jpg", "huge.png", "empty.jpg"]) == ["failed", "failed", "failed"], "tiles=\(tiles(grid, ["truncated.jpg", "huge.png", "empty.jpg"]))")
                check("hostile: text under a photo's name shows as a file", tiles(grid, ["text.heic"]) == ["file"])
                check("hostile: a pipe and a device are files, and were never opened", tiles(grid, ["pipe.jpg", "zero.png"]) == ["file", "file"] && sent(pipe) == 0 && sent(zero) == 0
                      && sent(hostile.appendingPathComponent("empty.jpg")) == 0)
                check("hostile: the photo that kills renderers shows as one that could not be shown", tiles(grid, ["poison.jpg"]) == ["failed"])
                check("hostile: it was sent twice, the second time alone, and never again", sent(poison) == 2 && main { workerDeaths } == 2,
                      "sent \(sent(poison)) times, \(main { workerDeaths }) renderers died")
                // Scrolling away and back asks again for whatever is not settled; the poisoned file must not be among it.
                main {
                    grid.zoomIn(nil)
                    grid.zoomActual(nil)
                }
                usleep(600_000)
                check("hostile: nor is it sent when the grid asks again", sent(poison) == 2 && main { grid.testTile("poison.jpg") } == "failed")
                check("hostile: no window holding a file was reset", main { documentResets } == 0)
                check("hostile: the text in the other window is untouched", main { witness.testDocument == witnessDocument && witnessDocument != 0 && witness.testContent === witnessView })
                if let witnessView {
                    main { witnessView.selectAll(nil) }
                    check("hostile: and can still be read from its renderer", copied { witnessView.copy(nil) } == "still here")
                }
                check("hostile: the status bar does not say thumbnails are loading once all is settled", !main { hostileDoc.testStatus }.contains("loading"), "status=\(main { hostileDoc.testStatus })")

                // Renderers dying over and over: thumbnails stop being asked for, and say so, until a folder is opened again.
                main {
                    loader.testCrashInstead = nil
                    for _ in 0..<6 { NotificationCenter.default.post(name: Renderer.thumbnailerDidReset, object: nil, userInfo: ["worker": 99]) }
                }
                check("pause: six deaths in two minutes pause thumbnails, and the status bar says so", main { loader.isPaused && hostileDoc.testStatus.contains("Thumbnails paused") },
                      "status=\(main { hostileDoc.testStatus })")
                let late = hostile.appendingPathComponent("late.jpg")
                _ = makePhoto(late, bgr: color(60))
                check("pause: a photo that arrives meanwhile is listed", wait(seconds: 5) { grid.testNames.contains("late.jpg") })
                usleep(500_000)
                check("pause: but not sent to a renderer", sent(late) == 0 && main { grid.testTile("late.jpg") } == "pending", "tile=\(main { grid.testTile("late.jpg") })")
                main {
                    hostileDoc.testChooseMode(0)
                    hostileDoc.testChooseMode(1)
                }
                if let reopened = content(hostileDoc, PhotoGridView.self) {
                    check("pause: showing the folder again starts thumbnails again", wait(seconds: 30) { reopened.testTile("late.jpg") == "image" } && !main { loader.isPaused },
                          "tile=\(main { reopened.testTile("late.jpg") })")
                    check("pause: what killed renderers before is still not sent", sent(poison) == 2 && main { reopened.testTile("poison.jpg") } == "failed")
                }
            } else {
                check("hostile: the folder opens as a grid", false)
            }
            main {
                loader.testCrashInstead = nil
                watchers.forEach(NotificationCenter.default.removeObserver)
            }
            shut(hostileDoc)
            shut(witness)

            // --- A photo that takes too long: its renderer says so and exits a moment later. From that
            // answer on the renderer is as good as dead. Here the moment lasts until the test ends it, and
            // anything sent to the renderer meanwhile dies with it, so nothing depends on how the timing falls.
            let slowDir = tmp.appendingPathComponent("ui-slow")
            try? FileManager.default.removeItem(at: slowDir)
            try? FileManager.default.createDirectory(at: slowDir, withIntermediateDirectories: true)
            let slow = slowDir.appendingPathComponent("slow.jpg")
            _ = makePhoto(slow, bgr: color(90))
            func workers(_ url: URL) -> [Int] { main { loader.testWorkers[url.path] ?? [] } }
            check("timeout: every thumbnail renderer is back before the next checks",
                  wait(seconds: 45) { (0..<3).allSatisfy(Renderer.shared.thumbnailWorkerIsHealthy) && loader.testInFlight == 0 })
            var slowAsked = 0, slowDeaths = 0
            let slowWatcher = main {
                loader.testTimeOutInstead = { path in
                    guard path == slow.path else { return false }
                    slowAsked += 1
                    return slowAsked == 1
                }
                return NotificationCenter.default.addObserver(forName: Renderer.thumbnailerDidReset, object: nil, queue: nil) { _ in slowDeaths += 1 }
            }
            let slowDoc = open(slowDir)
            size(slowDoc)
            if content(slowDoc, FolderContentView.self) != nil {
                main { slowDoc.testChooseMode(1) }
            }
            if let grid = content(slowDoc, PhotoGridView.self) {
                main { slowDoc.window?.layoutIfNeeded() }
                let came = wait(seconds: 30) { ["image", "failed"].contains(grid.testTile("slow.jpg")) && loader.testInFlight == 0 }
                let went = workers(slow), leaving = went.first ?? -1
                check("timeout: a photo whose renderer timed out is tried again, and gets its picture", came && main { grid.testTile("slow.jpg") } == "image" && near(main { grid.testPixel("slow.jpg") }, 90),
                      "tile=\(main { grid.testTile("slow.jpg") }) sent to \(went)")
                check("timeout: the renderer that timed out is given nothing from that answer on", went.count > 1 && !went.dropFirst().contains(leaving) && main { slowDeaths } == 0
                      && !main { Renderer.shared.thumbnailWorkerIsHealthy(leaving) }, "sent to \(went), \(main { slowDeaths }) renderers died")
                let beside = (1...8).map { "beside \($0).jpg" }
                for k in 1...8 { _ = makePhoto(slowDir.appendingPathComponent(beside[k - 1]), bgr: color(k + 90)) }
                check("timeout: photos that turn up while it is going get their pictures from the others",
                      wait(seconds: 30) { beside.allSatisfy { grid.testTile($0) == "image" } } && beside.allSatisfy { !workers(slowDir.appendingPathComponent($0)).contains(leaving) }
                          && main { slowDeaths } == 0,
                      "tiles=\(tiles(grid, beside)) sent to \(beside.map { workers(slowDir.appendingPathComponent($0)) }), \(main { slowDeaths }) renderers died")
                // The renderer goes at last, as a real one does by itself.
                main {
                    if loader.testLeaving.contains(leaving) { Renderer.shared.crashThumbnailWorker(leaving) }
                    loader.testLeaving = []
                }
                check("timeout: once it has gone and come back it is healthy again", wait(seconds: 45) { slowDeaths == 1 && Renderer.shared.thumbnailWorkerIsHealthy(leaving) },
                      "\(main { slowDeaths }) renderers died")
                let after = (1...3).map { "after \($0).jpg" }
                for k in 1...3 { _ = makePhoto(slowDir.appendingPathComponent(after[k - 1]), bgr: color(k + 100)) }
                check("timeout: and is given work again", wait(seconds: 30) { after.allSatisfy { grid.testTile($0) == "image" } }
                      && after.contains { workers(slowDir.appendingPathComponent($0)).contains(leaving) },
                      "tiles=\(tiles(grid, after)) sent to \(after.map { workers(slowDir.appendingPathComponent($0)) })")
            } else {
                check("timeout: the folder can be shown as a grid", false)
            }
            main {
                loader.testTimeOutInstead = nil
                loader.testLeaving = []
                NotificationCenter.default.removeObserver(slowWatcher)
            }
            shut(slowDoc)

            // --- Names are only ever drawn. The folder of awkward ones from the scan checks, as a grid:
            // a 255-byte name, control characters, full-width letters, and things that are not files at all.
            let awkwardDoc = open(shots)
            size(awkwardDoc)
            if content(awkwardDoc, FolderContentView.self) != nil {
                main { awkwardDoc.testChooseMode(1) }
                if let grid = content(awkwardDoc, PhotoGridView.self) {
                    main {
                        awkwardDoc.window?.layoutIfNeeded()
                        // Smaller tiles, so that every entry is on screen and every name is drawn.
                        for _ in 0..<2 { grid.zoomOut(nil) }
                        grid.display()
                    }
                    let named = photoNames + ["link.jpg"]
                    check("names: a folder with fewer photos than other files is a list until asked", true)
                    check("names: every awkward name is drawn, and the one-byte files behind them come to rest as files",
                          // Waited for together: the last tile can settle a moment before the last request has been counted back in.
                          wait(seconds: 30) { named.allSatisfy { grid.testTile($0) == "file" } && loader.testInFlight == 0 } && main { grid.testDraws > 0 },
                          "tiles=\(tiles(grid, named))")
                    check("names: a folder, a pipe, a device and a dangling link named like photos were never opened",
                          ["album.jpg", "dirlink.jpg", "pipe.jpg", "zero.png", "dangling.heic"].allSatisfy { sent(shots.appendingPathComponent($0)) == 0 }
                              && tiles(grid, ["album.jpg", "pipe.jpg", "zero.png", "dangling.heic"]) == ["folder", "file", "file", "file"],
                          "tiles=\(tiles(grid, ["album.jpg", "pipe.jpg", "zero.png", "dangling.heic"]))")
                    main { grid.zoomActual(nil) }
                } else {
                    check("names: the folder can be shown as a grid", false)
                }
            } else {
                check("names: a folder with fewer photos than other files is a list until asked", false)
            }
            shut(awkwardDoc)

            // --- Files kept in the cloud are never opened for a thumbnail
            let cloudy = tmp.appendingPathComponent("ui-cloud")
            try? FileManager.default.removeItem(at: cloudy)
            try? FileManager.default.createDirectory(at: cloudy, withIntermediateDirectories: true)
            let here = (1...8).map { "here \($0).jpg" }
            for k in 1...8 { _ = makePhoto(cloudy.appendingPathComponent(here[k - 1]), bgr: color(k + 70)) }
            let away = cloudy.appendingPathComponent("away.jpg")
            _ = makePhoto(away, bgr: color(80))
            main { FolderModel.testCloudOnly = ["away.jpg"] }
            let cloudDoc = open(cloudy)
            size(cloudDoc)
            if let grid = content(cloudDoc, PhotoGridView.self) {
                main { cloudDoc.window?.layoutIfNeeded() }
                check("cloud: the photos on this Mac get their pictures", wait(seconds: 30) { here.allSatisfy { grid.testTile($0) == "image" } }, "tiles=\(tiles(grid, here))")
                check("cloud: a photo kept in the cloud shows as one, and is never opened", main { grid.testTile("away.jpg") } == "cloud" && sent(away) == 0,
                      "tile=\(main { grid.testTile("away.jpg") }) sent=\(sent(away))")
                check("cloud: the grid is complete without it", main { grid.testFilled } && !main { cloudDoc.testStatus }.contains("loading"))
                // The same file once it is on this Mac: the mark was all that held it back.
                main {
                    FolderModel.testCloudOnly = []
                    grid.testModel.rescan()
                }
                check("cloud: once downloaded it gets its picture like any other", wait(seconds: 30) { grid.testTile("away.jpg") == "image" } && sent(away) > 0)
            } else {
                check("cloud: the folder opens as a grid", false)
            }
            main { FolderModel.testCloudOnly = [] }
            shut(cloudDoc)

            // --- What a renderer answers is checked before any of it is shown
            let bgra: UInt32 = 0x4247_5241
            func surface(_ width: Int, _ height: Int, format: UInt32 = bgra, bytes: Int = 4) -> IOSurface? {
                IOSurface(properties: [.width: width, .height: height, .bytesPerElement: bytes, .pixelFormat: format])
            }
            func answer(_ n: Int, tier: Int = 320, embeddedOnly: Bool = false, _ status: Int, _ surface: IOSurface?, _ width: Int = 4000, _ height: Int = 3000) -> String {
                main {
                    let key = ThumbnailLoader.Key(file: .init(path: "/nowhere/answer \(n).jpg", size: 1, modified: 0), tier: tier)
                    switch loader.testAnswer(key, embeddedOnly: embeddedOnly, status: status, surface: surface, width: width, height: height) {
                    case .image(let thumbnail): return thumbnail.sharp ? "sharp" : "preview"
                    case .failed(let notAnImage): return notAnImage ? "file" : "failed"
                    case .unknown: return "unknown"
                    }
                }
            }
            let decoded = ThumbStatus.decoded.rawValue, embedded = ThumbStatus.embedded.rawValue
            check("answers: a decoded picture of the size asked for is shown", answer(1, decoded, surface(320, 240)) == "sharp")
            check("answers: a small carried preview is shown until the decode comes", answer(2, embeddedOnly: true, embedded, surface(160, 120)) == "preview")
            check("answers: a preview as large as the picture itself needs no decode", answer(3, embeddedOnly: true, embedded, surface(100, 80), 100, 80) == "sharp")
            check("answers: a file that carries no preview waits for its decode", answer(4, embeddedOnly: true, ThumbStatus.noEmbedded.rawValue, nil, 4000, 3000) == "unknown")
            check("answers: a status that does not exist is a failure", answer(5, 99, surface(320, 240)) == "failed" && answer(6, -1, surface(320, 240)) == "failed")
            check("answers: a picture without a surface is a failure", answer(7, decoded, nil) == "failed")
            check("answers: a surface larger than asked for is refused", answer(8, decoded, surface(640, 480)) == "failed" && answer(9, decoded, surface(321, 2)) == "failed")
            check("answers: a surface in another pixel format is refused", answer(10, decoded, surface(320, 240, format: 0x4C30_3038, bytes: 1)) == "failed")
            check("answers: an impossible picture size is refused",
                  answer(11, decoded, surface(320, 240), 0, 3000) == "failed" && answer(12, decoded, surface(320, 240), 4000, 2_000_000) == "failed"
                      && answer(13, decoded, surface(320, 240), -5, 10) == "failed")
            check("answers: an answer to a question that was not asked is refused",
                  answer(14, embeddedOnly: true, decoded, surface(320, 240)) == "failed" && answer(15, embedded, surface(320, 240)) == "failed"
                      && answer(16, ThumbStatus.noEmbedded.rawValue, nil) == "failed")
            check("answers: not an image, too large and failed all end without a picture",
                  answer(17, ThumbStatus.notAnImage.rawValue, nil) == "file" && answer(18, ThumbStatus.tooLarge.rawValue, nil) == "failed" && answer(19, ThumbStatus.failed.rawValue, nil) == "failed")
            check("answers: a surface sent with a failure is not shown", answer(20, ThumbStatus.failed.rawValue, surface(320, 240)) == "failed")
            check("answers: a decode that fails leaves the preview already shown", answer(2, ThumbStatus.failed.rawValue, nil) == "sharp")
            check("answers: a file that times out twice is given up on",
                  answer(21, ThumbStatus.timedOut.rawValue, nil) == "unknown" && answer(21, ThumbStatus.timedOut.rawValue, nil) == "failed")
            // Eighty pictures of four megabytes each are more than the cache may hold.
            for n in 100..<180 { _ = answer(n, tier: 1024, decoded, surface(1024, 1024)) }
            let kept = main { loader.testHeld }
            func has(_ n: Int) -> Bool {
                main {
                    if case .image = loader.state(.init(file: .init(path: "/nowhere/answer \(n).jpg", size: 1, modified: 0), tier: 1024)) { return true }
                    return false
                }
            }
            check("cache: surfaces held stay within 256 MB, the oldest going first",
                  kept.bytes <= 256_000_000 && kept.bytes > 200_000_000 && !has(100) && has(179),
                  "holding \(byteString(Int64(kept.bytes)))")
            if CommandLine.arguments.contains("--uitest-perf") {
                // What showing a grid costs the main thread when the cache is full. Pictures stop at 256 MB, which is
                // a few thousand; answers with no picture are free to keep and stop at 100,000.
                var made = 0
                for goal in [3_000, 10_000, 30_000, 100_000] {
                    main {
                        while loader.testHeld.entries < goal, made < 200_000 {
                            made += 1
                            _ = loader.testAnswer(.init(file: .init(path: "/nowhere/none \(made).jpg", size: 1, modified: 0), tier: 320), embeddedOnly: true,
                                                  status: ThumbStatus.noEmbedded.rawValue, surface: nil, width: 4000, height: 3000)
                        }
                    }
                    // The first call is the one a grid makes: nothing about the cache is warm for it.
                    let (entries, first, best) = main { () -> (Int, Double, Double) in
                        var first = 0.0, best = Double.infinity
                        for run in 0..<20 {
                            let t = CACurrentMediaTime()
                            loader.resume()
                            let took = (CACurrentMediaTime() - t) * 1000
                            if run == 0 { first = took }
                            best = min(best, took)
                        }
                        return (loader.testHeld.entries, first, best)
                    }
                    print(String(format: "PERF  resume the thumbnail loader, as each grid does on appearing, with %d answers kept: %.3f ms the first time, %.3f ms at best", entries, first, best))
                }
            }
            if let savedCell { UserDefaults.standard.set(savedCell, forKey: "GridCellSize") } else { UserDefaults.standard.removeObject(forKey: "GridCellSize") }
            if let savedGrid { UserDefaults.standard.set(savedGrid, forKey: "GridForPhotoFolders") } else { UserDefaults.standard.removeObject(forKey: "GridForPhotoFolders") }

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
            // The web engine would take a dropped file for itself and navigate to it.
            if let page = content(htmlDoc, WebContentView.self), wait({ everyView(htmlDoc).contains { $0 is InertWebView } }) {
                _ = page
                check("drop: the web view takes no drags, so a drop over a page goes to the window",
                      main { otherTakers(htmlDoc).isEmpty }, "registered: \(main { otherTakers(htmlDoc) })")
                let onPage = file("drop-on-page.txt", "dropped on a page\n")
                let drag = main { TestDrag([onPage], over: htmlDoc.window) }
                let refused = main { () -> Bool in
                    guard let web = everyView(htmlDoc).first(where: { $0 is InertWebView }) else { return false }
                    return web.draggingEntered(drag) == [] && !web.performDragOperation(drag)
                }
                check("drop: handed one all the same, the web view refuses it", refused)
                check("drop: a file dropped over a page opens beside it, and the page stays",
                      main { htmlDoc.testDropTarget?.performDragOperation(drag) == true } && shown(onPage).count == 1
                          && content(shown(onPage)[0], TextRowsView.self) != nil && main { htmlDoc.testContent is WebContentView })
                shown(onPage).forEach(shut)
            } else {
                check("drop: a page to drop on", false)
            }
            shut(htmlDoc)
            UserDefaults.standard.removeObject(forKey: "WebRendering")

            ProcessInfo.processInfo.endActivity(awake)
            main {
                RecentPlaces.clear()
                if let userFrame { UserDefaults.standard.set(userFrame, forKey: "NSWindow Frame Document") } else { UserDefaults.standard.removeObject(forKey: "NSWindow Frame Document") }
            }
            main { FolderModel.sort = usersSort; DirectoryScanner.showsHidden = usersHidden }
            print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }
    }
}

/// A drag as a view is told of one: file addresses on a pasteboard, held over a window. The
/// pasteboard is a private one, so whatever the user is dragging or has copied is left alone.
final class TestDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingDestinationWindow: NSWindow?
    let draggingSourceOperationMask: NSDragOperation = [.copy, .generic]
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(_ urls: [URL], text: String? = nil, over window: NSWindow?) {
        draggingDestinationWindow = window
        super.init()
        draggingPasteboard.clearContents()
        if !urls.isEmpty { draggingPasteboard.writeObjects(urls as [NSURL]) }
        if let text { draggingPasteboard.setString(text, forType: .string) }
    }

    deinit { draggingPasteboard.releaseGlobally() }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
