import AppKit
import UniformTypeIdentifiers

/// Every name in one folder, lower-cased, laid end to end in a single buffer. Sorting and
/// filtering walk this one block of memory instead of chasing 100,000 separate allocations.
final class NameSlab {
    fileprivate(set) var bytes: [UInt8] = []
}

/// One entry of a folder. Only what a listing shows; nothing here opens the file.
struct DirEntry {
    let name: String
    /// A directory the user would think of as a folder (not an app or document bundle).
    let isFolder: Bool
    let size: Int64
    let modified: Date?
    /// In the cloud and not on this Mac: opening it would start a download.
    let isCloudOnly: Bool
    /// A file whose name ends like a picture's. Only a hint about what to ask the renderer for:
    /// the name is never trusted, and the renderer decides from the bytes.
    let isPhoto: Bool
    /// Where this name's lower-cased ASCII bytes sit in the slab; length 0 if the name is not pure ASCII.
    fileprivate let slab: NameSlab
    fileprivate let keyStart: Int
    fileprivate let keyLength: Int

    /// Test support: this entry as it would be if its contents were in the cloud.
    func markedCloudOnly() -> DirEntry {
        DirEntry(name: name, isFolder: isFolder, size: size, modified: modified, isCloudOnly: true, isPhoto: isPhoto,
                 slab: slab, keyStart: keyStart, keyLength: keyLength)
    }
}

/// Reads a folder with `getattrlistbulk`, which returns hundreds of entries per
/// system call with their type, size, date and flags. Measured on 100,000 files:
/// 77 ms, against 574 ms for FileManager and 2.8 s once a localized "kind" is
/// requested for every file up front.
enum DirectoryScanner {
    private static let packageLock = NSLock()
    private static var packageCache: [String: Bool] = [:]

    /// Whether a directory with this extension is a bundle the user sees as one item. The
    /// system's type database knows every such kind; the list below covers the common ones
    /// without asking it.
    private static func isPackage(_ ext: String) -> Bool {
        if ext.isEmpty { return false }
        if packages.contains(ext) { return true }
        packageLock.lock()
        defer { packageLock.unlock() }
        if let known = packageCache[ext] { return known }
        let found = UTType(filenameExtension: ext).map { $0.conforms(to: .package) || $0.conforms(to: .bundle) } ?? false
        packageCache[ext] = found
        return found
    }

