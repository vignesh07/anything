import Foundation
import IOSurface
import Security

/// The pool of identical renderer services bundled with the app.
public let rendererServiceNames = ["app.anything.Anything.Renderer", "app.anything.Anything.Renderer2", "app.anything.Anything.Renderer3"]

/// Renderers that only ever make thumbnails: the same program as the document renderers, but separate
/// processes, so a picture nobody opened cannot reset a window showing another file.
public let thumbnailServiceNames = ["app.anything.Anything.Thumbnailer", "app.anything.Anything.Thumbnailer2", "app.anything.Anything.Thumbnailer3"]

/// The only channel between the UI app and the sandboxed renderer.
/// The app hands over a read-only file descriptor; everything that comes back
/// is inert: plain strings, raw bytes, or raw BGRA pixels.
@objc public protocol RendererXPC {
    /// reply: (document id or 0, JSON-encoded DocInfo, error message)
    func open(_ file: FileHandle, name: String, reply: @escaping (Int, Data?, String?) -> Void)
    /// Opens a file stored inside an open archive, in memory. Replies like `open`.
    func openMember(_ doc: Int, name: String, reply: @escaping (Int, Data?, String?) -> Void)
    func close(_ doc: Int)
    func bytes(_ doc: Int, offset: Int64, count: Int, reply: @escaping (Data?) -> Void)
    /// reply: (rows indexed, lines seen, bytes indexed, finished)
    func textStatus(_ doc: Int, reply: @escaping (Int, Int, Int64, Bool) -> Void)
    /// reply: (row strings, line number per row with 0 marking the continuation of a
    /// long line, colour spans as UInt16s: per row a count then (start, length, token) triples)
    func textRows(_ doc: Int, start: Int, count: Int, reply: @escaping ([String], [Int], Data) -> Void)
    /// `raw` searches the file's bytes (hex view) rather than the text as displayed.
    /// reply: (byte offset or -1, row, UTF-16 column in row, UTF-16 length)
    func find(_ doc: Int, needle: Data, from: Int64, backwards: Bool, raw: Bool, reply: @escaping (Int64, Int, Int, Int) -> Void)
    /// reply: (BGRA premultiplied sRGB pixels, width, height, bytesPerRow)
    func image(_ doc: Int, maxPixel: Int, reply: @escaping (Data?, Int, Int, Int) -> Void)
    /// reply: JSON-encoded PhotoInfo, or nil for a document that is not a picture
    func photoInfo(_ doc: Int, reply: @escaping (Data?) -> Void)
    func pdfPage(_ doc: Int, page: Int, pixelWidth: Int, reply: @escaping (Data?, Int, Int, Int) -> Void)
    /// reply: (page text, Float32 boxes: x, y, width, height per UTF-16 unit, top-left origin, page points)
    func pdfText(_ doc: Int, page: Int, reply: @escaping (String?, Data?) -> Void)
    /// reply: (page or -1, UTF-16 index, length)
    func pdfFind(_ doc: Int, query: String, page: Int, index: Int, backwards: Bool, reply: @escaping (Int, Int, Int) -> Void)
    /// reply: JSON-encoded [ArchiveEntry]
    func archive(_ doc: Int, reply: @escaping (Data?) -> Void)
    /// reply: JSON-encoded TableInfo
    func tableInfo(_ doc: Int, reply: @escaping (Data?) -> Void)
    /// reply: JSON-encoded [[String]], one array of cells per row
    func tableRows(_ doc: Int, sheet: Int, start: Int, count: Int, reply: @escaping (Data?) -> Void)
    /// reply: (row or -1, column) of the next cell containing the query
    func tableFind(_ doc: Int, sheet: Int, query: String, row: Int, column: Int, backwards: Bool,
                   reply: @escaping (Int, Int) -> Void)
    /// reply: (total children or -1 if the document is not valid JSON, JSON-encoded [JSONNode])
    func jsonNodes(_ doc: Int, parent: Int, skip: Int, count: Int, reply: @escaping (Int, Data?) -> Void)
    /// reply: (playable, duration in seconds, width, height, clockwise quarter turns); width 0 means audio only
    func mediaOpen(_ doc: Int, reply: @escaping (Bool, Double, Int, Int, Int) -> Void)
    /// `seek` below zero leaves the position alone.
    func mediaControl(_ doc: Int, play: Bool, seek: Double, reply: @escaping () -> Void)
    /// reply: (a new video frame if there is one, position in seconds, playing, reached the end)
    func mediaFrame(_ doc: Int, reply: @escaping (IOSurface?, Double, Bool, Bool) -> Void)
    /// reply: JSON-encoded [MDRun], for Markdown, Word and PowerPoint
    func richText(_ doc: Int, reply: @escaping (Data?) -> Void)
    /// A picture stored inside a document, decoded to pixels like any other image.
    func media(_ doc: Int, path: String, maxPixel: Int, reply: @escaping (Data?, Int, Int, Int) -> Void)
    /// Stateless: decodes one picture from a descriptor and keeps nothing open. With `embeddedOnly` it returns
    /// the small preview the file carries, or nothing, without decoding the picture.
    /// reply: (ThumbStatus raw value, BGRA premultiplied sRGB surface, full width, full height after orientation)
    func thumbnail(_ file: FileHandle, maxPixel: Int, embeddedOnly: Bool, reply: @escaping (Int, IOSurface?, Int, Int) -> Void)
    /// Stateless, like `thumbnail`, but develops a camera RAW file's sensor data where that would
    /// give its stored preview. Costs about two gigabytes while it runs: the app asks one at a time.
    func develop(_ file: FileHandle, maxPixel: Int, reply: @escaping (Int, IOSurface?, Int, Int) -> Void)
    /// Stateless: looks for text in one file, if it is a text file. reply: JSON-encoded FileMatches
    func searchFile(_ file: FileHandle, needle: String, limit: Int, reply: @escaping (Data?) -> Void)
    func probeSandbox(reply: @escaping ([String: Bool]) -> Void)
    /// How many documents this connection holds open; lets tests prove nothing is leaked.
    func openCount(reply: @escaping (Int) -> Void)
    /// Kills this renderer. A bad file can do that at any moment; this lets the tests do it on demand.
    func crash()
}

