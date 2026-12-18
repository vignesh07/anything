import Foundation

/// Splits a mapped file into display rows without ever loading it.
///
/// A row ends at a newline, or after `maxRowBytes` so that a 1 GB single-line
/// file is still just rows. Only one checkpoint per `stride` rows is kept, so
/// 100 million lines cost about 2 MB of index.
public final class TextIndex {
    public static let maxRowBytes = 2000
    static let stride = 1024

    struct State {
        var offset: Int
        var line: Int
        var cont: Bool
    }

    struct Row {
        let start: Int
        let end: Int
        let line: Int
        let cont: Bool
    }

    let file: MappedFile
    private let lock = NSLock()
    private var checkpoints: [State] = []
    private var rowCount = 0
    private var lineCount = 0
    private var indexed = 0
    private var done = false
    private var cancelled = false

    public init(file: MappedFile) {
        self.file = file
        let thread = Thread { [self] in build() }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// The single definition of where rows break; used for indexing and reading.
    @inline(__always)
    static func nextRow(_ base: UnsafePointer<UInt8>, _ size: Int, _ st: inout State) -> Row {
        let p = st.offset, line = st.line, cont = st.cont
        let searchEnd = min(p + maxRowBytes + 1, size)
        if let hit = memchr(base + p, 0x0A, searchEnd - p) {
            let q = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
            var end = q
            if end > p && base[end - 1] == 0x0D { end -= 1 }
            st = State(offset: q + 1, line: line + 1, cont: false)
            return Row(start: p, end: end, line: line, cont: cont)
        }
        if size - p <= maxRowBytes {
            st = State(offset: size, line: line + 1, cont: false)
            return Row(start: p, end: size, line: line, cont: cont)
        }
        // Forced break: back off so a UTF-8 sequence is never cut in half.
        var cut = p + maxRowBytes
        var back = 0
        while back < 3 && (base[cut] & 0xC0) == 0x80 {
            cut -= 1
            back += 1
        }
        if back == 3 && (base[cut] & 0xC0) == 0x80 { cut = p + maxRowBytes }
        st = State(offset: cut, line: line, cont: true)
        return Row(start: p, end: cut, line: line, cont: cont)
    }

    private func build() {
        let base = file.base, size = file.size
        var st = State(offset: 0, line: 1, cont: false)
        var n = 0, lastLine = 0
        var pending: [State] = []
        func publish(final: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            checkpoints.append(contentsOf: pending)
            rowCount = n
            lineCount = lastLine
            indexed = st.offset
            done = final
            return cancelled
        }
        while st.offset < size {
            if n % Self.stride == 0 { pending.append(st) }
            lastLine = Self.nextRow(base, size, &st).line
            n += 1
            if n % 65536 == 0 {
                if publish(final: false) { return }
                pending.removeAll(keepingCapacity: true)
            }
        }
        _ = publish(final: true)
    }

    public func status() -> (rows: Int, lines: Int, indexed: Int, done: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (rowCount, lineCount, indexed, done)
    }

    public func rows(start: Int, count: Int) -> (rows: [String], lines: [Int]) {
        lock.lock()
        let total = rowCount
        guard start >= 0, start < total, count > 0 else {
            lock.unlock()
            return ([], [])
        }
        var st = checkpoints[start / Self.stride]
        lock.unlock()
        let base = file.base, size = file.size
        for _ in 0..<(start % Self.stride) { _ = Self.nextRow(base, size, &st) }
        let n = min(count, total - start)
        var out: [String] = [], lines: [Int] = []
        out.reserveCapacity(n)
        lines.reserveCapacity(n)
        for _ in 0..<n {
            let r = Self.nextRow(base, size, &st)
            out.append(Self.decode(base + r.start, r.end - r.start))
            lines.append(r.cont ? 0 : r.line)
        }
        return (out, lines)
    }

    /// Finds the row containing a byte offset, waiting for the indexer if needed.
    public func row(containing target: Int) -> (row: Int, start: Int)? {
        let size = file.size
        guard size > 0 else { return nil }
        let target = min(max(0, target), size - 1)
        while true {
            lock.lock()
            let ready = done || indexed > target
            let stop = cancelled
            lock.unlock()
            if ready { break }
            if stop { return nil }
            usleep(2000)
        }
        lock.lock()
        var lo = 0, hi = checkpoints.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if checkpoints[mid].offset <= target { lo = mid } else { hi = mid - 1 }
        }
        guard !checkpoints.isEmpty else {
            lock.unlock()
            return nil
        }
        var st = checkpoints[lo]
        let total = rowCount
        lock.unlock()
        var r = lo * Self.stride
        while r < total {
            let row = Self.nextRow(file.base, size, &st)
            if st.offset > target { return (r, row.start) }
            r += 1
        }
        return nil
    }

    /// Lossy UTF-8 decode. Control characters become visible "control pictures"
    /// so nothing in the file can steer the terminal-like text view.
    static func decode(_ p: UnsafePointer<UInt8>, _ n: Int) -> String {
        let buf = UnsafeBufferPointer(start: p, count: n)
        var dirty = false
        for b in buf where (b < 0x20 && b != 9) || b == 0x7F {
            dirty = true
            break
        }
        if !dirty { return String(decoding: buf, as: UTF8.self) }
        var out: [UInt8] = []
        out.reserveCapacity(n + 32)
        for b in buf {
            if b < 0x20 && b != 9 {
                out.append(contentsOf: [0xE2, 0x90, 0x80 + b])
            } else if b == 0x7F {
                out.append(contentsOf: [0xE2, 0x90, 0xA1])
            } else {
                out.append(b)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

enum ByteSearch {
    @inline(__always)
    static func fold(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? b | 0x20 : b }

    /// ASCII-case-insensitive search. Forwards: first match at or after `from`.
    /// Backwards: last match starting at or before `from`.
    static func find(_ base: UnsafePointer<UInt8>, _ size: Int, needle: [UInt8], from: Int,
                     backwards: Bool, cancelled: () -> Bool) -> Int? {
        let n = needle.count
        guard n > 0, n <= size else { return nil }
        let folded = needle.map(fold)
        let f0 = folded[0]
        let last = size - n
        return folded.withUnsafeBufferPointer { nd -> Int? in
            @inline(__always) func matches(_ i: Int) -> Bool {
                guard fold(base[i]) == f0 else { return false }
                var k = 1
                while k < n {
                    if fold(base[i + k]) != nd[k] { return false }
                    k += 1
                }
                return true
            }
            if backwards {
                var i = min(from, last)
                while i >= 0 {
                    if matches(i) { return i }
                    if i & 0xFFFFF == 0, cancelled() { return nil }
                    i -= 1
                }
            } else {
                var i = max(0, from)
                while i <= last {
                    if matches(i) { return i }
                    if i & 0xFFFFF == 0, cancelled() { return nil }
                    i += 1
                }
            }
            return nil
        }
    }
}