    /// Directories with these extensions are single items to the user, not folders to open.
    private static let packages: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "xcodeproj", "xcworkspace", "playground", "pages", "numbers",
        "key", "rtfd", "photoslibrary", "musiclibrary", "tvlibrary", "fcpbundle", "logicx", "band", "sparsebundle", "xcarchive",
        "xpc", "appex", "prefpane", "workflow", "scptd", "pkg", "mpkg", "qlgenerator", "saver", "component", "dsym", "docset",
        "action", "wdgt", "mdimporter", "driver", "dext", "systemextension", "xcframework", "lpdf", "imovielibrary",
    ]

    /// The extensions that mark a file as a photo, each packed into one integer: lower-case
    /// bytes, first character in the highest byte. All are three or four characters long.
    private static let photoExtensions: Set<UInt32> = Set([
        "jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "gif", "webp", "avif",
        "dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "pef", "srw",
    ].map { $0.utf8.reduce(0) { $0 << 8 | UInt32($1) } })

    /// Whether a name ends in a dot and a photo extension, in any case, with something before the
    /// dot. Works on the bytes the kernel returned, so it costs the scan no allocation and treats
    /// names in any script alike.
    @inline(__always)
    private static func hasPhotoExtension(_ name: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = name.count
        for length in 3...4 where n > length + 1 && name[n - length - 1] == 0x2E {
            var packed: UInt32 = 0
            for i in (n - length)..<n {
                let b = name[i]
                packed = packed << 8 | UInt32(b >= 0x41 && b <= 0x5A ? b | 0x20 : b)
            }
            if photoExtensions.contains(packed) { return true }
        }
        return false
    }

    /// What a link shows of the regular file it leads to: that file's size, and whether its
    /// contents are in the cloud. Apart from the scan so that a file kept in the cloud, which a
    /// test cannot make, can still be put to it.
    static func through(_ target: stat) -> (size: Int64, isCloudOnly: Bool) {
        (Int64(target.st_size), target.st_flags & UInt32(SF_DATALESS) != 0)
    }

    /// Milliseconds the last scan spent reading and sorting; for the timing pass only.
    static var lastTimings = (read: 0.0, sort: 0.0)

    /// `photos` counts the returned entries that are photos.
    /// Whether files the system hides (a name beginning with a dot, or the hidden flag) are listed.
    static var showsHidden: Bool {
        get { UserDefaults.standard.bool(forKey: "ShowHiddenFiles") }
        set { UserDefaults.standard.set(newValue, forKey: "ShowHiddenFiles") }
    }

    static func scan(_ url: URL, limit: Int = 1_000_000) -> (entries: [DirEntry], total: Int, photos: Int) {
        let hidden = showsHidden
        let fd = open(url.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return ([], 0, 0) }
        defer { close(fd) }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
        request.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)
        let capacity = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
        defer { buffer.deallocate() }
        var out: [DirEntry] = []
        var total = 0, photos = 0
        let began = Date()
        let slab = NameSlab()
        while true {
            let count = getattrlistbulk(fd, &request, buffer, capacity, 0)
            if count <= 0 { break }
            var p = buffer
            let end = buffer + capacity
            for _ in 0..<count {
                // Each record starts with its own length; fields follow in attribute-bit order.
                guard p + 4 + MemoryLayout<attribute_set_t>.size <= end else { break }
                let length = Int(p.loadUnaligned(as: UInt32.self))
                guard length > 0, p + length <= end else { break }
                var f = p + 4
                let got = f.loadUnaligned(as: attribute_set_t.self)
                f += MemoryLayout<attribute_set_t>.size
                var name = "", type: UInt32 = 0, flags: UInt32 = 0, bytes: Int64 = 0
                var modified: Date?
                var photoName = false
                if got.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                    let ref = f.loadUnaligned(as: attrreference_t.self)
                    let start = f + Int(ref.attr_dataoffset)
                    if start >= p, start + Int(ref.attr_length) <= p + length, ref.attr_length > 0 {
                        let raw = UnsafeBufferPointer(start: start.assumingMemoryBound(to: UInt8.self), count: Int(ref.attr_length) - 1)
                        name = String(decoding: raw, as: UTF8.self)
                        photoName = hasPhotoExtension(raw)
                    }
                    f += MemoryLayout<attrreference_t>.size
                }
                if got.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                    type = f.loadUnaligned(as: UInt32.self)
                    f += 4
                }
                if got.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                    let t = f.loadUnaligned(as: timespec.self)
                    modified = Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1e9)
                    f += MemoryLayout<timespec>.size
                }
                if got.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
                    flags = f.loadUnaligned(as: UInt32.self)
                    f += 4
                }
                if got.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0, f + 8 <= p + length { bytes = f.loadUnaligned(as: off_t.self) }
                p += length
                guard !name.isEmpty, hidden || (!name.hasPrefix(".") && flags & UInt32(UF_HIDDEN) == 0) else { continue }
                total += 1
                guard out.count < limit else { continue }
                var isDirectory = type == 2, isRegular = type == 1
                var isCloudOnly = flags & UInt32(SF_DATALESS) != 0
                if type == 5 {
                    // A symbolic link: it is a folder if what it points to is one.
                    var target = stat()
                    let found = fstatat(fd, name, &target, 0) == 0
                    isDirectory = found && (target.st_mode & S_IFMT) == S_IFDIR
                    isRegular = found && (target.st_mode & S_IFMT) == S_IFREG
                    // A link to a file is shown as that file, and opening it opens that file. Its own
                    // size is the length of a path, and its own flags say nothing of the cloud.
                    if isRegular { (bytes, isCloudOnly) = through(target) }
                }
                // Only directories need their extension examined, and they are a small minority.
                var isFolder = isDirectory
                if isDirectory, let dot = name.lastIndex(of: ".") {
                    isFolder = !isPackage(name[name.index(after: dot)...].lowercased())
                }
                let keyStart = slab.bytes.count
                var ascii = true
                for b in name.utf8 {
                    if b >= 0x80 {
                        ascii = false
                        break
                    }
                    slab.bytes.append(b >= 0x41 && b <= 0x5A ? b | 0x20 : b)
                }
                if !ascii { slab.bytes.removeSubrange(keyStart...) }
                // Only a regular file, or a link to one, can be a photo: a pipe, a device or a
                // folder called "x.jpg" is never offered to a renderer.
                let isPhoto = photoName && isRegular
                if isPhoto { photos += 1 }
                out.append(DirEntry(name: name, isFolder: isFolder, size: bytes, modified: modified,
                                    isCloudOnly: isCloudOnly, isPhoto: isPhoto, slab: slab,
                                    keyStart: keyStart, keyLength: slab.bytes.count - keyStart))
            }
        }
        let readDone = Date()
        // Sort small indices against the slab, then place the entries once.
        // The comparator sees only three small numbers per entry, not the entries themselves:
        // copying an entry means touching its string's reference count, 1.7 million times over.
        let starts = out.map { Int32($0.keyStart) }, lengths = out.map { Int32($0.keyLength) }, folders = out.map(\.isFolder)
        var order = Array(Int32(0)..<Int32(out.count))
        slab.bytes.withUnsafeBufferPointer { keys in
            order.sort { i, j in
                let a = Int(i), b = Int(j)
                if folders[a] != folders[b] { return folders[a] }
                if lengths[a] == 0 || lengths[b] == 0 { return out[a].name.localizedStandardCompare(out[b].name) == .orderedAscending }
                return less(Int(starts[a]), Int(lengths[a]), Int(starts[b]), Int(lengths[b]), keys)
            }
        }
        out = order.map { out[Int($0)] }
        lastTimings = (readDone.timeIntervalSince(began) * 1000, Date().timeIntervalSince(readDone) * 1000)
        return (out, total, photos)
    }

    /// Finder-style ordering: case-insensitive, with runs of digits compared as numbers.
    /// Plain ASCII names take a fast path; anything else defers to the system's comparator.
    @inline(__always)
    private static func less(_ aStart: Int, _ aLength: Int, _ bStart: Int, _ bLength: Int, _ keys: UnsafeBufferPointer<UInt8>) -> Bool {
        var i = aStart, j = bStart
        let iEnd = i + aLength, jEnd = j + bLength
        @inline(__always) func digit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
        while i < iEnd, j < jEnd {
            if digit(keys[i]), digit(keys[j]) {
                while i < iEnd, keys[i] == 0x30 { i += 1 }
                while j < jEnd, keys[j] == 0x30 { j += 1 }
                var ie = i, je = j
                while ie < iEnd, digit(keys[ie]) { ie += 1 }
                while je < jEnd, digit(keys[je]) { je += 1 }
                if ie - i != je - j { return ie - i < je - j }
                while i < ie {
                    if keys[i] != keys[j] { return keys[i] < keys[j] }
                    i += 1
                    j += 1
                }
            } else {
                if keys[i] != keys[j] { return keys[i] < keys[j] }
                i += 1
                j += 1
            }
        }
        return iEnd - i < jEnd - j
    }

    /// The entries whose names contain `query`, ignoring case. Plain ASCII queries are matched
    /// as bytes against the slab; anything else falls back to the system's comparison.
    static func filter(_ entries: [DirEntry], query: String) -> [DirEntry] {
        guard let slab = entries.first?.slab else { return [] }
        let ascii = query.utf8.allSatisfy { $0 < 0x80 }
        let needle = ascii ? query.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 } : []
        let n = needle.count
        func slow(_ e: DirEntry) -> Bool { e.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        guard n > 0 else { return entries.filter(slow) }
        return slab.bytes.withUnsafeBufferPointer { keys in
            needle.withUnsafeBufferPointer { want in
                entries.filter { e in
                    if e.keyLength == 0 { return slow(e) }
                    guard e.keyLength >= n else { return false }
                    var i = e.keyStart
                    let last = e.keyStart + e.keyLength - n
                    let first = want[0]
                    while i <= last {
                        if keys[i] == first {
                            var k = 1
                            while k < n, keys[i + k] == want[k] { k += 1 }
                            if k == n { return true }
                        }
                        i += 1
                    }
                    return false
                }
            }
        }
    }

    private static var kinds: [String: String] = [:]

    /// A file's kind for display, looked up once per extension. Main thread only.
    static func kind(of entry: DirEntry) -> String {
        if entry.isFolder { return "Folder" }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if let cached = kinds[ext] { return cached }
        let found = ext.isEmpty ? "Document" : UTType(filenameExtension: ext)?.localizedDescription ?? "\(ext.uppercased()) file"
        kinds[ext] = found
        return found
    }

    static let folderIcon = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Folder")
    static let folderOutlineIcon = NSImage(systemSymbolName: "folder", accessibilityDescription: "Folder")
    static let fileIcon = NSImage(systemSymbolName: "doc", accessibilityDescription: "File")
    static let cloudIcon = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: "In the cloud")
}
