import Compression
import Foundation
import Shared

/// Reads ZIP central directories and, for the few members a preview needs,
/// inflates them with the system's Compression framework. Every offset and
/// size comes from the file and is treated as a lie until checked.
enum Zip {
    static let maxEntries = 500_000

    struct Item {
        let name: String
        let method: Int
        let compressedSize: Int
        let size: Int
        let localHeader: Int
        let modified: String
    }

    static func items(_ f: MappedFile) -> [Item] {
        let size = f.size
        guard size >= 22 else { return [] }
        var eocd = -1
        var i = size - 22
        let floor = max(0, size - 22 - 65535)
        while i >= floor {
            if f.u32(i) == 0x0605_4B50 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0, var count = f.u16(eocd + 10), var offset = f.u32(eocd + 16) else { return [] }
        if count == 0xFFFF || offset == 0xFFFF_FFFF {
            guard f.u32(eocd - 20) == 0x0706_4B50, let z = f.u64(eocd - 12), f.u32(z) == 0x0606_4B50,
                  let c = f.u64(z + 32), let o = f.u64(z + 48) else { return [] }
            count = c
            offset = o
        }
        var out: [Item] = []
        var p = offset
        for _ in 0..<min(count, maxEntries) {
            guard f.u32(p) == 0x0201_4B50, let method = f.u16(p + 10),
                  let time = f.u16(p + 12), let date = f.u16(p + 14),
                  var csize = f.u32(p + 20), var usize = f.u32(p + 24),
                  let nameLen = f.u16(p + 28), let extraLen = f.u16(p + 30), let commentLen = f.u16(p + 32),
                  var local = f.u32(p + 42),
                  p + 46 + nameLen + extraLen + commentLen <= size else { break }
            let name = String(decoding: UnsafeBufferPointer(start: f.base + p + 46, count: nameLen), as: UTF8.self)
            // ZIP64 values live in extra field 0x0001, in a fixed order.
            var e = p + 46 + nameLen
            let extraEnd = e + extraLen
            while e + 4 <= extraEnd, let id = f.u16(e), let len = f.u16(e + 2) {
                if id == 1 {
                    var q = e + 4
                    if usize == 0xFFFF_FFFF, q + 8 <= extraEnd, let v = f.u64(q) {
                        usize = v
                        q += 8
                    }
                    if csize == 0xFFFF_FFFF, q + 8 <= extraEnd, let v = f.u64(q) {
                        csize = v
                        q += 8
                    }
                    if local == 0xFFFF_FFFF, q + 8 <= extraEnd, let v = f.u64(q) { local = v }
                    break
                }
                e += 4 + len
            }
            let modified = String(
                format: "%04d-%02d-%02d %02d:%02d",
                1980 + (date >> 9), (date >> 5) & 15, date & 31, time >> 11, (time >> 5) & 63)
            out.append(Item(name: name, method: method, compressedSize: csize, size: usize,
                            localHeader: local, modified: modified))
            p += 46 + nameLen + extraLen + commentLen
        }
        return out
    }

    /// Lists the archive. Nothing is decompressed.
    static func entries(_ f: MappedFile) -> [ArchiveEntry] {
        items(f).map {
            ArchiveEntry(name: $0.name, size: Int64($0.size), compressedSize: Int64($0.compressedSize),
                         modified: $0.modified, isDirectory: $0.name.hasSuffix("/"))
        }
    }

    /// Inflates one member. `limit` bounds the output whatever the archive claims,
    /// which is what defuses a zip bomb.
    static func extract(_ f: MappedFile, _ item: Item, limit: Int = 256 << 20) -> Data? {
        guard f.u32(item.localHeader) == 0x0403_4B50,
              let nameLen = f.u16(item.localHeader + 26), let extraLen = f.u16(item.localHeader + 28) else { return nil }
        let at = item.localHeader + 30 + nameLen + extraLen
        guard item.compressedSize >= 0, at >= 0, at <= f.size, item.compressedSize <= f.size - at else { return nil }
        if item.method == 0 { return f.data(offset: at, count: min(item.compressedSize, limit)) }
        // An empty file can be stored "deflated"; there is nothing to inflate.
        if item.size == 0 { return Data() }
        guard item.method == 8, item.size >= 0, item.size <= limit, item.compressedSize > 0 else { return nil }
        let capacity = max(item.size, 1)
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { dst -> Int in
            compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                      f.base + at, item.compressedSize, nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else { return nil }
        out.count = written
        return out
    }
}
