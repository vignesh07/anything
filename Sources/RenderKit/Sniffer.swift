import Foundation

/// Identifies a file from its bytes. The file name is only a tie-breaker.
enum Sniffer {
    static func sniff(_ f: MappedFile, name: String) -> (kind: String, typeName: String) {
        let ext = (name as NSString).pathExtension.lowercased()
        let n = f.size, b = f.base
        func at(_ o: Int, _ bytes: [UInt8]) -> Bool {
            guard o + bytes.count <= n else { return false }
            for (i, x) in bytes.enumerated() where b[o + i] != x { return false }
            return true
        }
        func str(_ o: Int, _ s: String) -> Bool { at(o, Array(s.utf8)) }

        if n == 0 { return ("text", "Empty file") }

        // Images (decoded by ImageIO inside the sandbox)
        if at(0, [0x89, 0x50, 0x4E, 0x47]) { return ("image", "PNG image") }
        if at(0, [0xFF, 0xD8, 0xFF]) { return ("image", "JPEG image") }
        if str(0, "GIF8") { return ("image", "GIF image") }
        if str(0, "RIFF"), str(8, "WEBP") { return ("image", "WebP image") }
        // Camera formats with a signature of their own: Fujifilm, then Panasonic and Olympus, whose
        // files are TIFF in every way but the magic number. The zero byte is the top of the offset
        // that follows an Olympus signature; it keeps prose that happens to open "MMOR" as text.
        if str(0, "FUJIFILMCCD-RAW") || at(0, [0x49, 0x49, 0x55, 0x00])
            || ((str(0, "IIRO") || str(0, "IIRS")) && at(7, [0])) || (str(0, "MMOR") && at(4, [0])) {
            return ("image", "Camera RAW image")
        }
        if at(0, [0x49, 0x49, 0x2A, 0x00]) || at(0, [0x4D, 0x4D, 0x00, 0x2A]) {
            let raw = ["cr2", "nef", "dng", "arw", "orf", "pef", "srw", "rw2"].contains(ext)
            return ("image", raw ? "Camera RAW image" : "TIFF image")
        }
        if str(0, "8BPS") { return ("image", "Photoshop image") }
        if str(0, "icns") { return ("image", "Apple icon") }
        if at(0, [0x00, 0x00, 0x01, 0x00]), ext == "ico" { return ("image", "Windows icon") }
        if str(0, "BM"), n > 26, ext == "bmp" || ext == "dib" { return ("image", "BMP image") }
        if at(0, [0x76, 0x2F, 0x31, 0x01]) { return ("image", "OpenEXR image") }
        if at(0, [0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20]) { return ("image", "JPEG 2000 image") }
        if str(4, "ftyp"), n >= 12 {
            let brand = String(decoding: UnsafeBufferPointer(start: b + 8, count: 4), as: UTF8.self)
            if ["heic", "heix", "hevc", "mif1", "msf1", "heim", "heis"].contains(brand) { return ("image", "HEIF image") }
            if brand == "avif" || brand == "avis" { return ("image", "AVIF image") }
            if brand == "crx " { return ("image", "Camera RAW image") }
            if brand == "qt  " { return ("media", "QuickTime movie") }
            if brand.hasPrefix("M4A") || brand.hasPrefix("M4B") { return ("media", "MPEG-4 audio") }
            return ("media", "MPEG-4 video")
        }

        // PDF: the header may be preceded by junk
        let head = min(n, 1024)
        if head >= 5 {
            for i in 0...(head - 5) where b[i] == 0x25 && str(i, "%PDF-") { return ("pdf", "PDF document") }
        }

        // ZIP and ZIP-based containers
        if at(0, [0x50, 0x4B, 0x03, 0x04]) || at(0, [0x50, 0x4B, 0x05, 0x06]) {
            let names = [
                "docx": "Word document", "xlsx": "Excel workbook", "pptx": "PowerPoint presentation",
                "jar": "Java archive", "apk": "Android package", "ipa": "iOS app archive",
                "epub": "EPUB book", "pages": "Pages document", "numbers": "Numbers spreadsheet",
                "key": "Keynote presentation", "odt": "OpenDocument text", "ods": "OpenDocument spreadsheet",
                "xpi": "Browser extension", "whl": "Python wheel", "aar": "Android library",
            ]
            return ("archive", names[ext].map { "\($0) (ZIP container)" } ?? "ZIP archive")
        }

        // Recognised, shown as hex for now
        let magics: [([UInt8], String)] = [
            ([0x1F, 0x8B], "gzip archive"), ([0x42, 0x5A, 0x68], "bzip2 archive"),
            ([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], "XZ archive"), ([0x28, 0xB5, 0x2F, 0xFD], "Zstandard archive"),
            ([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], "7-Zip archive"), ([0x52, 0x61, 0x72, 0x21], "RAR archive"),
            ([0xCF, 0xFA, 0xED, 0xFE], "Mach-O executable"), ([0xCE, 0xFA, 0xED, 0xFE], "Mach-O executable"),
            ([0xCA, 0xFE, 0xBA, 0xBE], ext == "class" ? "Java class" : "Mach-O universal binary"),
            ([0x7F, 0x45, 0x4C, 0x46], "ELF executable"), ([0x4D, 0x5A], "Windows executable"),
            ([0x00, 0x61, 0x73, 0x6D], "WebAssembly module"),
            ([0x49, 0x44, 0x33], "MP3 audio"), ([0xFF, 0xFB], "MP3 audio"),
            ([0x66, 0x4C, 0x61, 0x43], "FLAC audio"), ([0x4F, 0x67, 0x67, 0x53], "Ogg media"),
            ([0x1A, 0x45, 0xDF, 0xA3], "Matroska / WebM video"),
            ([0x00, 0x01, 0x00, 0x00, 0x00], "TrueType font"), ([0x74, 0x74, 0x63, 0x66], "TrueType font"), ([0x4F, 0x54, 0x54, 0x4F], "OpenType font"),
            ([0x77, 0x4F, 0x46, 0x46], "WOFF font"), ([0x77, 0x4F, 0x46, 0x32], "WOFF2 font"),
            ([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1], "Legacy Office document"),
            ([0x50, 0x41, 0x52, 0x31], "Parquet data"),
        ]
        for (m, name) in magics where at(0, m) {
            // Formats the system can decode are played; the rest are identified and shown as hex.
            return (["MP3 audio", "FLAC audio"].contains(name) ? "media" : "binary", name)
        }
        if str(0, "FORM"), str(8, "AIFF") || str(8, "AIFC") { return ("media", "AIFF audio") }
        if str(0, "caff") { return ("media", "Core Audio file") }
        if str(0, "SQLite format 3") { return ("binary", "SQLite database") }
        if str(0, "bplist") { return ("binary", "Binary property list") }
        if str(0, "RIFF"), str(8, "WAVE") { return ("media", "WAV audio") }
        if str(0, "RIFF"), str(8, "AVI ") { return ("binary", "AVI video") }
        if str(257, "ustar") { return ("archive", "tar archive") }
        if at(0, [0xFF, 0xFE]) || at(0, [0xFE, 0xFF]) { return ("binary", "UTF-16 text") }

        if isText(f) { return ("text", textName(ext)) }
        return ("binary", "Binary data")
    }

