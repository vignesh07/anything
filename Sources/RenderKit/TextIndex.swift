import FastScan
import Foundation

/// Splits a mapped file into display rows without ever loading it.
///
/// A row ends at a newline, or after `maxRowBytes` so that a 1 GB single-line
/// file is still just rows. Only one checkpoint per `stride` rows is kept, so
/// 100 million lines cost about 2 MB of index.
///
/// The file is cut into segments that are scanned on all cores at once. Each
/// segment owns the lines that start inside it, so workers never need to agree
/// on anything; results are published in file order, which means the first
/// screen of a huge file is ready after the first segment, not the last.
public final class TextIndex {
    public static let maxRowBytes = 2000
    /// Threads used for indexing and search. `ANYTHING_THREADS` overrides it, so benchmarks
    /// can report per-core speed alongside the all-core figure.
    static let cores: Int = {
        let limit = ProcessInfo.processInfo.environment["ANYTHING_THREADS"].flatMap { Int($0) } ?? Int.max
        return max(1, min(ProcessInfo.processInfo.activeProcessorCount, limit))
    }()
    static let stride = 1024

    struct State {
        var offset: Int
        var line: Int
        var cont: Bool
        /// Lexer state at the start of the row; 0 when not highlighting.
        var lex: UInt8 = 0
    }

    struct Row {
        let start: Int
        let end: Int
        let line: Int
        let cont: Bool
    }

    private struct Segment {
        /// Offset of the first line that starts in this segment.
        let start: Int
        let rowBase: Int
        let lineBase: Int
        var rows: Int
        /// State before every `stride`-th row, with line numbers local to the segment.
        var checkpoints: [State]
    }

    let file: MappedFile
    let language: Language?
    private let lock = NSLock()
    private var segments: [Segment] = []
    private var rowCount = 0
    private var lineCount = 0
    private var indexed = 0
    private var done = false
    private var cancelled = false

    public convenience init(file: MappedFile) { self.init(file: file, language: nil) }

