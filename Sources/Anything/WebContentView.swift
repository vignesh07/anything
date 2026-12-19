import AppKit
import Shared
import WebKit

/// HTML and SVG, rendered but inert.
///
/// The page is parsed by WebKit's own sandboxed web-content process, not by this
/// app. Three independent locks keep it from doing anything:
///   1. JavaScript is disabled.
///   2. A content rule blocks every resource load, so nothing is fetched and
///      nothing can phone home. If the rule cannot be installed, nothing loads.
///   3. Every navigation after the first is refused: no redirects, no frames,
///      no form posts. Clicked links ask first and open in the browser.
final class WebContentView: NSView, WKNavigationDelegate {
    private static let blockEverything = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#

    private let doc: Int
    private let fileSize: Int64
    private let svg: Bool
    private let status: (String) -> Void
    private var web: WKWebView?
    private var started = false

    init(doc: Int, fileSize: Int64, svg: Bool, status: @escaping (String) -> Void) {
        self.doc = doc
        self.fileSize = fileSize
        self.svg = svg
        self.status = status
        super.init(frame: .zero)
        status("Loading…")
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "block-everything", encodedContentRuleList: Self.blockEverything
        ) { [weak self] rules, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let rules else { return self.fail("The network block could not be installed, so the page was not loaded.") }
                self.start(rules)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func fail(_ reason: String) {
        web?.removeFromSuperview()
        let message = MessageView(symbol: "exclamationmark.shield", title: "Preview unavailable", detail: reason + " Use Text to read the source.")
        message.frame = bounds
        message.autoresizingMask = [.width, .height]
        addSubview(message)
        status("")
    }

    private func start(_ rules: WKContentRuleList) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsAirPlayForMediaPlayback = false
        config.userContentController.add(rules)
        let view = InertWebView(frame: bounds, configuration: config)
        view.autoresizingMask = [.width, .height]
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = false
        view.allowsLinkPreview = false
        addSubview(view)
        web = view
        fetch(offset: 0, into: Data())
    }

    /// The app holds no handle to the file's contents except through the renderer.
    private func fetch(offset: Int64, into buffer: Data) {
        let proxy = Renderer.shared.proxy { [weak self] in self?.fail("The renderer stopped while reading the file.") }
        proxy.bytes(doc, offset: offset, count: 1 << 20) { [weak self] chunk in
            DispatchQueue.main.async {
                guard let self else { return }
                var buffer = buffer
                if let chunk, !chunk.isEmpty { buffer.append(chunk) }
                if let chunk, !chunk.isEmpty, Int64(buffer.count) < self.fileSize {
                    return self.fetch(offset: Int64(buffer.count), into: buffer)
                }
                if self.svg {
                    // An SVG shown through <img> cannot run scripts or load anything, whatever it
                    // contains: a fourth lock on top of the other three, and it centres properly.
                    let page = "<!doctype html><meta name=color-scheme content='light dark'><style>html,body{height:100%;margin:0}"
                        + "body{display:flex;align-items:center;justify-content:center}img{max-width:92%;max-height:92%}</style>"
                        + "<img src='data:image/svg+xml;base64,\(buffer.base64EncodedString())'>"
                    self.web?.loadHTMLString(page, baseURL: URL(string: "about:blank")!)
                } else {
                    self.web?.load(buffer, mimeType: "text/html", characterEncodingName: "utf-8",
                                   baseURL: URL(string: "about:blank")!)
                }
                self.status("JavaScript off  ·  Network blocked  ·  Links ask before opening")
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences, decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.allowsContentJavaScript = false
        let mainFrame = action.targetFrame?.isMainFrame == true
        if !started, mainFrame, action.navigationType == .other {
            started = true
            return decisionHandler(.allow, preferences)
        }
        if action.navigationType == .linkActivated, let url = action.request.url {
            // Jumping to an anchor within the page is harmless.
            if mainFrame, url.absoluteString.hasPrefix("about:blank#") { return decisionHandler(.allow, preferences) }
            confirmOpen(link: url.absoluteString, in: window)
        }
        decisionHandler(.cancel, preferences)
    }
}

/// A web view that takes no drops. Left to itself WebKit registers for files, and a file dropped
/// on it is a navigation: the page would be replaced by the file, loaded by the web engine from a
/// file address, and if that happened before the page's own load it would be the one navigation
/// the delegate lets through. Not registered, a drop over the page goes to the window like any other.
final class InertWebView: WKWebView {
    override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) {}

    // Even if something registered it, there is nothing here to drop on.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { false }
}
