import AppKit
import AVFoundation
import ImageIO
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
            func wait<T>(_ name: String, _ body: (@escaping (T) -> Void) -> Void) -> T? {
                let done = DispatchSemaphore(value: 0)
                var result: T?
                body { value in
                    result = value
                    done.signal()
                }
                if done.wait(timeout: .now() + 20) == .timedOut { check(name, false, "no reply from renderer") }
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
