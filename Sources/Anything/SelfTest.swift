import AppKit
import AVFoundation
import ImageIO
import IOSurface
import Shared

/// `Anything --selftest` exercises the real app-to-renderer pipeline, with both
/// processes inside their real sandboxes, and exits non-zero on any failure.
enum SelfTest {
    static func run() {
        Thread.detachNewThread {
            var failures = 0
            func check(_ name: String, _ ok: Bool, _ detail: String = "") {
                print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  [\(detail)]")")
                if !ok { failures += 1 }
            }
            func wait<T>(_ name: String, seconds: Double = 20, _ body: (@escaping (T) -> Void) -> Void) -> T? {
                let done = DispatchSemaphore(value: 0)
                var result: T?
                body { value in
                    result = value
                    done.signal()
                }
                if done.wait(timeout: .now() + seconds) == .timedOut { check(name, false, "no reply from renderer") }
                return result
            }
            let proxy = DispatchQueue.main.sync { Renderer.shared.proxy }

            // 1. Both sandboxes hold.
            let app = SandboxProbe.run()
            check("app: home folder blocked", app["readHome"] == false)
            check("app: disk writes blocked", app["writeDisk"] == false)
            // The app may use the network (WebKit requires it, and updates will); the renderer may not.
            print("INFO  app: network \(app["network"] == true ? "allowed" : "blocked")")
            let probe: [String: Bool]? = wait("probe") { proxy.probeSandbox(reply: $0) }
            check("renderer: network blocked", probe?["network"] == false)
            check("renderer: home folder blocked", probe?["readHome"] == false)
            check("renderer: disk writes blocked", probe?["writeDisk"] == false)
            check("renderer: cannot return to any place by a bookmark", probe?["bookmarks"] == false)

            // What the app can reach, exactly. It is signed with four entitlements: the sandbox,
            // reading what the user chooses, bookmarks that lead back to those places and nowhere
            // else, and outgoing connections. The kernel is asked what this process really holds.
            let held = ["com.apple.security.app-sandbox", "com.apple.security.files.user-selected.read-only",
                        "com.apple.security.files.bookmarks.app-scope", "com.apple.security.network.client"]
            check("app: sandboxed; may read what you choose, return to it by a bookmark, and connect out",
                  held.allSatisfy { SandboxProbe.entitlement($0) as? Bool == true } && app["bookmarks"] == true)
            let withheld = ["files.user-selected.read-write", "files.user-selected.executable", "files.bookmarks.document-scope", "files.all",
                            "files.downloads.read-only", "files.downloads.read-write", "files.pictures.read-only", "files.pictures.read-write",
                            "files.music.read-only", "files.music.read-write", "files.movies.read-only", "files.movies.read-write",
                            "assets.pictures.read-only", "assets.pictures.read-write", "assets.music.read-only", "assets.movies.read-only",
                            "temporary-exception.files.absolute-path.read-only", "temporary-exception.files.absolute-path.read-write",
                            "temporary-exception.files.home-relative-path.read-only", "temporary-exception.files.home-relative-path.read-write",
                            "network.server", "personal-information.photos-library", "automation.apple-events", "inherit"]
            let extra = withheld.filter { SandboxProbe.entitlement("com.apple.security." + $0) != nil }
            check("app: holds no other way to a file: nothing to write with, no folder of its own choosing", extra.isEmpty, extra.joined(separator: ", "))
            // A bookmark made in the sandbox comes back as access that is started and stopped; with
            // none in use, the home folder is as far away as it was above.
            let marked = FileManager.default.temporaryDirectory.appendingPathComponent("selftest-place")
            try? FileManager.default.createDirectory(at: marked, withIntermediateDirectories: true)
            var stale = false
            let bookmark = try? marked.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil)
            let returned = bookmark.flatMap { try? URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) }
            let started = returned?.startAccessingSecurityScopedResource() ?? false
            if started { returned?.stopAccessingSecurityScopedResource() }
            check("app: a read-only bookmark is made and resolved inside the sandbox", started && returned?.path == marked.path && !stale,
                  "made=\(bookmark != nil) resolved=\(returned?.path ?? "no") started=\(started)")
            check("app: with no bookmark in use, the home folder is still blocked", SandboxProbe.run()["readHome"] == false)

            // 2. A large text file, end to end.
            let tmp = FileManager.default.temporaryDirectory
            let textURL = tmp.appendingPathComponent("selftest.log")
            var text = ""
            for i in 0..<400_000 { text += "entry \(i) the quick brown fox\n" }
            try? text.write(to: textURL, atomically: true, encoding: .utf8)
            if let handle = try? FileHandle(forReadingFrom: textURL) {
                let started = Date()
                let opened: (Int, Data?)? = wait("open text") { reply in
                    proxy.open(handle, name: "selftest.log") { id, data, _ in reply((id, data)) }
                }
                let openMS = Date().timeIntervalSince(started) * 1000
                let id = opened?.0 ?? 0
                let info = opened?.1.flatMap { try? JSONDecoder().decode(DocInfo.self, from: $0) }
                check("text: opened and identified", id != 0 && info?.kind == "text", String(format: "%.1f ms", openMS))
                var rows = 0, finished = false
                while !finished {
                    guard let s: (Int, Bool) = wait("status", { reply in
                        proxy.textStatus(id) { r, _, _, d in reply((r, d)) }
                    }) else { break }
                    (rows, finished) = s
                    if !finished { usleep(5000) }
                }
                check("text: indexed 400,000 rows", rows == 400_000,
                      String(format: "%.0f ms for %@", Date().timeIntervalSince(started) * 1000, byteString(info?.size ?? 0)))
                let tail: [String]? = wait("rows") { reply in
                    proxy.textRows(id, start: 399_999, count: 4) { r, _, _ in reply(r) }
                }
                check("text: random access to last row", tail == ["entry 399999 the quick brown fox"])
                let match: (Int64, Int, Int)? = wait("find") { reply in
                    proxy.find(id, needle: Data("ENTRY 314159 ".utf8), from: 0, backwards: false, raw: false) { o, r, c, _ in reply((o, r, c)) }
                }
                check("text: find", match?.1 == 314_159 && match?.2 == 0)
                let head: Data? = wait("bytes") { reply in proxy.bytes(id, offset: 0, count: 7) { reply($0 ?? Data()) } }
                check("hex: byte range", head == Data("entry 0".utf8))
                proxy.close(id)
            } else {
                check("text: create fixture", false)
            }

            // 3. An image decodes in the renderer and comes back as raw pixels.
            let pngURL = tmp.appendingPathComponent("selftest.png")
            if let ctx = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
               let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, "public.png" as CFString, 1, nil) {
                ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
                CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
                CGImageDestinationFinalize(dest)
            }
            if let handle = try? FileHandle(forReadingFrom: pngURL) {
                let opened: (Int, Data?)? = wait("open image") { reply in
                    proxy.open(handle, name: "selftest.png") { id, data, _ in reply((id, data)) }
                }
                let id = opened?.0 ?? 0
                let info = opened?.1.flatMap { try? JSONDecoder().decode(DocInfo.self, from: $0) }
                check("image: identified", info?.kind == "image" && info?.pixelWidth == 640)
                let bitmap: (Data, Int, Int, Int)? = wait("image") { reply in
                    proxy.image(id, maxPixel: 320) { d, w, h, b in reply((d ?? Data(), w, h, b)) }
                }
                let image = bitmap.flatMap { makeImage($0.0, $0.1, $0.2, $0.3) }
                check("image: decoded to 320 × 240 pixels", image?.width == 320 && image?.height == 240)
                check("image: pixels are correct", bitmap.map { [UInt8]($0.0.prefix(4)) == [0, 255, 0, 255] } ?? false)
                proxy.close(id)
            } else {
                check("image: create fixture", false)
            }

            // 4. Thumbnails: stateless, decoded in renderers of their own, returned as surfaces.
            let pool = Renderer.shared
            func main(_ body: @escaping () -> Void) { DispatchQueue.main.async(execute: body) }
            typealias Thumb = (status: Int, surface: IOSurface?, width: Int, height: Int)
            func thumbnail(_ url: URL, _ maxPixel: Int, embeddedOnly: Bool = false) -> Thumb? {
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                return wait("thumbnail") { reply in
                    main { pool.proxy.thumbnail(handle, maxPixel: maxPixel, embeddedOnly: embeddedOnly) { reply(($0, $1, $2, $3)) } }
                }
            }
            func firstPixel(_ surface: IOSurface) -> [UInt8] {
                surface.lock(options: .readOnly, seed: nil)
                defer { surface.unlock(options: .readOnly, seed: nil) }
                return [UInt8](UnsafeRawBufferPointer(start: surface.baseAddress, count: 4))
            }
            let workers = DispatchQueue.main.sync { pool.thumbnailWorkerCount }
            check("thumbnails: three workers", workers == 3)
            for worker in 0..<workers {
                let probe: [String: Bool]?? = wait("thumbnail probe") { reply in main { pool.probeThumbnailWorker(worker, reply: reply) } }
                let p = probe ?? nil
                check("thumbnail worker \(worker + 1): sandboxed",
                      p?["network"] == false && p?["readHome"] == false && p?["writeDisk"] == false && p?["bookmarks"] == false)
            }

            // The renderer has no entitlement beyond its sandbox, and still has to be able to make a
            // surface and hand it over. Everything about showing thumbnails rests on this.
            let made = thumbnail(pngURL, 320)
            let surface = validSurface(made?.surface, maxEdge: 320)
            check("thumbnail: a surface made in the sandbox arrives", made?.status == ThumbStatus.decoded.rawValue && surface != nil,
                  "status \(made?.status ?? -1)")
            check("thumbnail: 320 × 240 of 640 × 480", surface?.width == 320 && surface?.height == 240 && made?.width == 640 && made?.height == 480)
            check("thumbnail: pixels are correct", surface.map(firstPixel) == [0, 255, 0, 255])
            check("thumbnail: a PNG carries no preview", thumbnail(pngURL, 320, embeddedOnly: true).map { $0.status == ThumbStatus.noEmbedded.rawValue && $0.surface == nil } ?? false)

            // HEIC goes through the system's video decoder, which is the part of ImageIO most likely
            // to want something a sealed process cannot have.
            let heicURL = tmp.appendingPathComponent("selftest.heic")
            if let ctx = CGContext(data: nil, width: 2000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
               let dest = CGImageDestinationCreateWithURL(heicURL as CFURL, "public.heic" as CFString, 1, nil) {
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 2000, height: 1000))
                CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationEmbedThumbnail: true] as CFDictionary)
                CGImageDestinationFinalize(dest)
            }
            func isBlue(_ p: [UInt8]) -> Bool { p.count == 4 && p[0] > 240 && p[1] < 16 && p[2] < 16 }
            let heic = thumbnail(heicURL, 320), carried = thumbnail(heicURL, 320, embeddedOnly: true)
            check("thumbnail: HEIC decodes in the sandbox",
                  heic?.status == ThumbStatus.decoded.rawValue && validSurface(heic?.surface, maxEdge: 320).map { $0.width == 320 && isBlue(firstPixel($0)) } == true,
                  "status \(heic?.status ?? -1)")
            check("thumbnail: the preview a HEIC carries is found without decoding the picture",
                  carried?.status == ThumbStatus.embedded.rawValue && validSurface(carried?.surface, maxEdge: 320).map { isBlue(firstPixel($0)) } == true
                      && carried?.width == 2000 && carried?.height == 1000,
                  "status \(carried?.status ?? -1)")

            // Camera RAW. Real files are too large, and not ours, to keep in the repository: put some
            // in the app's temporary folder under raw-samples and each is checked here, sealed in.
            let rawFolder = tmp.appendingPathComponent("raw-samples")
            let rawNames = ((try? FileManager.default.contentsOfDirectory(atPath: rawFolder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
            if rawNames.isEmpty { print("SKIP  raw: no camera files in \(rawFolder.path)") }
            for name in rawNames {
                let url = rawFolder.appendingPathComponent(name)
                let small = thumbnail(url, 320, embeddedOnly: true)
                let smallEdge = validSurface(small?.surface, maxEdge: 320).map { max($0.width, $0.height) } ?? 0
                check("raw \(name): the camera's preview is found from the bytes alone",
                      small?.status == ThumbStatus.embedded.rawValue && smallEdge >= 120 && (small?.width ?? 0) > 0 && (small?.height ?? 0) > 0, "status \(small?.status ?? -1), edge \(smallEdge)")
                // A thumbnail, however large it is asked for, is the stored preview and never the file developed.
                let large = thumbnail(url, 8192)
                let largeEdge = validSurface(large?.surface, maxEdge: 8192).map { max($0.width, $0.height) } ?? 0
                let stated = max(large?.width ?? 0, large?.height ?? 0)
                check("raw \(name): its largest stored preview is found", large?.status == ThumbStatus.decoded.rawValue && largeEdge > 600,
                      "status \(large?.status ?? -1), edge \(largeEdge) of \(stated)")
                // Developing is asked for by name, of one renderer, one file at a time.
                let developed: (IOSurface?, Int, Int)? = (try? FileHandle(forReadingFrom: url)).flatMap { handle in
                    wait("develop", seconds: 60) { reply in pool.develop(handle, maxPixel: 8192) { reply(($0, $1, $2)) } }
                }
                let developedEdge = (developed?.0).map { max($0.width, $0.height) } ?? 0
                // macOS has no reading of the Samsung NX1's sensor data: its preview is what there is.
                let cannot = name == "samsung.srw"
                check("raw \(name): developed in the sandbox at full size" + (cannot ? ", or not at all for a camera macOS cannot develop" : ""),
                      cannot ? developedEdge == 0 || developedEdge >= largeEdge : developedEdge > 600 && developedEdge * 100 >= stated * 97,
                      "edge \(developedEdge) of \(stated)")
            }

            let fakeURL = tmp.appendingPathComponent("selftest-text.jpg")
            try? Data("This is text, whatever its name says.\n".utf8).write(to: fakeURL)
            check("thumbnail: text named .jpg is not an image",
                  thumbnail(fakeURL, 320).map { $0.status == ThumbStatus.notAnImage.rawValue && $0.surface == nil } ?? false)

            // A thousand requests, each on a descriptor of its own, spread over the workers.
            let photoURL = tmp.appendingPathComponent("selftest-photo.jpg")
            if let ctx = CGContext(data: nil, width: 1024, height: 768, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
               let gradient = CGGradient(colorsSpace: nil, colors: [CGColor(srgbRed: 0.9, green: 0.5, blue: 0.1, alpha: 1),
                                                                     CGColor(srgbRed: 0.1, green: 0.3, blue: 0.8, alpha: 1)] as CFArray, locations: nil),
               let dest = CGImageDestinationCreateWithURL(photoURL as CFURL, "public.jpeg" as CFString, 1, nil) {
                ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 1024, y: 768), options: [])
                CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationEmbedThumbnail: true] as CFDictionary)
                CGImageDestinationFinalize(dest)
            }
            func openDescriptors() -> Int { (0..<getdtablesize()).filter { fcntl($0, F_GETFD) != -1 }.count }
            /// Sends `count` requests, twelve at a time, alternating the carried preview with a real decode.
            func storm(_ count: Int, worker: @escaping (Int) -> Int) -> (good: Int, seconds: Double) {
                let slots = DispatchSemaphore(value: 12), all = DispatchGroup(), tally = NSLock()
                var good = 0
                let began = Date()
                for i in 0..<count {
                    slots.wait()
                    guard let handle = try? FileHandle(forReadingFrom: photoURL) else {
                        slots.signal()
                        continue
                    }
                    all.enter()
                    let embedded = i % 2 == 0
                    main {
                        pool.thumbnail(worker: worker(i), file: handle, maxPixel: 160, embeddedOnly: embedded) { status, surface, width, height in
                            let expected = embedded ? ThumbStatus.embedded : ThumbStatus.decoded
                            let ok = status == expected.rawValue && width == 1024 && height == 768
                                && validSurface(surface, maxEdge: 160).map { $0.width == 160 && $0.height == 120 } == true
                            tally.lock()
                            if ok { good += 1 }
                            tally.unlock()
                            slots.signal()
                            all.leave()
                        }
                    }
                }
                let finished = all.wait(timeout: .now() + 60) == .success
                tally.lock()
                defer { tally.unlock() }
                return (finished ? good : -1, Date().timeIntervalSince(began))
            }
            let descriptorsBefore = openDescriptors()
            let spread = storm(1000) { $0 % workers }
            check("thumbnails: 1,000 requests all answered", spread.good == 1000,
                  String(format: "%d good in %.0f ms, %.0f a second", spread.good, spread.seconds * 1000, 1000 / spread.seconds))
            // Then more to one worker than it may hold descriptors open (2,560, measured inside
            // one), so that a descriptor leaked per request would run it out.
            let single = storm(3000) { _ in 1 }
            check("thumbnails: no descriptor is leaked in a worker", single.good == 3000,
                  String(format: "%d of 3,000 good from one worker in %.0f ms, %.0f a second", single.good, single.seconds * 1000, 3000 / single.seconds))
            let descriptorsAfter = openDescriptors()
            check("thumbnails: no descriptor is leaked in the app", descriptorsAfter - descriptorsBefore < 50,
                  "\(descriptorsBefore) open before, \(descriptorsAfter) after")
            let documents: Int? = wait("open count") { reply in main { pool.proxy.openCount(reply: reply) } }
            let leftovers: Int? = wait("thumbnail open count") { reply in main { pool.thumbnailWorkerOpenCount(reply: reply) } }
            check("thumbnails: nothing left open in either pool", documents == 0 && leftovers == 0,
                  "\(documents ?? -1) documents, \(leftovers ?? -1) in thumbnail workers")

            // What the app refuses to show, whatever a renderer sends.
            func newSurface(_ properties: [IOSurfacePropertyKey: Any]) -> IOSurface? { IOSurface(properties: properties) }
            let bgra: UInt32 = 0x4247_5241
            let plain = newSurface([.width: 64, .height: 64, .bytesPerElement: 4, .pixelFormat: bgra])
            check("surface: plain BGRA is accepted", plain != nil && validSurface(plain, maxEdge: 64) != nil)
            check("surface: larger than asked is refused", validSurface(plain, maxEdge: 63) == nil)
            let grey = newSurface([.width: 64, .height: 64, .bytesPerElement: 1, .pixelFormat: 0x4C30_3038 as UInt32])
            check("surface: another pixel format is refused", grey != nil && validSurface(grey, maxEdge: 64) == nil)
            let planar = newSurface([.width: 64, .height: 64, .bytesPerElement: 4, .pixelFormat: bgra, .planeInfo: [[
                IOSurfacePropertyKey.planeWidth: 64, .planeHeight: 64, .planeBytesPerElement: 4, .planeBytesPerRow: 256, .planeSize: 16384,
            ]]])
            check("surface: planes are refused", planar != nil && validSurface(planar, maxEdge: 64) == nil)
            check("surface: none is refused", validSurface(nil, maxEdge: 64) == nil)
            // The kernel will not make a surface with no pixels or with too little memory for its
            // rows, so those two are put to the same check as numbers.
            func shape(_ width: Int, _ height: Int, _ bytesPerRow: Int, _ allocation: Int) -> Bool {
                surfaceShapeIsValid(format: bgra, bytesPerElement: 4, planes: 0, width: width, height: height,
                                    bytesPerRow: bytesPerRow, allocation: allocation, maxEdge: 64)
            }
            check("surface: zero size is refused", shape(64, 64, 256, 16384) && !shape(0, 64, 256, 16384) && !shape(64, 0, 256, 16384))
            check("surface: short memory is refused", !shape(64, 64, 256, 16383) && !shape(64, 64, 252, 16384))

            // A thumbnail worker dies. The next request must still be served, without waiting for
            // it, and no window may be told its renderer was reset.
            let events = NSLock()
            var deadWorker: Int?, healthAtDeath: [Bool] = [], documentReset = false
            let center = NotificationCenter.default
            let watchers = [
                center.addObserver(forName: Renderer.thumbnailerDidReset, object: nil, queue: nil) { note in
                    // Posted on the main thread, where the pool may be asked.
                    let health = (0..<workers).map(pool.thumbnailWorkerIsHealthy)
                    events.lock()
                    deadWorker = note.userInfo?["worker"] as? Int
                    healthAtDeath = health
                    events.unlock()
                },
                center.addObserver(forName: Renderer.didReset, object: nil, queue: nil) { _ in
                    events.lock()
                    documentReset = true
                    events.unlock()
                },
            ]
            let killed = Date()
            func sinceKilled() -> String { String(format: "%.0f ms after the crash", Date().timeIntervalSince(killed) * 1000) }
            main { pool.crashThumbnailWorker(0) }
            var noticed: Int?
            while noticed == nil, Date().timeIntervalSince(killed) < 10 {
                usleep(2000)
                events.lock()
                noticed = deadWorker
                events.unlock()
            }
            check("crash: the thumbnail loader is told which worker died", noticed == 0, sinceKilled())
            events.lock()
            check("crash: the dead worker is avoided and the others are not", healthAtDeath == [false, true, true])
            events.unlock()
            let after = thumbnail(pngURL, 320)
            check("crash: the next thumbnail arrives without waiting for it",
                  after?.status == ThumbStatus.decoded.rawValue && validSurface(after?.surface, maxEdge: 320) != nil
                      && Date().timeIntervalSince(killed) < 2, sinceKilled())
            // macOS may hold a dead helper back for ten seconds. Whenever it does answer, it must be put back to work.
            var back = false
            while !back, Date().timeIntervalSince(killed) < 20 {
                back = DispatchQueue.main.sync { pool.thumbnailWorkerIsHealthy(0) }
                if !back { usleep(20_000) }
            }
            check("crash: the dead worker is used again once it answers", back, sinceKilled())
            if let handle = try? FileHandle(forReadingFrom: pngURL) {
                let again: Int? = wait("thumbnail") { reply in
                    main { pool.thumbnail(worker: 0, file: handle, maxPixel: 320, embeddedOnly: false) { status, _, _, _ in reply(status) } }
                }
                check("crash: and makes thumbnails again", again == ThumbStatus.decoded.rawValue)
            }
            events.lock()
            check("crash: no document window was reset", !documentReset)
            events.unlock()
            watchers.forEach(center.removeObserver)

            print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }
    }

    /// Encodes a one-second silent H.264 clip of solid-colour frames, as a playback fixture.
    static func makeMovie(_ url: URL) -> Bool {
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240])
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<30 {
            var waited = 0
            while !input.isReadyForMoreMediaData, waited < 2000 {
                usleep(2000)
                waited += 1
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { return false }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(40 + i * 6), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        return done.wait(timeout: .now() + 10) == .success && writer.status == .completed
    }
}
