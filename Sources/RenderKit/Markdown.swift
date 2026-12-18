import Foundation
import Shared

/// Parses Markdown into flat styled runs. The parser (Foundation's, which wraps
/// cmark) only ever runs here, in the sandbox. Images are reported, never loaded.
enum Markdown {
    static let maxBytes = 4 << 20

    static func runs(_ text: String) -> [MDRun]? {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: text, options: options) else { return nil }
        var out: [MDRun] = []
        for run in parsed.runs {
            var r = MDRun(text: String(parsed[run.range].characters))
            for c in run.presentationIntent?.components ?? [] {
                var b = MDBlock(kind: "p", id: c.identity)
                switch c.kind {
                case .paragraph: b.kind = "p"
                case .header(let level): (b.kind, b.n) = ("h", level)
                case .orderedList: b.kind = "ol"
                case .unorderedList: b.kind = "ul"
                case .listItem(let ordinal): (b.kind, b.n) = ("li", ordinal)
                case .codeBlock: b.kind = "code"
                case .blockQuote: b.kind = "quote"
                case .thematicBreak: b.kind = "hr"
                case .table: b.kind = "table"
                case .tableHeaderRow: b.kind = "th"
                case .tableRow(let index): (b.kind, b.n) = ("tr", index)
                case .tableCell(let column): (b.kind, b.n) = ("td", column)
                @unknown default: b.kind = "p"
                }
                r.blocks.append(b)
            }
            if let inline = run.inlinePresentationIntent {
                r.bold = inline.contains(.stronglyEmphasized)
                r.italic = inline.contains(.emphasized)
                r.code = inline.contains(.code)
                r.strike = inline.contains(.strikethrough)
            }
            r.link = run.link?.absoluteString
            r.image = run.imageURL != nil
            out.append(r)
        }
        return out
    }
}
