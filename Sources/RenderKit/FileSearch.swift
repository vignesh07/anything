import Foundation
import Shared

/// Looks for some text in one file and keeps nothing afterwards: for searching every file under
/// a folder, most of which nobody will open. Only files that read as text are searched; a match
/// in a picture's bytes would mean nothing to anyone.
public enum FileSearch {
    /// Takes ownership of `fd`. Matching ignores the case of ASCII letters. At most `limit`
    /// matches are described, each by its line number and the line it is on, cut to a readable
    /// length; `count` is how many there were, up to a hundred times that.
    public static func search(fd: Int32, needle: String, limit: Int) -> FileMatches {
        var found = FileMatches()
        guard let file = try? MappedFile(fd: fd), file.size > 0 else { return found }
        let wanted = Array(needle.utf8)
        guard !wanted.isEmpty, wanted.count <= 1024, Sniffer.sniff(file, name: "").kind == "text" else { return found }
        let base = file.base, size = file.size
        let ceiling = max(1, limit) * 100
        var from = 0, line = 1, counted = 0
        while found.count < ceiling, let at = ByteSearch.find(base, size, needle: wanted, from: from, backwards: false, cancelled: { false }) {
            found.count += 1
            if found.matches.count < limit {
                // Lines are counted only as far as matches that will be shown: counting to the end of a huge file would cost more than the search.
                var i = counted
                while i < at {
                    guard let next = memchr(base + i, 0x0A, at - i) else { break }
                    line += 1
                    i = base.distance(to: next.assumingMemoryBound(to: UInt8.self)) + 1
                }
                counted = at
                var start = at
                while start > 0, base[start - 1] != 0x0A, at - start < 120 { start -= 1 }
                var end = at + wanted.count
                while end < size, base[end] != 0x0A, base[end] != 0x0D, end - start < 240 { end += 1 }
                let text = String(decoding: UnsafeBufferPointer(start: base + start, count: end - start), as: UTF8.self)
                found.matches.append(.init(line: line, text: text.trimmingCharacters(in: .whitespaces)))
            }
            from = at + wanted.count
            if from >= size { break }
        }
        return found
    }
}
