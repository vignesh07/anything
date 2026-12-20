import AppKit
import IOSurface
import Shared

/// The app's handle on the sandboxed renderers. Main thread only.
///
/// There is a small pool of identical renderer processes, and each open file
/// lives in one of them. A file that crashes its renderer takes down only the
/// windows sharing that process, and those reload at once on a healthy one
/// rather than waiting out the several seconds macOS takes to restart a
/// crashed helper.
///
/// Views never see the pool. A document handle encodes which renderer holds it,
/// and `proxy` returns a router that sends each call to the right process.
final class Renderer {
    static let shared = Renderer()
    /// Posted when a renderer dies; `userInfo["pool"]` says which.
    static let didReset = Notification.Name("RendererDidReset")
    /// Posted when a thumbnail renderer dies; `userInfo["worker"]` says which. Windows never hear
    /// of it: a picture nobody opened must not be able to reset one that somebody did.
    static let thumbnailerDidReset = Notification.Name("ThumbnailerDidReset")
    /// Posted when a thumbnail renderer that died is answering again; `userInfo["worker"]` says which.
    static let thumbnailerDidReturn = Notification.Name("ThumbnailerDidReturn")
    private static let stride = 1_000_000_000

    fileprivate final class Member {
        let index: Int
        let service: String
        /// A thumbnail renderer holds no documents and answers only stateless requests.
        let thumbnails: Bool
        var connection: NSXPCConnection?
        var openDocuments = 0
        /// Thumbnail requests sent and not yet answered.
        var inFlight = 0
        /// Counts the process's deaths, so a late answer from one that died is not taken off its successor's count.
        var life = 0
        /// After a crash this renderer is avoided until macOS has had time to restart it.
        var avoidUntil = Date.distantPast

        init(index: Int, service: String, thumbnails: Bool = false) {
            self.index = index
            self.service = service
            self.thumbnails = thumbnails
        }
    }

    fileprivate let members = rendererServiceNames.enumerated().map { Member(index: $0.offset, service: $0.element) }
    fileprivate let thumbnailers = thumbnailServiceNames.enumerated().map { Member(index: $0.offset, service: $0.element, thumbnails: true) }

    /// Which renderer holds a document.
    static func pool(of handle: Int) -> Int { handle / stride }
    fileprivate static func handle(_ id: Int, in pool: Int) -> Int { id == 0 ? 0 : pool * stride + id }
    fileprivate static func id(of handle: Int) -> Int { handle % stride }

    fileprivate func connection(_ member: Member) -> NSXPCConnection {
        if let connection = member.connection { return connection }
        let c = NSXPCConnection(serviceName: member.service)
        c.remoteObjectInterface = NSXPCInterface(with: RendererXPC.self)
        c.interruptionHandler = { [weak self, weak member] in
            DispatchQueue.main.async {
                guard let member else { return }
                member.openDocuments = 0
                member.inFlight = 0
                member.life += 1
                if member.thumbnails {
                    member.avoidUntil = .distantFuture
                    self?.revive(member)
                    NotificationCenter.default.post(name: Renderer.thumbnailerDidReset, object: nil, userInfo: ["worker": member.index])
                } else {
                    member.avoidUntil = Date().addingTimeInterval(15)
                    NotificationCenter.default.post(name: Renderer.didReset, object: nil, userInfo: ["pool": member.index])
                }
            }
        }
        c.invalidationHandler = { [weak member] in
            DispatchQueue.main.async { member?.connection = nil }
        }
        c.resume()
        member.connection = c
        return c
    }

    /// The renderer a new file should go to: a healthy one holding the fewest files, so
    /// files spread across processes. If every renderer is recovering, the one due back first.
    fileprivate func memberForNewDocument() -> Member {
        let now = Date()
        let healthy = members.filter { $0.avoidUntil <= now }
        return healthy.min { ($0.openDocuments, $0.index) < ($1.openDocuments, $1.index) }
            ?? members.min { $0.avoidUntil < $1.avoidUntil }!
    }

    fileprivate func remote(_ member: Member, _ onError: @escaping () -> Void) -> RendererXPC {
        connection(member).remoteObjectProxyWithErrorHandler { _ in DispatchQueue.main.async(execute: onError) } as! RendererXPC
    }

