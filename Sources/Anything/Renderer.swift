import AppKit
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
    private static let stride = 1_000_000_000

    fileprivate final class Member {
        let index: Int
        let service: String
        var connection: NSXPCConnection?
        var openDocuments = 0
        /// After a crash this renderer is avoided until macOS has had time to restart it.
        var avoidUntil = Date.distantPast

        init(index: Int, service: String) {
            self.index = index
            self.service = service
        }
    }

    fileprivate let members = rendererServiceNames.enumerated().map { Member(index: $0.offset, service: $0.element) }

    /// Which renderer holds a document.
    static func pool(of handle: Int) -> Int { handle / stride }
    fileprivate static func handle(_ id: Int, in pool: Int) -> Int { id == 0 ? 0 : pool * stride + id }
    fileprivate static func id(of handle: Int) -> Int { handle % stride }

    fileprivate func connection(_ member: Member) -> NSXPCConnection {
        if let connection = member.connection { return connection }
        let c = NSXPCConnection(serviceName: member.service)
        c.remoteObjectInterface = NSXPCInterface(with: RendererXPC.self)
        c.interruptionHandler = { [weak member] in
            DispatchQueue.main.async {
                guard let member else { return }
                member.openDocuments = 0
                member.avoidUntil = Date().addingTimeInterval(15)
                NotificationCenter.default.post(name: Renderer.didReset, object: nil, userInfo: ["pool": member.index])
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

    /// Replies arrive on a background queue, and never arrive if the renderer dies.
    var proxy: RendererXPC { proxy(onError: {}) }

    func proxy(onError: @escaping () -> Void) -> RendererXPC { Router(self, onError) }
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

    func probeSandbox(reply: @escaping ([String: Bool]) -> Void) {
        pool.remote(pool.members[0], onError).probeSandbox(reply: reply)
    }

    func openCount(reply: @escaping (Int) -> Void) {
        // Only renderers that have been started can be holding anything.
        let running = pool.members.filter { $0.connection != nil }
        guard !running.isEmpty else { return reply(0) }
        let lock = NSLock()
        var total = 0, waiting = running.count
        for member in running {
            pool.remote(member) { lock.lock(); waiting -= 1; let done = waiting == 0; lock.unlock(); if done { reply(total) } }
                .openCount { n in
                    lock.lock()
                    total += n
                    waiting -= 1
                    let done = waiting == 0
                    let sum = total
                    lock.unlock()
                    if done { reply(sum) }
                }
        }
    }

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

/// Accepts files dropped from Finder and opens each in its own window.
class DropView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
              !urls.isEmpty else { return false }
        (NSApp.delegate as? AppDelegate)?.open(urls)
        return true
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
