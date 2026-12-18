import AppKit
import Shared

/// The app's handle on the sandboxed renderer process. Main thread only.
/// If the renderer crashes on a hostile file, launchd restarts it on the next
/// message and `didReset` tells open windows to reload.
final class Renderer {
    static let shared = Renderer()
    static let didReset = Notification.Name("RendererDidReset")

    private var connection: NSXPCConnection?

    private func live() -> NSXPCConnection {
        if let connection { return connection }
        let c = NSXPCConnection(serviceName: rendererServiceName)
        c.remoteObjectInterface = NSXPCInterface(with: RendererXPC.self)
        c.interruptionHandler = {
            DispatchQueue.main.async { NotificationCenter.default.post(name: Renderer.didReset, object: nil) }
        }
        c.invalidationHandler = { [weak self] in
            DispatchQueue.main.async { self?.connection = nil }
        }
        c.resume()
        connection = c
        return c
    }

    /// Replies arrive on a background queue, and never arrive if the renderer dies.
    var proxy: RendererXPC { proxy(onError: {}) }

    func proxy(onError: @escaping () -> Void) -> RendererXPC {
        live().remoteObjectProxyWithErrorHandler { _ in DispatchQueue.main.async(execute: onError) } as! RendererXPC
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