    /// A renderer chosen for a document before its file has been opened, so that the file can be
    /// sent from whichever thread opens it, without coming back to the main thread first. While a
    /// window is being built the main thread is busy for tens of milliseconds; the renderer can
    /// be reading the file for all of them.
    final class Reservation {
        private let member: Member
        private let remote: RendererXPC
        private let lock = NSLock()
        private var settled = false

        fileprivate init(_ member: Member, _ remote: RendererXPC) {
            self.member = member
            self.remote = remote
        }

        private func settle() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if settled { return false }
            settled = true
            return true
        }

        /// From any thread. Does nothing if the reservation was already used or given up.
        func send(_ file: FileHandle, name: String, reply: @escaping (Int, Data?, String?) -> Void) {
            guard settle() else { return }
            let member = member
            remote.open(file, name: name) { id, info, error in
                if id == 0 { DispatchQueue.main.async { member.openDocuments = max(0, member.openDocuments - 1) } }
                reply(Renderer.handle(id, in: member.index), info, error)
            }
        }

        /// From the main thread: the file turned out not to be one to send.
        func cancel() {
            guard settle() else { return }
            member.openDocuments = max(0, member.openDocuments - 1)
        }
    }

    /// From the main thread. The document counts against its renderer from now, so that files
    /// opened together still spread out.
    func reserve(onError: @escaping () -> Void) -> Reservation {
        let member = memberForNewDocument()
        member.openDocuments += 1
        return Reservation(member, remote(member, onError))
    }

    /// Starts a renderer before there is anything to give it. The first file opened is then not
    /// kept waiting for the process to be launched.
    func warm() {
        (connection(memberForNewDocument()).remoteObjectProxyWithErrorHandler { _ in } as! RendererXPC).openCount { _ in }
    }

    /// Replies arrive on a background queue, and never arrive if the renderer dies.
    var proxy: RendererXPC { proxy(onError: {}) }

    func proxy(onError: @escaping () -> Void) -> RendererXPC { Router(self, onError) }

    // MARK: Searching files nobody opened

    /// Looks for text in one file, in one of the thumbnail renderers: the processes for files
    /// that are read without having been opened by anyone. Always answers, on any thread.
    func search(_ file: FileHandle, worker: Int, needle: String, limit: Int, reply: @escaping (FileMatches?) -> Void) {
        guard !thumbnailers.isEmpty else { return reply(nil) }
        let member = thumbnailers[abs(worker) % thumbnailers.count]
        let answered = NSLock()
        var done = false
        func answer(_ found: FileMatches?) {
            answered.lock()
            let first = !done
            done = true
            answered.unlock()
            if first { reply(found) }
        }
        let remote = connection(member).remoteObjectProxyWithErrorHandler { _ in answer(nil) } as! RendererXPC
        remote.searchFile(file, needle: needle, limit: limit) { data in
            answer(data.flatMap { try? JSONDecoder().decode(FileMatches.self, from: $0) })
        }
    }

    // MARK: Developing RAW

    /// Develops one RAW file, in the first thumbnail renderer and nowhere else: developing holds
    /// about two gigabytes for as long as it runs and for some seconds after, and one process
    /// doing it at a time is what keeps that from being multiplied. Always answers, on any thread.
    func develop(_ file: FileHandle, maxPixel: Int, reply: @escaping (IOSurface?, Int, Int) -> Void) {
        guard let member = thumbnailers.first else { return reply(nil, 0, 0) }
        let answered = NSLock()
        var done = false
        func answer(_ surface: IOSurface?, _ width: Int, _ height: Int) {
            answered.lock()
            let first = !done
            done = true
            answered.unlock()
            if first { reply(surface, width, height) }
        }
        let remote = connection(member).remoteObjectProxyWithErrorHandler { _ in answer(nil, 0, 0) } as! RendererXPC
        remote.develop(file, maxPixel: maxPixel) { status, surface, width, height in
            answer(status == ThumbStatus.decoded.rawValue ? validSurface(surface, maxEdge: maxPixel) : nil, width, height)
        }
    }

    // MARK: Thumbnails

    var thumbnailWorkerCount: Int { thumbnailers.count }

    /// False from the moment a worker dies, or says it is about to, until it has answered again.
    func thumbnailWorkerIsHealthy(_ worker: Int) -> Bool {
        thumbnailers.indices.contains(worker) && thumbnailers[worker].avoidUntil <= Date()
    }

    /// A worker that answers `timedOut` exits a moment later. It is as good as dead from that answer
    /// on, and comes back the way a dead one does: its exit is noticed, and it is asked a question.
    /// One that says it is going and then stays is given nothing more, which is no loss.
    func thumbnailWorkerIsLeaving(_ worker: Int) {
        guard thumbnailers.indices.contains(worker) else { return }
        thumbnailers[worker].avoidUntil = .distantFuture
    }

    /// A dead thumbnail worker is asked a question at once, which is also what makes macOS start
    /// it again, and is given work again when it answers. Measured, that is usually within 0.1 s,
    /// but macOS holds a helper back for up to ten seconds when its deaths or its start and its
    /// death come close together, by rules that differ with how it died, and a deliberate exit
    /// fares no better than a crash. A request sent in that time would wait it out; asking first
    /// is exact where a guess would not be.
    private func revive(_ member: Member) {
        let life = member.life
        let remote = connection(member).remoteObjectProxyWithErrorHandler { [weak self] _ in
            // Dead again before it answered, and the interruption handler has already asked again;
            // or it could not be started at all, which is worth asking about again later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if member.life == life, member.avoidUntil == .distantFuture { self?.revive(member) }
            }
        } as! RendererXPC
        remote.openCount { _ in
            DispatchQueue.main.async {
                guard member.life == life else { return }
                member.avoidUntil = .distantPast
                NotificationCenter.default.post(name: Renderer.thumbnailerDidReturn, object: nil, userInfo: ["worker": member.index])
            }
        }
    }

    /// Asks one named worker, so the caller knows which requests were with it if it dies. The reply
    /// arrives on a background queue. If the worker dies there is no reply: `thumbnailerDidReset` is
    /// posted instead, because what was in flight then is suspect rather than failed.
    func thumbnail(worker: Int, file: FileHandle, maxPixel: Int, embeddedOnly: Bool,
                   reply: @escaping (Int, IOSurface?, Int, Int) -> Void) {
        guard thumbnailers.indices.contains(worker) else { return reply(ThumbStatus.failed.rawValue, nil, 0, 0) }
        thumbnail(thumbnailers[worker], file, maxPixel, embeddedOnly, onError: {}, reply: reply)
    }

    fileprivate func thumbnail(_ member: Member, _ file: FileHandle, _ maxPixel: Int, _ embeddedOnly: Bool,
                               onError: @escaping () -> Void, reply: @escaping (Int, IOSurface?, Int, Int) -> Void) {
        let life = member.life
        member.inFlight += 1
        let settle = { DispatchQueue.main.async { if member.life == life { member.inFlight = max(0, member.inFlight - 1) } } }
        let remote = connection(member).remoteObjectProxyWithErrorHandler { error in
            settle()
            // A death is reported once, by the interruption handler. Anything else (the service
            // could not be started, or dropped the request) is this one request failing.
            let died = (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == NSXPCConnectionInterrupted
            if !died { reply(ThumbStatus.failed.rawValue, nil, 0, 0) }
            DispatchQueue.main.async(execute: onError)
        } as! RendererXPC
        remote.thumbnail(file, maxPixel: maxPixel, embeddedOnly: embeddedOnly) { status, surface, width, height in
            settle()
            reply(status, surface, width, height)
        }
    }

    /// Documents held open across the given renderers, counting only those that have been started.
    fileprivate func openCount(_ members: [Member], reply: @escaping (Int) -> Void) {
        let running = members.filter { $0.connection != nil }
        guard !running.isEmpty else { return reply(0) }
        let lock = NSLock()
        var total = 0, waiting = running.count
        for member in running {
            // A renderer that dies instead of answering holds nothing.
            let counted: (Int) -> Void = { n in
                lock.lock()
                total += n
                waiting -= 1
                let done = waiting == 0
                let sum = total
                lock.unlock()
                if done { reply(sum) }
            }
            (connection(member).remoteObjectProxyWithErrorHandler { _ in counted(0) } as! RendererXPC).openCount(reply: counted)
        }
    }

    // Test support
    /// Kills one thumbnail worker the way a bad picture would.
    func crashThumbnailWorker(_ worker: Int) {
        (connection(thumbnailers[worker]).remoteObjectProxy as? RendererXPC)?.crash()
    }

    /// Thumbnails are stateless, so this is zero unless something leaked.
    func thumbnailWorkerOpenCount(reply: @escaping (Int) -> Void) {
        openCount(thumbnailers, reply: reply)
    }

    /// Calls back on the main queue with nil if the worker cannot answer.
    func probeThumbnailWorker(_ worker: Int = 0, reply: @escaping ([String: Bool]?) -> Void) {
        remote(thumbnailers[worker]) { reply(nil) }.probeSandbox { result in DispatchQueue.main.async { reply(result) } }
    }
}