/// How a thumbnail request ended. Only `decoded` and `embedded` come with a surface.
public enum ThumbStatus: Int {
    case decoded, embedded, noEmbedded, notAnImage, tooLarge, failed, timedOut
}

/// What a picture says about how it was taken. Every field is the file's own claim: the app
/// treats the strings as untrusted text and the numbers as untrusted numbers.
public struct PhotoInfo: Codable, Equatable {
    public var maker: String?
    public var model: String?
    public var lens: String?
    public var software: String?
    /// As written in the file, "2016:08:03 14:22:10".
    public var taken: String?
    /// Seconds.
    public var exposure: Double?
    public var aperture: Double?
    public var iso: Int?
    /// Millimetres, and the equivalent on 35 mm film where the camera gives it.
    public var focalLength: Double?
    public var focalLength35: Double?
    public var flashFired: Bool?
    public var profile: String?
    public var bitsPerChannel: Int?
    /// Degrees, positive north and east; metres above sea level.
    public var latitude: Double?
    public var longitude: Double?
    public var altitude: Double?

    public init() {}
}

/// Where some text was found in one file.
public struct FileMatches: Codable, Equatable {
    public struct Match: Codable, Equatable {
        public var line: Int
        public var text: String
        public init(line: Int, text: String) {
            self.line = line
            self.text = text
        }
    }
    /// The first few, in the order they come in the file.
    public var matches: [Match] = []
    /// How many there were in all, counted up to a limit.
    public var count = 0

    public init() {}
}

public struct DocInfo: Codable {
    public var size: Int64
    /// "image", "pdf", "archive", "media", "text" or "binary"
    public var kind: String
    public var typeName: String
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var pageSizes: [[Double]]?
    public var note: String?
    /// A richer view the file also has: "markdown", "docx", "pptx", "html", "svg", "table" or "json".
    public var preview: String?

    public init(size: Int64, kind: String, typeName: String) {
        self.size = size
        self.kind = kind
        self.typeName = typeName
    }
}

