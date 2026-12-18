import Foundation
import Shared

/// Word and PowerPoint files read as styled runs: headings, paragraphs, lists,
/// tables, links and pictures. This is the document's content in a clean,
/// readable layout, not a page-for-page reproduction of Office.
enum Office {
    /// Attributes arrive qualified ("w:val", "r:id"); only the local name matters.
    private static func attr(_ attrs: [String: String], _ name: String) -> String? {
        attrs[name] ?? attrs.first { $0.key.hasSuffix(":" + name) }?.value
    }

    private static func on(_ attrs: [String: String]) -> Bool {
        !["0", "false", "off", "none"].contains(attr(attrs, "val") ?? "1")
    }

    /// Relationship id -> target, with media paths resolved against `folder`.
    private static func relationships(_ data: Data?, folder: String) -> [String: (target: String, external: Bool)] {
        var out: [String: (String, Bool)] = [:]
        guard let data else { return out }
        let sax = SAX()
        sax.start = { element, attrs in
            guard element == "Relationship", let id = attrs["Id"], let target = attrs["Target"] else { return }
            if attrs["TargetMode"] == "External" {
                out[id] = (target, true)
            } else {
                // Resolve "../media/x.png" against the part's folder.
                var parts = target.hasPrefix("/") ? [] : folder.split(separator: "/").map(String.init)
                for piece in target.split(separator: "/") {
                    if piece == ".." { _ = parts.popLast() } else if piece != "." { parts.append(String(piece)) }
                }
                out[id] = (parts.joined(separator: "/"), false)
            }
        }
        sax.parse(data)
        return out
    }

    private static func archive(_ file: MappedFile) -> ([String: Zip.Item], (String) -> Data?) {
        var byName: [String: Zip.Item] = [:]
        for item in Zip.items(file) { byName[item.name] = item }
        return (byName, { name in byName[name].flatMap { Zip.extract(file, $0, limit: 128 << 20) } })
    }

    static let maxRuns = 400_000

    // MARK: Word