/// Forwards each call to the renderer that holds the document it names.
private final class Router: NSObject, RendererXPC {
    private let pool: Renderer
    private let onError: () -> Void

    init(_ pool: Renderer, _ onError: @escaping () -> Void) {
        self.pool = pool
        self.onError = onError
    }

    private func target(_ handle: Int) -> (RendererXPC, Int) {
        let member = pool.members[min(max(Renderer.pool(of: handle), 0), pool.members.count - 1)]
        return (pool.remote(member, onError), Renderer.id(of: handle))
    }

    func open(_ file: FileHandle, name: String, reply: @escaping (Int, Data?, String?) -> Void) {
        let member = pool.memberForNewDocument()
        // Counted from the moment it is sent, so files opened together still spread out.
        member.openDocuments += 1
        pool.remote(member, onError).open(file, name: name) { id, info, error in
            if id == 0 { DispatchQueue.main.async { member.openDocuments = max(0, member.openDocuments - 1) } }
            reply(Renderer.handle(id, in: member.index), info, error)
        }
    }

    func openMember(_ doc: Int, name: String, reply: @escaping (Int, Data?, String?) -> Void) {
        // A file inside an archive lives in the same renderer as the archive.
        let member = pool.members[min(max(Renderer.pool(of: doc), 0), pool.members.count - 1)]
        pool.remote(member, onError).openMember(Renderer.id(of: doc), name: name) { id, info, error in
            if id != 0 { DispatchQueue.main.async { member.openDocuments += 1 } }
            reply(Renderer.handle(id, in: member.index), info, error)
        }
    }

