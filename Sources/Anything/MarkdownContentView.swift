import AppKit
import Shared

/// Asks before following a link found inside a file, showing the real target
/// so link text cannot disguise where it goes. Only web and mail links open.
func confirmOpen(link: String, in window: NSWindow?) {
    guard let url = URL(string: link), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else {
        NSSound.beep()
        return
    }
    let alert = NSAlert()
    alert.messageText = "Open this link in your browser?"
    alert.informativeText = link.count > 300 ? String(link.prefix(300)) + "…" : link
    alert.addButton(withTitle: "Open")
    alert.addButton(withTitle: "Cancel")
    let done: (NSApplication.ModalResponse) -> Void = { if $0 == .alertFirstButtonReturn { NSWorkspace.shared.open(url) } }
    if let window { alert.beginSheetModal(for: window, completionHandler: done) } else { done(alert.runModal()) }
}

/// Renders Markdown, Word and PowerPoint as native text from the runs the
/// renderer parsed. There is no web view here and nothing is fetched from the
/// network: remote images show as their description, pictures stored inside a
/// document arrive as pixels from the renderer, and links ask before opening.
final class MarkdownContentView: NSView, NSTextViewDelegate {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private static let readingWidth: CGFloat = 760

    private var runs: [MDRun] = []
    private var pictures: [String: NSImage] = [:]

    init(doc: Int, kind: String, status: @escaping (String) -> Void) {
        super.init(frame: .zero)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.delegate = self
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        addSubview(scroll)
        status("Rendering…")
        Renderer.shared.proxy.richText(doc) { [weak self] data in
            let runs = data.flatMap { try? JSONDecoder().decode([MDRun].self, from: $0) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard let runs else { return status("This document could not be rendered. Text and Hex still work.") }
                self.runs = runs
                let rendered = Self.build(runs, pictures: [:])
                self.text.textStorage?.setAttributedString(rendered)
                let words = rendered.string.split { $0 == " " || $0 == "\n" }.count
                switch kind {
                case "docx": status("\(grouped(words)) words  ·  Simplified layout")
                case "pptx":
                    let slides = runs.filter { $0.blocks.first?.kind == "h" && $0.blocks.first?.n == 6 }.count
                    status("\(grouped(slides)) \(slides == 1 ? "slide" : "slides")  ·  Text and pictures, simplified layout")
                default: status("\(grouped(words)) words  ·  Remote images are not loaded")
                }
                self.loadPictures(doc)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Fetches pictures stored in the document, then lays the text out again around them.
    private func loadPictures(_ doc: Int) {
        var seen = Set<String>()
        let paths = runs.compactMap(\.media).filter { seen.insert($0).inserted }.prefix(200)
        guard !paths.isEmpty else { return }
        var remaining = paths.count
        for path in paths {
            let finish: (NSImage?) -> Void = { [weak self] image in
                guard let self else { return }
                if let image { self.pictures[path] = image }
                remaining -= 1
                if remaining == 0, !self.pictures.isEmpty {
                    let at = self.scroll.contentView.bounds.origin
                    self.text.textStorage?.setAttributedString(Self.build(self.runs, pictures: self.pictures))
                    self.text.layoutManager?.ensureLayout(for: self.text.textContainer!)
                    self.scroll.contentView.scroll(to: at)
                }
            }
            Renderer.shared.proxy { finish(nil) }.media(doc, path: path, maxPixel: 1600) { data, w, h, bytesPerRow in
                let image = data.flatMap { makeImage($0, w, h, bytesPerRow) }.map { NSImage(cgImage: $0, size: NSSize(width: w, height: h)) }
                DispatchQueue.main.async { finish(image) }
            }
        }
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        // Keep lines at a comfortable reading length however wide the window is.
        text.textContainerInset = NSSize(width: max(32, (bounds.width - Self.readingWidth) / 2), height: 32)
    }

    var testString: String { text.string }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        confirmOpen(link: link as? String ?? (link as? URL)?.absoluteString ?? "", in: window)
        return true
    }

    private static func build(_ runs: [MDRun], pictures: [String: NSImage]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 15)
        let mono = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let headingSizes: [CGFloat] = [30, 24, 20, 17, 15, 14]
        var lastLeaf: Int?, lastItem: Int?, lastRow: Int?
        var codePanel = NSTextBlock()
        var style = NSParagraphStyle()

        for run in runs {
            let leaf = run.blocks.first
            let heading = run.blocks.first { $0.kind == "h" }
            let inCode = run.blocks.contains { $0.kind == "code" }
            let quoteDepth = run.blocks.filter { $0.kind == "quote" }.count
            let listDepth = run.blocks.filter { $0.kind == "li" }.count
            let item = run.blocks.first { $0.kind == "li" }
            let row = run.blocks.first { $0.kind == "tr" || $0.kind == "th" }
            let inTable = row != nil

            var bullet: String?
            if let leaf, leaf.id != lastLeaf {
                if inTable, row?.id == lastRow {
                    out.append(NSAttributedString(string: "\t", attributes: [.font: body, .paragraphStyle: style]))
                } else if out.length > 0 {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: body, .paragraphStyle: style]))
                }
                if let item, item.id != lastItem {
                    let itemIndex = run.blocks.firstIndex { $0.id == item.id } ?? 0
                    let ordered = run.blocks.dropFirst(itemIndex + 1).first?.kind == "ol"
                    bullet = ordered ? "\(item.n ?? 1).\t" : "•\t"
                }
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 3
                p.paragraphSpacing = 11
                let indent = CGFloat(listDepth) * 26 + CGFloat(quoteDepth) * 20
                p.headIndent = indent
                p.firstLineHeadIndent = bullet != nil ? indent - 20 : indent
                if listDepth > 0 {
                    p.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                    p.paragraphSpacing = 5
                }
                if heading != nil {
                    p.paragraphSpacingBefore = out.length > 0 ? 16 : 0
                    p.paragraphSpacing = 8
                }
                if quoteDepth > 0 || inCode { p.paragraphSpacingBefore = 6 }
                if inCode {
                    // Every line of one code block shares a text block, which draws a single panel.
                    codePanel = NSTextBlock()
                    codePanel.backgroundColor = .unemphasizedSelectedTextBackgroundColor
                    codePanel.setContentWidth(100, type: .percentageValueType)
                    codePanel.setWidth(12, type: .absoluteValueType, for: .padding)
                    codePanel.setWidth(6, type: .absoluteValueType, for: .margin, edge: .minY)
                    codePanel.setWidth(10, type: .absoluteValueType, for: .margin, edge: .maxY)
                    p.textBlocks = [codePanel]
                    p.lineSpacing = 2
                    p.paragraphSpacing = 0
                    p.headIndent = indent + 14
                    p.firstLineHeadIndent = indent + 14
                }
                if inTable {
                    p.tabStops = (1...16).map { NSTextTab(textAlignment: .left, location: CGFloat($0) * 170) }
                    p.paragraphSpacing = 3
                }
                style = p
                (lastLeaf, lastItem, lastRow) = (leaf.id, item?.id, row?.id)
            }