/// A block a Markdown run sits inside. `id` distinguishes sibling blocks.
public struct MDBlock: Codable {
    /// p, h, ol, ul, li, code, quote, hr, table, th, tr, td
    public var kind: String
    public var id: Int
    /// Heading level, list ordinal, or table row/column.
    public var n: Int?

    public init(kind: String, id: Int) {
        self.kind = kind
        self.id = id
    }
}

/// A span of Markdown text with uniform styling. `blocks` is innermost first.
public struct MDRun: Codable {
    public var text: String
    public var blocks: [MDBlock] = []
    public var bold = false
    public var italic = false
    public var code = false
    public var strike = false
    public var image = false
    public var link: String?
    /// For a picture stored inside the file: its path there, to fetch with `media`.
    public var media: String?

    public init(text: String) { self.text = text }
}

public struct TableSheet: Codable {
    public var name: String
    public var rows: Int
    public var columns: Int

    public init(name: String, rows: Int, columns: Int) {
        self.name = name
        self.rows = rows
        self.columns = columns
    }
}

public struct TableInfo: Codable {
    public var sheets: [TableSheet]
    /// The first row holds column names (CSV) rather than data (spreadsheets).
    public var headerRow: Bool
    /// False while a large file is still being indexed; row counts will grow.
    public var done: Bool
    public var note: String?

    public init(sheets: [TableSheet], headerRow: Bool, done: Bool, note: String? = nil) {
        self.sheets = sheets
        self.headerRow = headerRow
        self.done = done
        self.note = note
    }
}

/// One value in a JSON document. `kind`: 0 object, 1 array, 2 string, 3 number, 4 true, 5 false, 6 null.
public struct JSONNode: Codable {
    public var id: Int
    public var kind: Int
    public var key: String?
    public var value: String
    public var count: Int

    public init(id: Int, kind: Int, key: String?, value: String, count: Int) {
        self.id = id
        self.kind = kind
        self.key = key
        self.value = value
        self.count = count
    }
}

public struct ArchiveEntry: Codable {
    public var name: String
    public var size: Int64
    public var compressedSize: Int64
    public var modified: String
    public var isDirectory: Bool

    public init(name: String, size: Int64, compressedSize: Int64, modified: String, isDirectory: Bool) {
        self.name = name
        self.size = size
        self.compressedSize = compressedSize
        self.modified = modified
        self.isDirectory = isDirectory
    }
}

/// Tries things a sandboxed process must not be able to do. `true` means allowed.
public enum SandboxProbe {
    public static func run() -> [String: Bool] {
        ["network": canConnect(), "readHome": canReadHome(), "writeDisk": canWriteDisk(), "bookmarks": canKeepBookmarks()]
    }

    /// The value this process was signed with for an entitlement, as the kernel holds it.
    public static func entitlement(_ name: String) -> Any? {
        guard let task = SecTaskCreateFromSelf(nil) else { return nil }
        return SecTaskCopyValueForEntitlement(task, name as CFString, nil)
    }

    /// Whether this process may turn a stored bookmark back into access to a place the user once opened.
    static func canKeepBookmarks() -> Bool {
        entitlement("com.apple.security.files.bookmarks.app-scope") as? Bool == true
    }

    static func canConnect() -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        if s < 0 { return false }
        defer { Darwin.close(s) }
        _ = fcntl(s, F_SETFL, O_NONBLOCK)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(443).bigEndian
        a.sin_addr.s_addr = inet_addr("1.1.1.1")
        let r = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return r == 0 || errno == EINPROGRESS
    }

    static func canReadHome() -> Bool {
        var home = "/Users/\(NSUserName())"
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { home = String(cString: dir) }
        guard let d = opendir(home + "/Documents") ?? opendir(home) else { return false }
        closedir(d)
        return true
    }

    static func canWriteDisk() -> Bool {
        let path = "/private/tmp/anything-probe-\(getpid())"
        let fd = Darwin.open(path, O_CREAT | O_WRONLY, 0o600)
        if fd < 0 { return false }
        Darwin.close(fd)
        unlink(path)
        return true
    }
}