    func close(_ doc: Int) {
        let member = pool.members[min(max(Renderer.pool(of: doc), 0), pool.members.count - 1)]
        member.openDocuments = max(0, member.openDocuments - 1)
        // A renderer that was never started, or has died, has nothing to close.
        guard member.connection != nil else { return }
        pool.remote(member, onError).close(Renderer.id(of: doc))
    }

    func develop(_ file: FileHandle, maxPixel: Int, reply: @escaping (Int, IOSurface?, Int, Int) -> Void) {
        pool.develop(file, maxPixel: maxPixel) { surface, width, height in
            reply(surface == nil ? ThumbStatus.failed.rawValue : ThumbStatus.decoded.rawValue, surface, width, height)
        }
    }

    func searchFile(_ file: FileHandle, needle: String, limit: Int, reply: @escaping (Data?) -> Void) {
        pool.search(file, worker: 0, needle: needle, limit: limit) { found in reply(found.flatMap { try? JSONEncoder().encode($0) }) }
    }

    func probeSandbox(reply: @escaping ([String: Bool]) -> Void) {
        pool.remote(pool.members[0], onError).probeSandbox(reply: reply)
    }

    func openCount(reply: @escaping (Int) -> Void) {
        pool.openCount(pool.members, reply: reply)
    }

    func thumbnail(_ file: FileHandle, maxPixel: Int, embeddedOnly: Bool, reply: @escaping (Int, IOSurface?, Int, Int) -> Void) {
        // The least busy healthy worker. With none there is nobody safe to ask, and no thumbnail
        // is worth sending to a document's renderer.
        let now = Date()
        guard let member = pool.thumbnailers.filter({ $0.avoidUntil <= now })
            .min(by: { ($0.inFlight, $0.index) < ($1.inFlight, $1.index) }) else {
            return reply(ThumbStatus.failed.rawValue, nil, 0, 0)
        }
        pool.thumbnail(member, file, maxPixel, embeddedOnly, onError: onError, reply: reply)
    }

    /// Tests kill a named thumbnail worker with `crashThumbnailWorker`; nothing may kill a document's renderer.
    func crash() {}

    func bytes(_ doc: Int, offset: Int64, count: Int, reply: @escaping (Data?) -> Void) {
        let (remote, id) = target(doc)
        remote.bytes(id, offset: offset, count: count, reply: reply)
    }

    func textStatus(_ doc: Int, reply: @escaping (Int, Int, Int64, Bool) -> Void) {
        let (remote, id) = target(doc)
        remote.textStatus(id, reply: reply)
    }

