import Foundation
import Shared

/// A flat index of every value in a JSON document, built in one pass. Values
/// are never copied out: each node records where it sits in the mapped file and
/// how to reach its first child and next sibling. The tree view asks for a few
/// children at a time, so even a document with a million entries opens at once.
final class JSONTape {
    static let maxBytes = 64 << 20
    static let maxNodes = 2_000_000
    static let maxDepth = 256
    private static let none = UInt32.max

    private struct Node {
        var kind: UInt8
        var keyStart: UInt32
        var keyLength: UInt32
        var start: UInt32
        var end: UInt32
        var firstChild: UInt32
        var next: UInt32
        var count: UInt32
    }

    private var nodes = ContiguousArray<Node>()
    private let file: MappedFile
    private var i = 0

    /// Fails for anything that is not exactly one well-formed JSON value.
    init?(file: MappedFile) {
        guard file.size > 0, file.size <= Self.maxBytes else { return nil }
        self.file = file
        guard value(depth: 0, keyStart: 0, keyLength: 0) != nil else { return nil }
        skipSpace()
        guard i == file.size else { return nil }
    }

    @inline(__always)
    private func skipSpace() {
        let b = file.base, n = file.size
        // A UTF-8 byte-order mark may precede the document.
        if i == 0, n >= 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF { i = 3 }
        while i < n {
            if b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 {
                i += 1
            } else if b[i] == 0x2F, i + 1 < n, b[i + 1] == 0x2F {
                // Config files are often JSON with comments; skip them rather than refuse the file.
                while i < n, b[i] != 0x0A { i += 1 }
            } else if b[i] == 0x2F, i + 1 < n, b[i + 1] == 0x2A {
                i += 2
                while i + 1 < n, !(b[i] == 0x2A && b[i + 1] == 0x2F) { i += 1 }
                i = min(n, i + 2)
            } else {
                break
            }
        }
    }

    private func skipString() -> Bool {
        let b = file.base, n = file.size
        i += 1
        while i < n {
            if b[i] == 0x5C {
                i += 2
            } else if b[i] == 0x22 {
                i += 1
                return true
            } else {
                i += 1
            }
        }
        return false
    }

    private func add(_ kind: UInt8, _ keyStart: Int, _ keyLength: Int) -> Int? {
        guard nodes.count < Self.maxNodes else { return nil }
        nodes.append(Node(kind: kind, keyStart: UInt32(keyStart), keyLength: UInt32(keyLength), start: UInt32(i),
                          end: 0, firstChild: Self.none, next: Self.none, count: 0))
        return nodes.count - 1
    }

    private func value(depth: Int, keyStart: Int, keyLength: Int) -> Int? {
        let b = file.base, n = file.size
        skipSpace()
        guard i < n, depth < Self.maxDepth else { return nil }
        let c = b[i]
        if c == 0x7B || c == 0x5B {
            let isObject = c == 0x7B
            let close: UInt8 = isObject ? 0x7D : 0x5D
            guard let node = add(isObject ? 0 : 1, keyStart, keyLength) else { return nil }
            i += 1
            skipSpace()
            var last = -1
            if i < n, b[i] == close {
                i += 1
            } else {
                while true {
                    var ks = 0, kl = 0
                    if isObject {
                        skipSpace()
                        guard i < n, b[i] == 0x22 else { return nil }
                        ks = i
                        guard skipString() else { return nil }
                        kl = i - ks
                        skipSpace()
                        guard i < n, b[i] == 0x3A else { return nil }
                        i += 1
                    }
                    guard let child = value(depth: depth + 1, keyStart: ks, keyLength: kl) else { return nil }
                    if last < 0 { nodes[node].firstChild = UInt32(child) } else { nodes[last].next = UInt32(child) }
                    last = child
                    nodes[node].count += 1
                    skipSpace()
                    guard i < n else { return nil }
                    if b[i] == 0x2C {
                        i += 1
                    } else if b[i] == close {
                        i += 1
                        break
                    } else {
                        return nil
                    }
                }
            }
            nodes[node].end = UInt32(i)
            return node
        }
        if c == 0x22 {
            guard let node = add(2, keyStart, keyLength), skipString() else { return nil }
            nodes[node].end = UInt32(i)
            return node
        }
        if c == 0x2D || (c >= 0x30 && c <= 0x39) {
            guard let node = add(3, keyStart, keyLength) else { return nil }
            i += 1
            while i < n, (b[i] >= 0x30 && b[i] <= 0x39) || b[i] == 0x2E || b[i] == 0x65 || b[i] == 0x45 || b[i] == 0x2B || b[i] == 0x2D { i += 1 }
            nodes[node].end = UInt32(i)
            return node
        }
        for (word, kind) in [("true", UInt8(4)), ("false", 5), ("null", 6)] {
            let w = Array(word.utf8)
            if i + w.count <= n, (0..<w.count).allSatisfy({ b[i + $0] == w[$0] }) {
                guard let node = add(kind, keyStart, keyLength) else { return nil }
                i += w.count
                nodes[node].end = UInt32(i)
                return node
            }
        }
        return nil
    }

    var nodeCount: Int { nodes.count }

    /// Decodes a quoted JSON string in place, falling back to the raw bytes.
    private func string(_ start: Int, _ length: Int, limit: Int) -> String {
        guard length >= 2 else { return "" }
        if length <= limit * 6,
           let s = try? JSONSerialization.jsonObject(with: file.data(offset: start, count: length), options: .fragmentsAllowed) as? String {
            return s.count > limit ? String(s.prefix(limit)) + "…" : s
        }
        return TextIndex.decode(file.base + start + 1, min(length - 2, limit)) + (length - 2 > limit ? "…" : "")
    }

    private func describe(_ index: Int) -> JSONNode {
        let n = nodes[index]
        var value = ""
        switch n.kind {
        case 0, 1: value = ""
        case 2: value = string(Int(n.start), Int(n.end - n.start), limit: 400)
        default: value = TextIndex.decode(file.base + Int(n.start), min(Int(n.end - n.start), 80))
        }
        return JSONNode(id: index, kind: Int(n.kind),
                        key: n.keyLength > 0 ? string(Int(n.keyStart), Int(n.keyLength), limit: 200) : nil,
                        value: value, count: Int(n.count))
    }

    /// Children of `parent`, or the root itself when `parent` is negative.
    func children(of parent: Int, skip: Int, count: Int) -> (total: Int, items: [JSONNode]) {
        guard !nodes.isEmpty else { return (0, []) }
        if parent < 0 { return (1, skip == 0 && count > 0 ? [describe(0)] : []) }
        guard parent < nodes.count, skip >= 0, count > 0 else { return (0, []) }
        var at = nodes[parent].firstChild
        var skipped = 0
        while at != Self.none, skipped < skip {
            at = nodes[Int(at)].next
            skipped += 1
        }
        var items: [JSONNode] = []
        while at != Self.none, items.count < count {
            items.append(describe(Int(at)))
            at = nodes[Int(at)].next
        }
        return (Int(nodes[parent].count), items)
    }
}
