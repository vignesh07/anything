import Foundation
import Shared

/// Lists a tar archive by walking its 512-byte headers. Nothing is extracted.
enum Tar {
    static func entries(_ f: MappedFile) -> [ArchiveEntry] {
        func field(_ at: Int, _ length: Int) -> String {
            guard at + length <= f.size else { return "" }
            let bytes = UnsafeBufferPointer(start: f.base + at, count: length)
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        var out: [ArchiveEntry] = []
        var p = 0
        var longName: String?
        while p + 512 <= f.size, out.count < Zip.maxEntries {
            let name = field(p, 100)
            if name.isEmpty { break }
            let size = Int(field(p + 124, 12).trimmingCharacters(in: .whitespaces), radix: 8) ?? 0
            guard size >= 0, size <= f.size else { break }
            let type = f.base[p + 156]
            let data = p + 512
            if type == 0x4C {
                // GNU long name: the real name is this entry's contents.
                longName = field(data, min(size, 4096))
            } else if type == 0x78 {
                // pax extended header: "LENGTH key=value\n" records; `path` carries a long name.
                let text = field(data, min(size, 65536))
                for record in text.split(separator: "\n") {
                    if let space = record.firstIndex(of: " "), record[record.index(after: space)...].hasPrefix("path=") {
                        longName = String(record[record.index(after: space)...].dropFirst(5))
                    }
                }
            } else if type != 0x67 {
                let prefix = field(p + 345, 155)
                let full = longName ?? (prefix.isEmpty ? name : prefix + "/" + name)
                longName = nil
                let seconds = TimeInterval(Int(field(p + 136, 12).trimmingCharacters(in: .whitespaces), radix: 8) ?? 0)
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd HH:mm"
                out.append(ArchiveEntry(name: full, size: Int64(size), compressedSize: Int64(size),
                                        modified: formatter.string(from: Date(timeIntervalSince1970: seconds)),
                                        isDirectory: type == 0x35 || full.hasSuffix("/")))
            }
            p = data + (size + 511) / 512 * 512
        }
        return out
    }
}

/// Turns files into forms the existing views already read.
enum Conversions {
    static let limit = 128 << 20

    /// UTF-16 text re-encoded as UTF-8, so the text view can index it like any other file.
    static func utf8(fromUTF16 f: MappedFile) -> MappedFile? {
        guard f.size <= limit, f.size >= 2,
              let s = String(data: f.data(offset: 0, count: f.size), encoding: .utf16) else { return nil }
        return MappedFile(copying: Data(s.utf8))
    }

    /// Classic Mac text ends lines with a lone carriage return. Returns a copy using
    /// newlines if the file uses carriage returns and no newlines at all.
    static func normalizingCarriageReturns(_ f: MappedFile) -> MappedFile? {
        guard f.size <= limit, f.size > 0 else { return nil }
        let sample = UnsafeBufferPointer(start: f.base, count: min(f.size, 1 << 20))
        guard sample.contains(0x0D), !sample.contains(0x0A) else { return nil }
        var data = f.data(offset: 0, count: f.size)
        data.withUnsafeMutableBytes { bytes in
            for i in 0..<bytes.count where bytes[i] == 0x0D { bytes[i] = 0x0A }
        }
        return MappedFile(copying: data)
    }

    /// A property list (binary or XML) expressed as JSON, for the tree view.
    static func json(fromPropertyList f: MappedFile) -> MappedFile? {
        guard f.size <= 32 << 20,
              let plist = try? PropertyListSerialization.propertyList(from: f.data(offset: 0, count: f.size), format: nil) else { return nil }
        func convert(_ value: Any, _ depth: Int) -> Any {
            guard depth < 200 else { return "…" }
            switch value {
            case let d as [String: Any]: return d.mapValues { convert($0, depth + 1) }
            case let a as [Any]: return a.map { convert($0, depth + 1) }
            case let date as Date: return ISO8601DateFormatter().string(from: date)
            case let data as Data:
                return "<\(data.count) bytes> " + data.prefix(24).map { String(format: "%02x", $0) }.joined() + (data.count > 24 ? "…" : "")
            case let n as NSNumber:
                // Keep true/false as booleans; a plain cast would turn them into 1 and 0.
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
                return n.doubleValue.isFinite ? n : "\(n)"
            case let s as String: return s
            default: return "\(value)"
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: convert(plist, 0), options: [.fragmentsAllowed, .sortedKeys]) else { return nil }
        return MappedFile(copying: data)
    }
}