    func textRows(_ doc: Int, start: Int, count: Int, reply: @escaping ([String], [Int], Data) -> Void) {
        let (remote, id) = target(doc)
        remote.textRows(id, start: start, count: count, reply: reply)
    }

    func find(_ doc: Int, needle: Data, from: Int64, backwards: Bool, raw: Bool, reply: @escaping (Int64, Int, Int, Int) -> Void) {
        let (remote, id) = target(doc)
        remote.find(id, needle: needle, from: from, backwards: backwards, raw: raw, reply: reply)
    }

    func image(_ doc: Int, maxPixel: Int, reply: @escaping (Data?, Int, Int, Int) -> Void) {
        let (remote, id) = target(doc)
        remote.image(id, maxPixel: maxPixel, reply: reply)
    }

    func photoInfo(_ doc: Int, reply: @escaping (Data?) -> Void) {
        let (remote, id) = target(doc)
        remote.photoInfo(id, reply: reply)
    }

    func pdfPage(_ doc: Int, page: Int, pixelWidth: Int, reply: @escaping (Data?, Int, Int, Int) -> Void) {
        let (remote, id) = target(doc)
        remote.pdfPage(id, page: page, pixelWidth: pixelWidth, reply: reply)
    }

    func pdfText(_ doc: Int, page: Int, reply: @escaping (String?, Data?) -> Void) {
        let (remote, id) = target(doc)
        remote.pdfText(id, page: page, reply: reply)
    }

    func pdfFind(_ doc: Int, query: String, page: Int, index: Int, backwards: Bool, reply: @escaping (Int, Int, Int) -> Void) {
        let (remote, id) = target(doc)
        remote.pdfFind(id, query: query, page: page, index: index, backwards: backwards, reply: reply)
    }

    func archive(_ doc: Int, reply: @escaping (Data?) -> Void) {
        let (remote, id) = target(doc)
        remote.archive(id, reply: reply)
    }

    func tableInfo(_ doc: Int, reply: @escaping (Data?) -> Void) {
        let (remote, id) = target(doc)
        remote.tableInfo(id, reply: reply)
    }

    func tableRows(_ doc: Int, sheet: Int, start: Int, count: Int, reply: @escaping (Data?) -> Void) {
        let (remote, id) = target(doc)
        remote.tableRows(id, sheet: sheet, start: start, count: count, reply: reply)
    }

    func tableFind(_ doc: Int, sheet: Int, query: String, row: Int, column: Int, backwards: Bool, reply: @escaping (Int, Int) -> Void) {
        let (remote, id) = target(doc)
        remote.tableFind(id, sheet: sheet, query: query, row: row, column: column, backwards: backwards, reply: reply)
    }

    func jsonNodes(_ doc: Int, parent: Int, skip: Int, count: Int, reply: @escaping (Int, Data?) -> Void) {
        let (remote, id) = target(doc)
        remote.jsonNodes(id, parent: parent, skip: skip, count: count, reply: reply)
    }

    func mediaOpen(_ doc: Int, reply: @escaping (Bool, Double, Int, Int, Int) -> Void) {
        let (remote, id) = target(doc)
        remote.mediaOpen(id, reply: reply)
    }

    func mediaControl(_ doc: Int, play: Bool, seek: Double, reply: @escaping () -> Void) {
        let (remote, id) = target(doc)
        remote.mediaControl(id, play: play, seek: seek, reply: reply)
    }

    func mediaFrame(_ doc: Int, reply: @escaping (IOSurface?, Double, Bool, Bool) -> Void) {
        let (remote, id) = target(doc)
        remote.mediaFrame(id, reply: reply)
    }

    func richText(_ doc: Int, reply: @escaping (Data?) -> Void) {
        let (remote, id) = target(doc)
        remote.richText(id, reply: reply)
    }

    func media(_ doc: Int, path: String, maxPixel: Int, reply: @escaping (Data?, Int, Int, Int) -> Void) {
        let (remote, id) = target(doc)
        remote.media(id, path: path, maxPixel: maxPixel, reply: reply)
    }
}

/// Whether files may be drawn by the web engine. Everything else in the app
/// uses the strict sandbox; HTML and SVG can only be rendered by WebKit, which
/// is a weaker guarantee, so the user decides.
enum WebRendering: String {
    case ask, always, never

    static var current: WebRendering {
        get { WebRendering(rawValue: UserDefaults.standard.string(forKey: "WebRendering") ?? "") ?? .ask }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "WebRendering") }
    }
}