    static func docx(_ file: MappedFile) -> [MDRun]? {
        let (_, read) = archive(file)
        guard let document = read("word/document.xml") else { return nil }
        let rels = relationships(read("word/_rels/document.xml.rels"), folder: "word")

        // Style id -> heading level, from the style's display name.
        var headings: [String: Int] = [:]
        if let data = read("word/styles.xml") {
            let sax = SAX()
            var current = ""
            sax.start = { element, attrs in
                if element == "style" { current = attr(attrs, "styleId") ?? "" }
                if element == "name", !current.isEmpty, let name = attr(attrs, "val")?.lowercased() {
                    if name.hasPrefix("heading "), let n = Int(name.dropFirst(8)) { headings[current] = min(max(n, 1), 6) }
                    if name == "title" { headings[current] = 1 }
                    if name == "subtitle" { headings[current] = 3 }
                }
            }
            sax.parse(data)
        }
        // List id -> level -> whether it is numbered.
        var abstract: [String: [Int: Bool]] = [:], lists: [String: String] = [:]
        if let data = read("word/numbering.xml") {
            let sax = SAX()
            var abstractID = "", level = 0, numID = ""
            sax.start = { element, attrs in
                switch element {
                case "abstractNum": abstractID = attr(attrs, "abstractNumId") ?? ""
                case "lvl": level = Int(attr(attrs, "ilvl") ?? "") ?? 0
                case "numFmt": if !abstractID.isEmpty { abstract[abstractID, default: [:]][level] = attr(attrs, "val") != "bullet" }
                case "num":
                    numID = attr(attrs, "numId") ?? ""
                    abstractID = ""
                case "abstractNumId": if !numID.isEmpty { lists[numID] = attr(attrs, "val") }
                default: break
                }
            }
            sax.parse(data)
        }

        var runs: [MDRun] = []
        var nextID = 1
        func id() -> Int { nextID += 1; return nextID }
        var paragraphID = 0, heading: Int?, listID: String?, listLevel = 0
        var bold = false, italic = false, strike = false, inRunProps = false, inText = false
        var link: String?
        var tableStack: [(table: Int, row: Int, rowIndex: Int, cell: Int, column: Int)] = []
        var counters: [String: [Int: Int]] = [:]
        var itemID = 0, paragraphHasText = false

        func blocks() -> [MDBlock] {
            var out: [MDBlock] = []
            if let t = tableStack.last {
                var cell = MDBlock(kind: "td", id: t.cell)
                cell.n = t.column
                var row = MDBlock(kind: "tr", id: t.row)
                row.n = t.rowIndex
                return [cell, row, MDBlock(kind: "table", id: t.table)]
            }
            if let heading {
                var h = MDBlock(kind: "h", id: paragraphID)
                h.n = heading
                return [h]
            }
            out.append(MDBlock(kind: "p", id: paragraphID))
            if let listID {
                let ordered = lists[listID].flatMap { abstract[$0]?[listLevel] } ?? false
                var item = MDBlock(kind: "li", id: itemID)
                item.n = counters[listID]?[listLevel] ?? 1
                out.append(item)
                out.append(MDBlock(kind: ordered ? "ol" : "ul", id: 0))
                // Outer levels only contribute indentation.
                for _ in 0..<min(listLevel, 8) {
                    out.append(MDBlock(kind: "li", id: -1))
                    out.append(MDBlock(kind: "ul", id: 0))
                }
            }
            return out
        }
        func emit(_ text: String, image: String? = nil) {
            guard runs.count < maxRuns else { return }
            var r = MDRun(text: text)
            r.blocks = blocks()
            r.bold = bold
            r.italic = italic
            r.strike = strike
            r.link = link
            if let image {
                r.image = true
                r.media = image
            }
            runs.append(r)
            paragraphHasText = true
        }

        let sax = SAX()
        sax.start = { element, attrs in
            switch element {
            case "p":
                paragraphID = id()
                heading = nil
                listID = nil
                listLevel = 0
                paragraphHasText = false
            case "pStyle": heading = headings[attr(attrs, "val") ?? ""]
            case "ilvl": listLevel = Int(attr(attrs, "val") ?? "") ?? 0
            case "numId":
                let v = attr(attrs, "val") ?? "0"
                if v != "0" {
                    listID = v
                    itemID = id()
                }
            case "r":
                bold = false
                italic = false
                strike = false
            case "rPr": inRunProps = true
            case "b": if inRunProps { bold = on(attrs) }
            case "i": if inRunProps { italic = on(attrs) }
            case "strike": if inRunProps { strike = on(attrs) }
            case "t": inText = true
            case "tab": emit("\t")
            case "br", "cr": emit("\n")
            case "hyperlink":
                if let rel = attr(attrs, "id"), let target = rels[rel], target.external { link = target.target }
            case "blip":
                if let rel = attr(attrs, "embed"), let target = rels[rel], !target.external { emit("", image: target.target) }
            case "tbl": tableStack.append((id(), 0, -1, 0, -1))
            case "tr":
                if !tableStack.isEmpty {
                    tableStack[tableStack.count - 1].row = id()
                    tableStack[tableStack.count - 1].rowIndex += 1
                    tableStack[tableStack.count - 1].column = -1
                }
            case "tc":
                if !tableStack.isEmpty {
                    tableStack[tableStack.count - 1].cell = id()
                    tableStack[tableStack.count - 1].column += 1
                }
            default: break
            }
        }
        sax.text = { if inText { emit($0) } }
        sax.end = { element in
            switch element {
            case "t": inText = false
            case "rPr": inRunProps = false
            case "hyperlink": link = nil
            case "tbl": _ = tableStack.popLast()
            case "numPr":
                // Number this item, and restart any deeper levels.
                if let listID {
                    counters[listID, default: [:]][listLevel, default: 0] += 1
                    for deeper in (counters[listID] ?? [:]).keys where deeper > listLevel { counters[listID]?[deeper] = 0 }
                }
            case "p":
                // Paragraphs in one table cell share a block; keep them apart.
                if !tableStack.isEmpty, paragraphHasText { emit(" ") }
            default: break
            }
        }
        sax.parse(document)
        return runs
    }

    // MARK: PowerPoint

