import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import Shared
import UniformTypeIdentifiers

/// Makes one small picture from one descriptor and keeps nothing afterwards: no document, no cache,
/// no open file. A folder of photos is thousands of files nobody chose to open, so this is narrower
/// than opening one: only the everyday picture formats and camera RAW are decoded, and the rarer
/// decoders (Photoshop, OpenEXR, JPEG 2000, icons) are never run on a file nobody asked for.
public enum Thumbnailer {
    public typealias Result = (status: ThumbStatus, surface: IOSurface?, width: Int, height: Int)

    /// One call serves grid tiles and screen-size frames for the viewer.
    static let pixelRange = 16...8192
    static let gate = DecodeGate(budget: 512 << 20)

    private static let types: Set<String> = [
        "public.jpeg", "public.heic", "public.heif", "public.png", "public.tiff", "com.compuserve.gif",
        "org.webmproject.webp", "public.webp", "public.avif",
    ]

    /// Whether a type ImageIO has identified from the bytes is one this path decodes.
    static func decodes(_ type: String) -> Bool {
        types.contains(type) || UTType(type)?.conforms(to: .rawImage) == true
    }

    /// Takes ownership of `fd`. With `embeddedOnly` the picture itself is never decoded: the reply is
    /// the preview the file carries, or `noEmbedded`. `queued` is told when the call starts and stops
    /// waiting for memory, so that a caller timing the decode does not count the wait against the file.
    public static func make(fd: Int32, maxPixel: Int, embeddedOnly: Bool, queued: (Bool) -> Void = { _ in }) -> Result {
        func ended(_ status: ThumbStatus, _ width: Int = 0, _ height: Int = 0) -> Result { (status, nil, width, height) }
        let file: MappedFile
        do {
            file = try MappedFile(fd: fd)
        } catch DocError.notRegularFile {
            return ended(.notAnImage)
        } catch {
            return ended(.failed)
        }
        // No file name crosses for a thumbnail, so the bytes alone decide.
        guard file.size > 0, Sniffer.sniff(file, name: "").kind == "image" else { return ended(.notAnImage) }
        let edge = min(max(maxPixel, pixelRange.lowerBound), pixelRange.upperBound)
        // The source reads straight from the mapping, so the mapping must outlive everything made
        // from it; the pool makes sure nothing ImageIO autoreleased is still holding on afterwards.
        return withExtendedLifetime(file) {
            autoreleasepool {
                guard let source = CGImageSourceCreateWithData(file.cfData, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let type = CGImageSourceGetType(source) as String?, decodes(type) else { return ended(.notAnImage) }
                // Only the first frame is ever looked at. Counting frames would walk the whole of an
                // animation or a burst for a number nobody shows.
                guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let w = properties[kCGImagePropertyPixelWidth] as? Int,
                      let h = properties[kCGImagePropertyPixelHeight] as? Int,
                      w > 0, h > 0, w <= 1_000_000, h <= 1_000_000 else { return ended(.failed) }
                let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
                let turned = orientation >= 5 && orientation <= 8
                let width = turned ? h : w, height = turned ? w : h
                var options: [CFString: Any] = [
                    kCGImageSourceThumbnailMaxPixelSize: edge,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    // Both must be said. Left out, ImageIO decodes the whole picture to make the
                    // preview it did not find, which is the cost this pass exists to avoid.
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                    kCGImageSourceCreateThumbnailFromImageAlways: false,
                ]
                if embeddedOnly {
                    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                        return ended(.noEmbedded, width, height)
                    }
                    return finish(.embedded, image, edge, width, height)
                }
                guard w * h <= Raster.maxPixels else { return ended(.tooLarge, width, height) }
                let cost = w * h * 4
                queued(true)
                gate.enter(cost)
                queued(false)
                defer { gate.leave(cost) }
                options[kCGImageSourceCreateThumbnailFromImageAlways] = true
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    return ended(.failed, width, height)
                }
                return finish(.decoded, image, edge, width, height)
            }
        }
    }

    private static func finish(_ status: ThumbStatus, _ image: CGImage, _ edge: Int, _ width: Int, _ height: Int) -> Result {
        // ImageIO was asked for at most `edge`; a decoder that answers with more is not believed.
        guard image.width <= edge, image.height <= edge, let surface = Raster.surface(image) else { return (.failed, nil, width, height) }
        return (status, surface, width, height)
    }
}

/// Bounds the memory full decodes hold at once. A decode waits until its pixels fit in the budget
/// beside those already running, in arrival order so that a large picture is not starved by a
/// stream of small ones. One larger than the whole budget runs alone rather than never.
public final class DecodeGate {
    private let budget: Int
    private let condition = NSCondition()
    private var running = 0
    private var held = 0
    private var arrived = 0
    private var admitted = 0

    public init(budget: Int) { self.budget = budget }

    public func enter(_ cost: Int) {
        condition.lock()
        let turn = arrived
        arrived += 1
        while turn != admitted || (running > 0 && held + cost > budget) { condition.wait() }
        admitted += 1
        running += 1
        held += cost
        // The next in line may fit beside this one.
        condition.broadcast()
        condition.unlock()
    }

    public func leave(_ cost: Int) {
        condition.lock()
        running -= 1
        held -= cost
        condition.broadcast()
        condition.unlock()
    }
}

/// Notices a decode that has run too long. A file can be built to keep a decoder busy for minutes;
/// the renderer answers for it and exits rather than leave a worker stuck on it.
public final class DecodeWatch {
    private let limit: TimeInterval
    private let onOverdue: () -> Void
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "decode.watch")
    private var running: [Int: (due: DispatchTime, expire: () -> Void)] = [:]
    private var nextToken = 0
    private var armed = false
    private var fired = false

    /// `onOverdue` runs once, the first time any decode passes `limit`, and never again.
    public init(limit: TimeInterval, onOverdue: @escaping () -> Void) {
        self.limit = limit
        self.onOverdue = onOverdue
    }

    /// `expire` runs if this decode is still going when the watch gives up on it.
    public func begin(_ expire: @escaping () -> Void = {}) -> Int {
        lock.lock()
        defer { lock.unlock() }
        nextToken += 1
        running[nextToken] = (.now() + limit, expire)
        arm()
        return nextToken
    }

    public func end(_ token: Int) {
        lock.lock()
        running[token] = nil
        lock.unlock()
    }

    /// One pending check at a time, set for the earliest decode still running. Called with the lock held.
    private func arm() {
        guard !armed, !fired, let due = running.values.map(\.due).min() else { return }
        armed = true
        queue.asyncAfter(deadline: due) { [weak self] in self?.check() }
    }

    private func check() {
        lock.lock()
        armed = false
        let now = DispatchTime.now()
        let overdue = running.values.filter { $0.due <= now }
        if overdue.isEmpty { arm() } else { fired = true }
        lock.unlock()
        guard !overdue.isEmpty else { return }
        overdue.forEach { $0.expire() }
        onOverdue()
    }
}