/// Where copies go. The interaction test swaps in a private pasteboard so it never touches the user's.
var clipboard = NSPasteboard.general

protocol Findable: AnyObject {
    func find(_ query: String, backwards: Bool)
}

func byteString(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

private let groupingFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f
}()

func grouped(_ n: Int) -> String {
    groupingFormatter.string(from: NSNumber(value: n)) ?? "\(n)"
}

/// Wraps raw pixels from the renderer. This is the trust boundary for images:
/// the dimensions are checked against the buffer and nothing is decoded here.
func makeImage(_ data: Data, _ w: Int, _ h: Int, _ bytesPerRow: Int) -> CGImage? {
    guard w > 0, h > 0, w <= 32768, h <= 32768, bytesPerRow >= w * 4, data.count >= bytesPerRow * h,
          let provider = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(
        width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

/// The trust boundary for surfaces, as `makeImage` is for raw pixels. A surface is shown only if it
/// is one plane of BGRA, no larger than asked for, with memory that covers every row. Nothing in it
/// is decoded here.
func validSurface(_ surface: IOSurface?, maxEdge: Int) -> IOSurface? {
    guard let surface, surfaceShapeIsValid(
        format: surface.pixelFormat, bytesPerElement: surface.bytesPerElement, planes: surface.planeCount,
        width: surface.width, height: surface.height, bytesPerRow: surface.bytesPerRow,
        allocation: surface.allocationSize, maxEdge: maxEdge) else { return nil }
    return surface
}

/// The arithmetic of `validSurface`, apart from the surface so that shapes the kernel refuses to
/// create can still be put to it.
func surfaceShapeIsValid(format: UInt32, bytesPerElement: Int, planes: Int, width: Int, height: Int,
                         bytesPerRow: Int, allocation: Int, maxEdge: Int) -> Bool {
    format == 0x4247_5241 && bytesPerElement == 4 && planes == 0
        && width > 0 && height > 0 && width <= maxEdge && height <= maxEdge
        && bytesPerRow >= width * 4 && allocation >= bytesPerRow * height
}

/// Accepts files and folders dropped from Finder, and opens them as File ▸ Open does. It is the
/// root of every window. A drag goes to the deepest view under it that registered for it, so
/// nothing below this one may register: see `InertWebView` for the one that would.
class DropView: NSView {
    private let highlight = DropHighlight()

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The files and folders a drag carries. Only their names are read here.
    private func items(_ sender: NSDraggingInfo) -> [URL] {
        // A drag that began in this app is on its way out of it: dropped back here it does nothing.
        if sender.draggingSource != nil { return [] }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    private func showHighlight(_ on: Bool) {
        guard on != (highlight.superview != nil) else { return }
        guard on else { return highlight.removeFromSuperview() }
        highlight.frame = bounds
        highlight.autoresizingMask = [.width, .height]
        addSubview(highlight, positioned: .above, relativeTo: nil)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !items(sender).isEmpty else { return [] }
        showHighlight(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { showHighlight(false) }

    override func draggingEnded(_ sender: NSDraggingInfo) { showHighlight(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        showHighlight(false)
        let urls = items(sender)
        guard !urls.isEmpty else { return false }
        (NSApp.delegate as? AppDelegate)?.open(urls)
        return true
    }

    // Test support
    var testHighlighted: Bool { highlight.superview != nil }
}

/// The ring drawn inside a window while something that can be dropped is held over it.
private final class DropHighlight: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
        bounds.fill()
        let ring = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        ring.lineWidth = 3
        NSColor.controlAccentColor.setStroke()
        ring.stroke()
    }
}

/// A centred symbol, headline and explanation; used for empty and error states.
final class MessageView: NSView {
    init(symbol: String, title: String, detail: String, buttons: [NSButton] = []) {
        super.init(frame: .zero)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 44, weight: .light)
        icon.contentTintColor = .tertiaryLabelColor
        let head = NSTextField(labelWithString: title)
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        let body = NSTextField(wrappingLabelWithString: detail)
        body.font = .systemFont(ofSize: 13)
        body.textColor = .secondaryLabelColor
        body.alignment = .center
        body.isSelectable = false
        var views: [NSView] = [icon, head, body]
        if !buttons.isEmpty {
            let row = NSStackView(views: buttons)
            row.spacing = 10
            views.append(row)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 10
        stack.setCustomSpacing(18, after: icon)
        if !buttons.isEmpty { stack.setCustomSpacing(20, after: body) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            body.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}