    static func pptx(_ file: MappedFile) -> [MDRun]? {
        let (byName, read) = archive(file)
        guard let presentation = read("ppt/presentation.xml") else { return nil }
        let rels = relationships(read("ppt/_rels/presentation.xml.rels"), folder: "ppt")
        var order: [String] = []
        let p = SAX()
        p.start = { element, attrs in
            if element == "sldId", let rel = attr(attrs, "id"), let target = rels[rel] { order.append(target.target) }
        }
        p.parse(presentation)
        if order.isEmpty {
            // No usable slide list: fall back to the slide files in numeric order.
            order = byName.keys.filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
                .sorted { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }
        }

        var runs: [MDRun] = []
        var nextID = 1
        func id() -> Int { nextID += 1; return nextID }
        for (index, path) in order.prefix(1000).enumerated() {
            guard let slide = read(path), runs.count < maxRuns else { continue }
            let folder = (path as NSString).deletingLastPathComponent
            let slideRels = relationships(read("\(folder)/_rels/\((path as NSString).lastPathComponent).rels"), folder: folder)
            if index > 0 { var rule = MDRun(text: ""); rule.blocks = [MDBlock(kind: "hr", id: id())]; runs.append(rule) }
            var label = MDRun(text: "SLIDE \(index + 1)")
            var labelBlock = MDBlock(kind: "h", id: id())
            labelBlock.n = 6
            label.blocks = [labelBlock]
            runs.append(label)

            var placeholder = "", paragraphID = 0, level = 0, itemID = 0
            var bold = false, italic = false, inText = false, inBody = false
            var cell: (table: Int, row: Int, rowIndex: Int, cell: Int, column: Int)?
            func emit(_ text: String, image: String? = nil) {
                guard runs.count < maxRuns else { return }
                var r = MDRun(text: text)
                if let image {
                    r.image = true
                    r.media = image
                    r.blocks = [MDBlock(kind: "p", id: id())]
                } else if let c = cell {
                    var td = MDBlock(kind: "td", id: c.cell)
                    td.n = c.column
                    var tr = MDBlock(kind: "tr", id: c.row)
                    tr.n = c.rowIndex
                    r.blocks = [td, tr, MDBlock(kind: "table", id: c.table)]
                } else if placeholder == "title" || placeholder == "ctrTitle" {
                    var h = MDBlock(kind: "h", id: paragraphID)
                    h.n = 2
                    r.blocks = [h]
                } else if placeholder == "body" || placeholder == "" && level > 0 {
                    r.blocks = [MDBlock(kind: "p", id: paragraphID), MDBlock(kind: "li", id: itemID), MDBlock(kind: "ul", id: 0)]
                    for _ in 0..<min(level, 8) { r.blocks += [MDBlock(kind: "li", id: -1), MDBlock(kind: "ul", id: 0)] }
                } else {
                    r.blocks = [MDBlock(kind: "p", id: paragraphID)]
                }
                r.bold = bold
                r.italic = italic
                runs.append(r)
            }
            let sax = SAX()
            sax.start = { element, attrs in
                switch element {
                case "sp", "pic", "graphicFrame": placeholder = element == "sp" ? "" : "none"
                case "ph": placeholder = attrs["type"] ?? "body"
                case "txBody": inBody = true
                case "p":
                    paragraphID = id()
                    itemID = id()
                    level = 0
                case "pPr": level = Int(attrs["lvl"] ?? "") ?? 0
                case "rPr":
                    bold = attrs["b"] == "1"
                    italic = attrs["i"] == "1"
                case "t": inText = inBody
                case "br": if inBody { emit("\n") }
                case "blip": if let rel = attr(attrs, "embed"), let target = slideRels[rel], !target.external { emit("", image: target.target) }
                case "tbl": cell = (id(), 0, -1, 0, -1)
                case "tr": cell?.row = id(); cell?.rowIndex += 1; cell?.column = -1
                case "tc": cell?.cell = id(); cell?.column += 1
                default: break
                }
            }
            sax.text = { if inText { emit($0) } }
            sax.end = { element in
                switch element {
                case "t": inText = false
                case "r":
                    bold = false
                    italic = false
                case "txBody": inBody = cell != nil
                case "tbl": cell = nil
                case "tc": inBody = false
                default: break
                }
            }
            sax.parse(slide)
        }
        return runs
    }
}
