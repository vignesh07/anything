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
    public static func make(fd: Int32, maxPixel: Int, embeddedOnly: Bool, develop: Bool = false, queued: (Bool) -> Void = { _ in }) -> Result {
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
                guard let source = ImageSource.make(file.cfData, options: [kCGImageSourceShouldCache: false]),
                      let type = CGImageSourceGetType(source) as String?, decodes(type) else { return ended(.notAnImage) }
                // Only the first frame is ever looked at. Counting frames would walk the whole of an
                // animation or a burst for a number nobody shows.
                let stated = ImageSource.pixelSize(source)
                let raw = ImageSource.isRAW(type)
                // macOS reads the preview out of RAW files from cameras it cannot develop, and for
                // those it states no size. The preview is still worth showing.
                guard stated != nil || raw else { return ended(.failed) }
                let turned = stated.map { $0.orientation >= 5 && $0.orientation <= 8 } ?? false
                let w = stated?.width ?? 0, h = stated?.height ?? 0
                let width = turned ? h : w, height = turned ? w : h
                if embeddedOnly {
                    if raw, let small = ImageSource.stub(file.cfData, noLargerThan: edge) {
                        return finish(.embedded, ImageSource.withoutBars(small, width: width, height: height), edge, width, height)
                    }
                    guard let image = ImageSource.carriedPreview(source, edge: edge) else {
                        return ended(.noEmbedded, width, height)
                    }
                    return finish(.embedded, ImageSource.withoutBars(image, width: width, height: height), edge, width, height)
                }
                if raw {
                    // A thumbnail of a RAW file is the preview the camera stored, at whatever size
                    // it is, and never the sensor data developed. Developing takes about two
                    // gigabytes of memory a file, here several files at a time, for every file in
                    // a folder nobody has opened: a folder of RAW files once took 6.5 GB in half
                    // a minute this way and was still climbing. The file is developed when it is
                    // opened and the preview is too small for the window, one file, by request.
                    let preview = develop ? nil : ImageSource.carriedPreview(source, edge: edge)
                    if let preview { return finish(.decoded, preview, edge, width, height) }
                    // A RAW file with no preview at all has nothing else to show. One at a time.
                    let fits = stated != nil && w * h <= Raster.maxPixels
                    guard fits else { return ended(stated == nil ? .failed : .tooLarge, width, height) }
                    let cost = gate.whole
                    queued(true)
                    gate.enter(cost)
                    queued(false)
                    defer { gate.leave(cost) }
                    guard let image = ImageSource.developed(source, edge: edge) ?? preview else { return ended(.failed, width, height) }
                    return finish(.decoded, image, edge, width, height)
                }
                guard w * h <= Raster.maxPixels else { return ended(.tooLarge, width, height) }
                let cost = w * h * 4
                queued(true)
                gate.enter(cost)
                queued(false)
                defer { gate.leave(cost) }
                guard let image = ImageSource.developed(source, edge: edge) else { return ended(.failed, width, height) }
                return finish(.decoded, image, edge, width, height)
            }
        }
    }

    private static func finish(_ status: ThumbStatus, _ image: CGImage, _ edge: Int, _ width: Int, _ height: Int) -> Result {
        // ImageIO was asked for at most `edge`; a decoder that answers with more is not believed.
        guard image.width <= edge, image.height <= edge, let surface = Raster.surface(image) else { return (.failed, nil, width, height) }
        // A file that states no size, as RAW from a camera macOS cannot develop, is as large as
        // what can be shown of it.
        if width <= 0 || height <= 0 { return (status, surface, image.width, image.height) }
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

    /// A cost that fills the budget: whatever asks for it runs with nothing else beside it.
    public var whole: Int { budget }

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
