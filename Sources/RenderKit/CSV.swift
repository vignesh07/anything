import Foundation

/// Tabular text of any size. Like the line index, it keeps one checkpoint per
/// `stride` records and parses rows only when they are asked for. A record can
/// span lines when a quoted field contains a newline.
final class CSVIndex {
    static let stride = 256
    /// A record this long means an unbalanced quote; it is ended at the next newline.
    static let maxRecordBytes = 1 << 20
    static let maxFields = 2000

    let file: MappedFile
    let delimiter: UInt8
    private let lock = NSLock()
    private var checkpoints: [Int] = []
    private var count = 0
    private var columns = 0
    private var done = false
    private var cancelled = false

    init(file: MappedFile, name: String) {
        self.file = file
        let ext = (name as NSString).pathExtension.lowercased()
        delimiter = ext == "tsv" || ext == "tab" ? 9 : Self.sniffDelimiter(file)
        let thread = Thread { [self] in build() }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// The separator that appears most, outside quotes, in the first few lines.
    static func sniffDelimiter(_ f: MappedFile) -> UInt8 {
        let candidates: [UInt8] = [0x2C, 0x09, 0x3B, 0x7C]
        var counts = [Int](repeating: 0, count: 4)
        var quoted = false, lines = 0
        for i in 0..<min(f.size, 65536) {
            let b = f.base[i]
            if b == 0x22 { quoted.toggle() }
            if quoted { continue }
            if b == 0x0A {
                lines += 1
                if lines >= 20 { break }
            }
            if let k = candidates.firstIndex(of: b) { counts[k] += 1 }
        }
        return candidates[counts.firstIndex(of: counts.max() ?? 0) ?? 0]
    }

    /// End of the record starting at `p`: the offset just past its newline.
    /// Every quote flips the state, which is right even for doubled quotes.
    @inline(__always)
    private func recordEnd(_ p: Int, fields: inout Int) -> Int {
        let base = file.base, size = file.size
        var quoted = false
        var i = p
        fields = 1
        while i < size {
            let b = base[i]
            if b == 0x22 {
                quoted.toggle()
            } else if b == 0x0A, !quoted || i - p > Self.maxRecordBytes {
                return i + 1
            } else if b == delimiter, !quoted {
                fields += 1
            }
            i += 1
        }
        return size
    }

    private func build() {
        let size = file.size
        var p = 0, n = 0, widest = 0
        var pending: [Int] = []
        func publish(final: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            checkpoints.append(contentsOf: pending)
            count = n
            columns = widest
            done = final
            return cancelled
        }
        while p < size {
            if n % Self.stride == 0 { pending.append(p) }
            var fields = 0
            p = recordEnd(p, fields: &fields)
            if n < 20_000 { widest = max(widest, min(fields, Self.maxFields)) }
            n += 1
            if n % 32768 == 0 {
                if publish(final: false) { return }
                pending.removeAll(keepingCapacity: true)
            }
        }
        _ = publish(final: true)
    }

    func status() -> (rows: Int, columns: Int, done: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (count, columns, done)
    }

    func rows(start: Int, count wanted: Int) -> [[String]] {
        lock.lock()
        let total = count
        guard start >= 0, start < total, wanted > 0 else {
            lock.unlock()
            return []
        }
        var p = checkpoints[start / Self.stride]
        lock.unlock()
        var ignored = 0
        for _ in 0..<(start % Self.stride) { p = recordEnd(p, fields: &ignored) }
        var out: [[String]] = []
        for _ in 0..<min(wanted, total - start) {
            let end = recordEnd(p, fields: &ignored)
            out.append(parse(p, end))
            p = end
        }
        return out
    }

    /// Splits one record into fields, unquoting as it goes.
    private func parse(_ start: Int, _ end: Int) -> [String] {
        let base = file.base
        var stop = end
        if stop > start, base[stop - 1] == 0x0A { stop -= 1 }
        if stop > start, base[stop - 1] == 0x0D { stop -= 1 }
        var fields: [String] = []
        var i = start
        while i <= stop, fields.count < Self.maxFields {
            var bytes: [UInt8] = []
            if i < stop, base[i] == 0x22 {
                i += 1
                while i < stop {
                    if base[i] == 0x22 {
                        if i + 1 < stop, base[i + 1] == 0x22 {
                            bytes.append(0x22)
                            i += 2
                            continue
                        }
                        i += 1
                        break
                    }
                    if bytes.count < 4000 { bytes.append(base[i]) }
                    i += 1
                }
                while i < stop, base[i] != delimiter { i += 1 }
            } else {
                let from = i
                while i < stop, base[i] != delimiter { i += 1 }
                bytes = Array(UnsafeBufferPointer(start: base + from, count: min(i - from, 4000)))
            }
            // Newlines inside a cell would break the grid; show them as spaces.
            for k in bytes.indices where bytes[k] == 0x0A || bytes[k] == 0x0D { bytes[k] = 0x20 }
            fields.append(bytes.withUnsafeBufferPointer { TextIndex.decode($0.baseAddress ?? base, $0.count) })
            i += 1
        }
        return fields
    }
}