            var font = inCode || run.code ? mono : body
            // Level 6 is used for small section labels such as "SLIDE 3".
            let isLabel = heading?.n == 6
            if let heading {
                let size = isLabel ? 11 : headingSizes[min(max((heading.n ?? 1) - 1, 0), 5)]
                font = .systemFont(ofSize: size, weight: size >= 24 ? .bold : .semibold)
            }
            if run.bold || row?.kind == "th" { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if run.italic || run.image { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font, .paragraphStyle: style,
                .foregroundColor: quoteDepth > 0 || run.image ? NSColor.secondaryLabelColor : NSColor.labelColor,
            ]
            if run.code, !inCode { attrs[.backgroundColor] = NSColor.unemphasizedSelectedTextBackgroundColor }
            if run.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if isLabel {
                attrs[.foregroundColor] = NSColor.tertiaryLabelColor
                attrs[.kern] = 1.2
            }
            if let link = run.link {
                attrs[.link] = link
                attrs[.toolTip] = link
            }
            if let bullet {
                var bulletAttrs = attrs
                bulletAttrs[.foregroundColor] = NSColor.secondaryLabelColor
                bulletAttrs[.link] = nil
                out.append(NSAttributedString(string: bullet, attributes: bulletAttrs))
            }
            var shown = run.text
            if inCode, shown.hasSuffix("\n") { shown.removeLast() }
            if inCode, shown.contains("\n") {
                // Lines of a code block are paragraphs to the text system: space only the block's edges.
                let inner = style.mutableCopy() as! NSMutableParagraphStyle
                inner.paragraphSpacingBefore = 0
                let lines = shown.components(separatedBy: "\n")
                for (i, line) in lines.enumerated() {
                    var a = attrs
                    let p = (i == 0 ? style : inner).mutableCopy() as! NSMutableParagraphStyle
                    p.paragraphSpacing = 0
                    a[.paragraphStyle] = p
                    out.append(NSAttributedString(string: line + (i == lines.count - 1 ? "" : "\n"), attributes: a))
                }
                continue
            }
            if leaf?.kind == "hr" { shown = "⸻" }
            if run.image, let picture = run.media.flatMap({ pictures[$0] }) {
                // Scale to the reading column, never up.
                let attachment = NSTextAttachment()
                attachment.image = picture
                let scale = min(1, 620 / max(picture.size.width, 1), 520 / max(picture.size.height, 1)) * 0.5
                attachment.bounds = NSRect(x: 0, y: 0, width: picture.size.width * scale, height: picture.size.height * scale)
                let piece = NSMutableAttributedString(attachment: attachment)
                piece.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: piece.length))
                out.append(piece)
                continue
            }
            if run.image { shown = run.media != nil ? "[Picture]" : "[Image: \(shown.isEmpty ? "no description" : shown)]" }
            out.append(NSAttributedString(string: shown, attributes: attrs))
        }
        return out
    }
}