    static func fallback(_ f: MappedFile, name: String) -> (kind: String, typeName: String) {
        isText(f)
            ? ("text", textName((name as NSString).pathExtension.lowercased()))
            : ("binary", "Binary data")
    }

    static func isText(_ f: MappedFile) -> Bool {
        let n = min(f.size, 65536)
        if n == 0 { return true }
        let sample = UnsafeBufferPointer(start: f.base, count: n)
        var control = 0
        for byte in sample {
            if byte == 0 { return false }
            if byte < 0x20 && byte != 9 && byte != 10 && byte != 13 && byte != 12 && byte != 27 { control += 1 }
        }
        // Valid UTF-8, allowing for a character cut off at the end of the sample.
        for trim in 0...min(3, n - 1) where String(bytes: sample.prefix(n - trim), encoding: .utf8) != nil {
            return true
        }
        // Legacy 8-bit encodings: text if control characters are rare.
        return control * 100 < n
    }

    static func textName(_ ext: String) -> String {
        let names = [
            "json": "JSON", "md": "Markdown", "markdown": "Markdown", "csv": "CSV", "tsv": "TSV",
            "xml": "XML", "html": "HTML", "htm": "HTML", "css": "CSS", "svg": "SVG image",
            "yaml": "YAML", "yml": "YAML", "toml": "TOML", "ini": "INI", "log": "Log",
            "swift": "Swift source", "py": "Python source", "js": "JavaScript source",
            "ts": "TypeScript source", "tsx": "TypeScript source", "jsx": "JavaScript source",
            "c": "C source", "h": "C header", "cpp": "C++ source", "cc": "C++ source", "hpp": "C++ header",
            "m": "Objective-C source", "mm": "Objective-C++ source", "rs": "Rust source", "go": "Go source",
            "java": "Java source", "kt": "Kotlin source", "rb": "Ruby source", "php": "PHP source",
            "sh": "Shell script", "zsh": "Shell script", "bash": "Shell script", "sql": "SQL",
            "tex": "LaTeX source", "plist": "Property list", "rtf": "RTF source", "srt": "Subtitles",
            "jsonl": "JSON Lines", "ndjson": "JSON Lines", "lua": "Lua source", "pl": "Perl source",
            "r": "R source", "cs": "C# source", "dart": "Dart source", "scala": "Scala source",
            "ex": "Elixir source", "hs": "Haskell source", "zig": "Zig source", "vue": "Vue component",
        ]
        return names[ext] ?? "Plain text"
    }
}
