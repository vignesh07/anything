import Foundation

/// Minimal SAX wrapper. External entities are never resolved (the default),
/// and libxml2 bounds entity expansion.
private final class SAX: NSObject, XMLParserDelegate {
    var start: ((String, [String: String]) -> Void)?
    var end: ((String) -> Void)?
    var text: ((String) -> Void)?
    private weak var parser: XMLParser?

    func parse(_ data: Data) {
        let p = XMLParser(data: data)
        p.delegate = self
        parser = p
        p.parse()
        // Handlers often capture this object; drop them so it can be freed.
        start = nil
        end = nil
        text = nil
    }

    func abort() { parser?.abortParsing() }

    /// Writers may prefix every element ("x:row"); only the local name matters.
    private func local(_ name: String) -> String {
        name.firstIndex(of: ":").map { String(name[name.index(after: $0)...]) } ?? name
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        start?(local(name), attributes)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        end?(local(name))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text?(string) }
}

/// An Excel workbook read as plain grids of display strings: the values Excel
/// last calculated, with dates and percentages formatted. No formulas are
/// evaluated and no macros are read.
final class Workbook {
    static let maxCells = 6_000_000
    static let maxColumns = 2000
    static let maxRows = 1_048_576

    struct Sheet {
        let name: String
        var rows: [[String]] = []
        var columns = 0
        var truncated = false
    }

    private(set) var sheets: [Sheet] = []
    private var shared: [String] = []
    private var dateStyles = Set<Int>()
    private var percentStyles = Set<Int>()
    private var date1904 = false
    private var cellBudget = Workbook.maxCells

    init?(file: MappedFile) {
        var byName: [String: Zip.Item] = [:]
        for item in Zip.items(file) { byName[item.name] = item }
        guard let workbook = byName["xl/workbook.xml"].flatMap({ Zip.extract(file, $0) }) else { return nil }

        var listed: [(name: String, rel: String)] = []
        let wb = SAX()
        wb.start = { [self] element, attrs in
            if element == "sheet" {
                let rel = attrs.first { $0.key == "id" || $0.key.hasSuffix(":id") }?.value ?? ""
                listed.append((attrs["name"] ?? "Sheet \(listed.count + 1)", rel))
            } else if element == "workbookPr" {
                date1904 = ["1", "true"].contains(attrs["date1904"] ?? "")
            }
        }
        wb.parse(workbook)

        var targets: [String: String] = [:]
        if let rels = byName["xl/_rels/workbook.xml.rels"].flatMap({ Zip.extract(file, $0) }) {
            let r = SAX()
            r.start = { element, attrs in
                if element == "Relationship", let id = attrs["Id"], let target = attrs["Target"] {
                    targets[id] = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target
                }
            }
            r.parse(rels)
        }
        if let data = byName["xl/sharedStrings.xml"].flatMap({ Zip.extract(file, $0) }) { parseSharedStrings(data) }
        if let data = byName["xl/styles.xml"].flatMap({ Zip.extract(file, $0) }) { parseStyles(data) }

        for (i, entry) in listed.prefix(200).enumerated() {
            var sheet = Sheet(name: entry.name)
            let path = targets[entry.rel] ?? "xl/worksheets/sheet\(i + 1).xml"
            if let data = byName[path].flatMap({ Zip.extract(file, $0) }) { parseSheet(data, into: &sheet) }
            sheets.append(sheet)
        }
        if sheets.isEmpty { return nil }
    }

    private func parseSharedStrings(_ data: Data) {
        let sax = SAX()
        var current = "", inText = false, phonetic = 0
        sax.start = { element, _ in
            if element == "si" { current = "" }
            if element == "rPh" { phonetic += 1 }
            if element == "t" { inText = phonetic == 0 }
        }
        sax.text = { if inText, current.utf8.count < 8000 { current += $0 } }
        sax.end = { [self] element in
            if element == "t" { inText = false }
            if element == "rPh" { phonetic -= 1 }
            if element == "si", shared.count < 4_000_000 { shared.append(current) }
        }
        sax.parse(data)
    }

