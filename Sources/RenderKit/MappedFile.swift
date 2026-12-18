import Foundation

public enum DocError: Error, CustomStringConvertible {
    case notRegularFile
    case system(String, Int32)

    public var description: String {
        switch self {
        case .notRegularFile: return "Not a regular file"
        case .system(let what, let code): return "\(what) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// A read-only memory map of the whole file. Nothing is read until touched,
/// so a 100 GB file costs the same to open as a 1 KB one.
public final class MappedFile {
    public let size: Int
    public let base: UnsafePointer<UInt8>
    private let fd: Int32
    private let map: UnsafeMutableRawPointer?
    private let empty: UnsafeMutablePointer<UInt8>?

    /// Takes ownership of `fd`.
    public init(fd: Int32) throws {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let e = errno
            Darwin.close(fd)
            throw DocError.system("fstat", e)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw DocError.notRegularFile
        }
        let n = Int(st.st_size)
        if n > 0 {
            let m = mmap(nil, n, PROT_READ, MAP_PRIVATE, fd, 0)
            guard let m, m != MAP_FAILED else {
                let e = errno
                Darwin.close(fd)
                throw DocError.system("mmap", e)
            }
            map = m
            empty = nil
            base = UnsafePointer(m.assumingMemoryBound(to: UInt8.self))
        } else {
            map = nil
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
            p.pointee = 0
            empty = p
            base = UnsafePointer(p)
        }
        size = n
        self.fd = fd
    }

    /// Bytes held in memory rather than mapped: text converted from another encoding,
    /// or a document re-expressed in a form an existing view understands.
    public init(copying data: Data) {
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(data.count, 1))
        p.pointee = 0
        data.copyBytes(to: p, count: data.count)
        map = nil
        empty = p
        base = UnsafePointer(p)
        size = data.count
        fd = -1
    }

    deinit {
        if let map { munmap(map, size) }
        empty?.deallocate()
        if fd >= 0 { Darwin.close(fd) }
    }

    public func data(offset: Int, count: Int) -> Data {
        guard offset >= 0, offset < size, count > 0 else { return Data() }
        return Data(bytes: base + offset, count: min(count, size - offset))
    }

    /// Wraps the mapping without copying. Valid only while `self` is alive.
    var cfData: CFData {
        CFDataCreateWithBytesNoCopy(nil, base, size, kCFAllocatorNull)
    }

    func u16(_ o: Int) -> Int? {
        guard o >= 0, o + 2 <= size else { return nil }
        return Int(base[o]) | Int(base[o + 1]) << 8
    }

    func u32(_ o: Int) -> Int? {
        guard o >= 0, o + 4 <= size else { return nil }
        return Int(base[o]) | Int(base[o + 1]) << 8 | Int(base[o + 2]) << 16 | Int(base[o + 3]) << 24
    }

    func u64(_ o: Int) -> Int? {
        guard let lo = u32(o), let hi = u32(o + 4), hi < 0x8000_0000 else { return nil }
        return lo | hi << 32
    }
}
