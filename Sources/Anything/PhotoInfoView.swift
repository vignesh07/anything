import AppKit
import Shared

/// What a picture says about how it was taken, as rows to show. The values come from the file by
/// way of the renderer, so nothing in them is believed: text is stripped to something that can
/// only be read, and a number outside what a camera could mean is left out.
enum PhotoFacts {
    typealias Row = (label: String, value: String)

    /// Printable text of a sane length. Control and formatting characters could reorder or hide what is shown.
    static func clean(_ text: String?, limit: Int = 64) -> String? {
        guard let text else { return nil }
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            // Something that broke a line or moved the cursor stood between two words.
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator: kept.append(" ")
            case .format, .surrogate, .privateUse, .unassigned: continue
            default: kept.append(scalar)
            }
        }
        let joined = String(kept).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return joined.isEmpty ? nil : String(joined.prefix(limit))
    }

    private static func within(_ value: Double?, _ range: ClosedRange<Double>) -> Double? {
        guard let value, value.isFinite, range.contains(value) else { return nil }
        return value
    }

    private static func trimmed(_ value: Double, _ places: Int) -> String {
        var text = String(format: "%.\(places)f", value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    static func exposure(_ seconds: Double) -> String {
        if seconds >= 0.4 { return "\(trimmed(seconds, 1)) s" }
        return "1/\(Int((1 / seconds).rounded())) s"
    }

    /// "2016:08:03 14:22:10", the only form a camera writes, as a date in the reader's own style.
    static func taken(_ text: String?) -> String? {
        guard let text, text.utf8.count == 19 else { return nil }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
        guard let date = parser.date(from: text) else { return nil }
        let shown = DateFormatter()
        shown.dateStyle = .medium
        shown.timeStyle = .short
        return shown.string(from: date)
    }

    static func rows(_ info: PhotoInfo, width: Int, height: Int, bytes: Int64) -> [Row] {
        var rows: [Row] = []
        let maker = clean(info.maker), model = clean(info.model)
        if let model {
            // "NIKON CORPORATION" and "NIKON D3300" say Nikon twice.
            let first = maker?.split(separator: " ").first.map(String.init) ?? ""
            let repeats = !first.isEmpty && model.lowercased().hasPrefix(first.lowercased())
            rows.append(("Camera", repeats || maker == nil ? model : "\(maker!) \(model)"))
        } else if let maker {
            rows.append(("Camera", maker))
        }
        if let lens = clean(info.lens) { rows.append(("Lens", lens)) }
        if let taken = taken(info.taken) { rows.append(("Taken", taken)) }
        var settings: [String] = []
        if let seconds = within(info.exposure, 0.000_001...86_400) { settings.append(exposure(seconds)) }
        if let stop = within(info.aperture, 0.5...128) { settings.append("ƒ/\(trimmed(stop, 1))") }
        if let iso = info.iso, (1...10_000_000).contains(iso) { settings.append("ISO \(iso)") }
        if !settings.isEmpty { rows.append(("Exposure", settings.joined(separator: "  ·  "))) }
        if let focal = within(info.focalLength, 0.1...10_000) {
            let film = within(info.focalLength35, 1...10_000).map { $0.rounded() }
            let same = film.map { abs($0 - focal) < 0.5 } ?? true
            rows.append(("Focal length", "\(trimmed(focal, 1)) mm" + (same ? "" : "  (\(Int(film!)) mm on 35 mm)")))
        }
        if let fired = info.flashFired { rows.append(("Flash", fired ? "Fired" : "Off")) }
        if width > 0, height > 0 {
            let megapixels = Double(width) * Double(height) / 1_000_000
            rows.append(("Size", "\(width) × \(height)" + (megapixels >= 0.95 ? "  ·  \(trimmed(megapixels, 1)) MP" : "")))
        }
        if bytes > 0 { rows.append(("File", byteString(bytes))) }
        if let profile = clean(info.profile) { rows.append(("Colour", profile)) }
        if let bits = info.bitsPerChannel, (1...64).contains(bits), bits != 8 { rows.append(("Depth", "\(bits) bits a channel")) }
        if let latitude = within(info.latitude, -90...90), let longitude = within(info.longitude, -180...180) {
            rows.append(("Place", String(format: "%.5f° %@, %.5f° %@", abs(latitude), latitude < 0 ? "S" : "N", abs(longitude), longitude < 0 ? "W" : "E")))
        }
        if let altitude = within(info.altitude, -11_000...100_000) { rows.append(("Altitude", "\(Int(altitude.rounded())) m")) }
        if let software = clean(info.software) { rows.append(("Software", software)) }
        return rows
    }
}

/// The panel beside a photo: one fact to a row, the label small above its value.
final class PhotoInfoView: NSView {
    static let width: CGFloat = 248
    var rows: [PhotoFacts.Row] = [] { didSet { needsDisplay = true } }
    /// True until the facts have been read: nothing is claimed about a photo not yet opened.
    var pending = true { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor.tertiaryLabelColor]
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let value: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
        let inset: CGFloat = 16, wide = bounds.width - inset * 2
        var y: CGFloat = 16
        if rows.isEmpty, pending { return }
        if rows.isEmpty {
            ("No information in this picture" as NSString).draw(
                in: NSRect(x: inset, y: y, width: wide, height: 40),
                withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
            return
        }
        for row in rows {
            (row.label.uppercased() as NSString).draw(at: NSPoint(x: inset, y: y), withAttributes: label.merging([.kern: 0.4]) { $1 })
            y += 15
            let text = row.value as NSString
            let size = text.boundingRect(with: NSSize(width: wide, height: 200), options: [.usesLineFragmentOrigin], attributes: value)
            text.draw(with: NSRect(x: inset, y: y, width: wide, height: ceil(size.height)), options: [.usesLineFragmentOrigin], attributes: value)
            y += ceil(size.height) + 13
            if y > bounds.height { break }
        }
    }
}