    init(file: MappedFile, language: Language?, segmentBytes: Int = 32 << 20) {
        self.file = file
        self.language = language
        // Colours that depend on earlier rows force a single in-order pass.
        let sequential = language?.stateful ?? false
        let thread = Thread { [self] in
            if sequential { buildSequential() } else { buildParallel(segmentBytes: max(64, segmentBytes)) }
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Where rows break when reading. `fs_index_segment` applies the same rule
    /// when indexing; the tests hold the two to exact agreement.
    @inline(__always)
    static func nextRow(_ base: UnsafePointer<UInt8>, _ size: Int, _ st: inout State) -> Row {
        let p = st.offset, line = st.line, cont = st.cont
        let searchEnd = min(p + maxRowBytes + 1, size)
        if let hit = memchr(base + p, 0x0A, searchEnd - p) {
            let q = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
            var end = q
            if end > p && base[end - 1] == 0x0D { end -= 1 }
            st.offset = q + 1
            st.line = line + 1
            st.cont = false
            return Row(start: p, end: end, line: line, cont: cont)
        }
        if size - p <= maxRowBytes {
            st.offset = size
            st.line = line + 1
            st.cont = false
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
        st.offset = cut
        st.cont = true
        return Row(start: p, end: cut, line: line, cont: cont)
    }

    /// Advances past one row, carrying lexer state across it when the language needs that.
    @inline(__always)
    private func advance(_ st: inout State) -> Row {
        let row = Self.nextRow(file.base, file.size, &st)
        if let language, language.stateful {
            let bytes = UnsafeBufferPointer(start: file.base + row.start, count: row.end - row.start)
            Lexer.lex(bytes, language, lineStart: !row.cont, state: &st.lex, emit: nil)
        }
        return row
    }

    // MARK: Building

    private func buildSequential() {
        let size = file.size
        var st = State(offset: 0, line: 1, cont: false)
        var n = 0, lastLine = 0
        var pending: [State] = []
        func publish(final: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if segments.isEmpty {
                segments.append(Segment(start: 0, rowBase: 0, lineBase: 0, rows: 0, checkpoints: []))
            }
            segments[0].checkpoints.append(contentsOf: pending)
            segments[0].rows = n
            rowCount = n
            lineCount = lastLine
            indexed = st.offset
            done = final
            return cancelled
        }
        while st.offset < size {
            if n % Self.stride == 0 { pending.append(st) }
            lastLine = advance(&st).line
            n += 1
            if n % 65536 == 0 {
                if publish(final: false) { return }
                pending.removeAll(keepingCapacity: true)
            }
        }
        _ = publish(final: true)
    }

    private struct Scanned {
        let start: Int
        let rows: Int
        let lines: Int
        let checkpoints: [State]
    }

    /// The first segment is small so the first screen of a file never waits for 32 MB to be
    /// read (which matters from a cold disk, where every worker is competing for it).
    private static let firstSegmentBytes = 256 << 10

    private func bounds(_ i: Int, _ segmentBytes: Int) -> (start: Int, limit: Int) {
        let first = min(segmentBytes, Self.firstSegmentBytes)
        if i == 0 { return (0, min(file.size, first)) }
        let start = first + (i - 1) * segmentBytes
        return (min(start, file.size), min(file.size, start + segmentBytes))
    }

    private func scan(segment i: Int, segmentBytes: Int) -> Scanned? {
        let base = file.base, size = file.size
        let (segStart, limit) = bounds(i, segmentBytes)
        var start = 0
        if i > 0 {
            // The first line starting in this segment follows the first newline at
            // or after the byte before it. Looking only as far as the segment's own
            // end keeps a newline-free file linear instead of quadratic.
            guard let hit = memchr(base + segStart - 1, 0x0A, limit - segStart + 1) else {
                return Scanned(start: segStart, rows: 0, lines: 0, checkpoints: [])
            }
            start = base.distance(to: hit.assumingMemoryBound(to: UInt8.self)) + 1
            if start >= limit { return Scanned(start: segStart, rows: 0, lines: 0, checkpoints: []) }
        }
        var out = fs_segment()
        guard fs_index_segment(base, size, start, limit, Self.maxRowBytes, Self.stride, &out) == 0 else { return nil }
        defer { fs_free(out.checkpoints) }
        let checkpoints = UnsafeBufferPointer(start: out.checkpoints, count: out.count).map {
            State(offset: Int($0.offset), line: Int($0.line), cont: $0.cont != 0)
        }
        return Scanned(start: start, rows: Int(out.rows), lines: Int(out.lines), checkpoints: checkpoints)
    }

    private func buildParallel(segmentBytes: Int) {
        let size = file.size
        let first = min(segmentBytes, Self.firstSegmentBytes)
        let count = size <= first ? 1 : 1 + (size - first + segmentBytes - 1) / segmentBytes
        var next = 0, published = 0
        var finished: [Int: Scanned] = [:]
        var failed = false
        let group = DispatchGroup()
        let workers = max(1, min(Self.cores, count))
        for _ in 0..<workers {
            group.enter()
            let worker = Thread { [self] in
                defer { group.leave() }
                while true {
                    lock.lock()
                    let i = next
                    next += 1
                    let stop = cancelled || failed || i >= count
                    lock.unlock()
                    if stop { return }
                    let result = scan(segment: i, segmentBytes: segmentBytes)
                    lock.lock()
                    if let result { finished[i] = result } else { failed = true }
                    // Publish every segment whose predecessors are all in.
                    while let ready = finished.removeValue(forKey: published) {
                        if ready.rows > 0 {
                            segments.append(Segment(start: ready.start, rowBase: rowCount, lineBase: lineCount,
                                                    rows: ready.rows, checkpoints: ready.checkpoints))
                            rowCount += ready.rows
                            lineCount += ready.lines
                        }
                        published += 1
                        indexed = bounds(published, segmentBytes).start
                    }
                    lock.unlock()
                }
            }
            worker.qualityOfService = .userInitiated
            worker.start()
        }
        group.wait()
        lock.lock()
        if !failed { indexed = size }
        done = true
        lock.unlock()
    }

    // MARK: Reading

    public func status() -> (rows: Int, lines: Int, indexed: Int, done: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (rowCount, lineCount, indexed, done)
    }

    /// The nearest checkpoint at or before a row. Call with the lock held.
    private func checkpoint(beforeRow r: Int) -> (state: State, row: Int) {
        var lo = 0, hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segments[mid].rowBase <= r { lo = mid } else { hi = mid - 1 }
        }
        let seg = segments[lo]
        let k = min((r - seg.rowBase) / Self.stride, seg.checkpoints.count - 1)
        var st = seg.checkpoints[k]
        st.line += seg.lineBase
        return (st, seg.rowBase + k * Self.stride)
    }

    /// Rows plus colour spans. Spans are UInt16s: per row a count, then
    /// (start, length, token) triples in UTF-16 units of that row's string.
    public func rows(start: Int, count: Int) -> (rows: [String], lines: [Int], spans: [UInt16]) {
        lock.lock()
        let total = rowCount
        guard start >= 0, start < total, count > 0, !segments.isEmpty else {
            lock.unlock()
            return ([], [], [])
        }
        var (st, at) = checkpoint(beforeRow: start)
        lock.unlock()
        for _ in 0..<(start - at) { _ = advance(&st) }
        let n = min(count, total - start)
        var out: [String] = [], lines: [Int] = [], spans: [UInt16] = []
        out.reserveCapacity(n)
        lines.reserveCapacity(n)
        for _ in 0..<n {
            var lex = st.lex
            let r = advance(&st)
            let text = Self.decode(file.base + r.start, r.end - r.start)
            out.append(text)
            lines.append(r.cont ? 0 : r.line)
            guard let language else { continue }
            let countAt = spans.count
            spans.append(0)
            let units = Array(text.utf16)
            Lexer.lex(units, language, lineStart: !r.cont, state: &lex) { at, length, tok in
                guard length > 0, at + length <= units.count else { return }
                spans.append(contentsOf: [UInt16(at), UInt16(length), tok.rawValue])
                spans[countAt] += 1
            }
        }
        return (out, lines, spans)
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
            usleep(1000)
        }
        lock.lock()
        guard !segments.isEmpty else {
            lock.unlock()
            return nil
        }
        var lo = 0, hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segments[mid].start <= target { lo = mid } else { hi = mid - 1 }
        }
        let seg = segments[lo]
        var a = 0, b = seg.checkpoints.count - 1
        while a < b {
            let mid = (a + b + 1) / 2
            if seg.checkpoints[mid].offset <= target { a = mid } else { b = mid - 1 }
        }
        var st = seg.checkpoints[a]
        st.line += seg.lineBase
        let total = rowCount
        lock.unlock()
        var r = seg.rowBase + a * Self.stride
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

/// ASCII-case-insensitive search over the whole file, vectorised and spread
/// across cores. The first chunk is searched alone because most searches find
/// something nearby; only a long miss is worth waking every core for.
enum ByteSearch {
    static let chunk = 8 << 20
    static let window = 1 << 20

    @inline(__always)
    static func fold(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? b | 0x20 : b }

    /// Forwards: first match at or after `from`. Backwards: last match starting
    /// at or before `from`.
    static func find(_ base: UnsafePointer<UInt8>, _ size: Int, needle: [UInt8], from: Int,
                     backwards: Bool, cancelled: () -> Bool) -> Int? {
        let n = needle.count
        guard n > 0, n <= size else { return nil }
        let last = size - n
        let folded = needle.map(fold)
        return folded.withUnsafeBufferPointer { nd -> Int? in
            /// First match starting in [a, b), or nil.
            func scan(_ a: Int, _ b: Int) -> Int? {
                let r = fs_find(base, size, nd.baseAddress, n, a, b, 1)
                return r < 0 || r > last ? nil : r
            }
            if backwards {
                var hi = min(from, last) + 1
                while hi > 0 {
                    if cancelled() { return nil }
                    let lo = max(0, hi - window)
                    var best: Int?
                    var a = lo
                    while a < hi, let r = scan(a, hi) {
                        best = r
                        a = r + 1
                    }
                    if let best { return best }
                    hi = lo
                }
                return nil
            }
            var a = max(0, from)
            guard a <= last else { return nil }
            if let r = scan(a, a + chunk) { return r }
            a += chunk
            let workers = TextIndex.cores
            var results = [Int](repeating: -1, count: workers)
            while a <= last {
                if cancelled() { return nil }
                let waveStart = a
                results.withUnsafeMutableBufferPointer { out in
                    DispatchQueue.concurrentPerform(iterations: workers) { k in
                        let s = waveStart + k * chunk
                        out[k] = s <= last ? (scan(s, s + chunk) ?? -1) : -1
                    }
                }
                // Chunks are in file order, so the first hit is the earliest match.
                if let r = results.first(where: { $0 >= 0 }) { return r }
                a += workers * chunk
            }
            return nil
        }
    }
}