    /// Excel stores dates as numbers; only the cell's number format says which is which.
    static func isDateFormat(id: Int, code: String?) -> Bool {
        if (14...22).contains(id) || (27...36).contains(id) || (45...47).contains(id) || (50...58).contains(id) { return true }
        guard var c = code?.lowercased() else { return false }
        // Quoted literals and [colour]/[condition] blocks are not format letters.
        for (open, close) in [("\"", "\""), ("[", "]")] {
            while let a = c.range(of: open), let b = c.range(of: close, range: a.upperBound..<c.endIndex) {
                c.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        if c.contains("general") { return false }
        return c.contains("y") || c.contains("d") || c.contains("h") || c.contains("s") || c.contains("mmm") || c.contains("m/")
    }

    private func parseStyles(_ data: Data) {
        let sax = SAX()
        var codes: [Int: String] = [:]
        var inCellXfs = false, index = 0
        sax.start = { [self] element, attrs in
            if element == "numFmt", let id = Int(attrs["numFmtId"] ?? "") { codes[id] = attrs["formatCode"] }
            if element == "cellXfs" {
                inCellXfs = true
                index = 0
            }
            if element == "xf", inCellXfs {
                let id = Int(attrs["numFmtId"] ?? "") ?? 0
                if Self.isDateFormat(id: id, code: codes[id]) {
                    dateStyles.insert(index)
                } else if id == 9 || id == 10 || (codes[id]?.contains("%") ?? false) {
                    percentStyles.insert(index)
                }
                index += 1
            }
        }
        sax.end = { if $0 == "cellXfs" { inCellXfs = false } }
        sax.parse(data)
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private func formatDate(_ serial: Double) -> String {
        guard serial.isFinite, abs(serial) < 3_000_000 else { return String(serial) }
        let fraction = serial - serial.rounded(.down)
        // Serial 0 is 1899-12-30 (or 1904-01-01 in workbooks made on old Macs).
        let epoch = date1904 ? -2_082_844_800.0 : -2_209_161_600.0
        let date = Date(timeIntervalSince1970: epoch + (serial * 86400).rounded())
        let f = Self.dayFormatter
        f.dateFormat = serial < 1 ? "HH:mm:ss" : fraction < 1e-9 ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    private static func formatNumber(_ raw: String) -> String {
        guard let v = Double(raw), v.isFinite else { return raw }
        if v == v.rounded(), abs(v) < 1e15 { return String(Int64(v)) }
        // Trims the binary noise Excel writes, e.g. 0.30000000000000004.
        return String(format: "%.12g", v)
    }

    /// "BC12" -> zero-based column 54.
    private static func column(_ ref: String) -> Int? {
        var n = 0, any = false
        for u in ref.utf8 {
            guard u >= 65, u <= 90 else { break }
            n = n * 26 + Int(u - 64)
            any = true
            if n > 20000 { return nil }
        }
        return any ? n - 1 : nil
    }

    private func parseSheet(_ data: Data, into sheet: inout Sheet) {
        let sax = SAX()
        var rows: [[String]] = []
        var widest = 0, truncated = false
        var row: [String] = [], rowNumber = 0
        var col = 0, type = "", style = 0, value = "", capture = false, nextColumn = 0
        sax.start = { element, attrs in
            switch element {
            case "row":
                row = []
                nextColumn = 0
                rowNumber = Int(attrs["r"] ?? "") ?? rowNumber + 1
            case "c":
                col = attrs["r"].flatMap(Self.column) ?? nextColumn
                nextColumn = col + 1
                type = attrs["t"] ?? "n"
                style = Int(attrs["s"] ?? "") ?? 0
                value = ""
            case "v", "t":
                capture = true
            default:
                break
            }
        }
        sax.text = { if capture, value.utf8.count < 8000 { value += $0 } }
        sax.end = { [self] element in
            switch element {
            case "v", "t":
                capture = false
            case "c":
                guard col < Self.maxColumns, !value.isEmpty else { return }
                var shown = value
                switch type {
                case "s": shown = Int(value).flatMap { $0 >= 0 && $0 < shared.count ? shared[$0] : nil } ?? ""
                case "b": shown = value == "1" ? "TRUE" : "FALSE"
                case "str", "inlineStr", "e": break
                default:
                    if dateStyles.contains(style), let v = Double(value) {
                        shown = formatDate(v)
                    } else if percentStyles.contains(style), let v = Double(value) {
                        shown = Self.formatNumber(String(v * 100)) + "%"
                    } else {
                        shown = Self.formatNumber(value)
                    }
                }
                if row.count <= col { row.append(contentsOf: repeatElement("", count: col + 1 - row.count)) }
                row[col] = shown
                cellBudget -= 1
            case "row":
                guard rowNumber >= 1, rowNumber <= Self.maxRows, cellBudget > 0 else {
                    truncated = true
                    return sax.abort()
                }
                // Blank rows between data are kept so row numbers match Excel's.
                if rows.count < rowNumber - 1 {
                    cellBudget -= rowNumber - 1 - rows.count
                    rows.append(contentsOf: repeatElement([], count: rowNumber - 1 - rows.count))
                }
                if rows.count == rowNumber - 1 { rows.append(row) }
                widest = max(widest, row.count)
            default:
                break
            }
        }
        sax.parse(data)
        while let last = rows.last, last.isEmpty { rows.removeLast() }
        sheet.rows = rows
        sheet.columns = widest
        sheet.truncated = truncated
    }
}
