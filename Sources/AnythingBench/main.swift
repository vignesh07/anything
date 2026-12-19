import Foundation
import RenderKit

// Usage: AnythingBench <file> [needle]
// Times what the viewer does to a file: open, index every row, and search it.
//        AnythingBench --thumbs <folder> [pixels]
// Times thumbnails of every picture in a folder, with the code the renderer runs but without
// the sandbox or the trip between processes.
func ms(_ t: Date) -> Double { Date().timeIntervalSince(t) * 1000 }
func rate(_ bytes: Int, _ millis: Double) -> String { String(format: "%.2f GB/s", Double(bytes) / 1e9 / (millis / 1000)) }

/// Both passes over each kind of file, on one thread and then on every core. Files are read once
/// first so that the figures are decoding and not the disk.
func benchThumbnails(_ folder: String, maxPixel: Int) {
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    var byKind: [String: [String]] = [:]
    for name in names where !name.hasPrefix(".") {
        byKind[(name as NSString).pathExtension.lowercased(), default: []].append(folder + "/" + name)
    }
    let cores = ProcessInfo.processInfo.activeProcessorCount
    print("Thumbnails at \(maxPixel) px, best of three; on 1 thread and on \(cores).")
    print("kind      files  pass       made    1 thread   \(cores) threads")
    for kind in byKind.keys.sorted() {
        let paths = byKind[kind]!
        let label = (kind.isEmpty ? "(none)" : kind).padding(toLength: 8, withPad: " ", startingAt: 0)
        for path in paths { _ = try? Data(contentsOf: URL(fileURLWithPath: path)) }
        for embeddedOnly in [true, false] {
            var made = 0
            func run(threads: Int) -> Double {
                var best = Double.infinity
                for _ in 0..<3 {
                    let lock = NSLock()
                    var count = 0, next = 0
                    let t = Date()
                    DispatchQueue.concurrentPerform(iterations: threads) { _ in
                        while true {
                            lock.lock()
                            let i = next
                            next += 1
                            lock.unlock()
                            guard i < paths.count else { return }
                            let r = Thumbnailer.make(fd: open(paths[i], O_RDONLY), maxPixel: maxPixel, embeddedOnly: embeddedOnly)
                            if r.surface != nil {
                                lock.lock()
                                count += 1
                                lock.unlock()
                            }
                        }
                    }
                    best = min(best, Date().timeIntervalSince(t))
                    made = count
                }
                return Double(paths.count) / best
            }
            let one = run(threads: 1), all = run(threads: cores)
            // Files of this kind that gave no picture were not pictures, or carry no preview.
            guard made > 0 || !embeddedOnly else {
                print("\(label) \(String(format: "%6d", paths.count))  embedded      0   none of these carries a preview")
                continue
            }
            guard made > 0 else { break }
            print(label + String(format: " %6d  %@  %5d  %8.0f /s  %8.0f /s", paths.count,
                                 embeddedOnly ? "embedded" : "decoded ", made, one, all))
        }
    }
}

let args = CommandLine.arguments
if args.count >= 3, args[1] == "--thumbs" {
    benchThumbnails(args[2], maxPixel: args.count > 3 ? Int(args[3]) ?? 320 : 320)
    exit(0)
}
guard args.count >= 2 else { print("usage: AnythingBench <file> [needle]\n       AnythingBench --thumbs <folder> [pixels]"); exit(2) }
let needle = args.count > 2 ? args[2] : "this needle is not in the file"
let fd = open(args[1], O_RDONLY)
guard fd >= 0 else { print("cannot open \(args[1])"); exit(1) }

var t = Date()
let doc = try Document(fd: fd, name: (args[1] as NSString).lastPathComponent)
let size = doc.file.size
print(String(format: "open            %8.2f ms", ms(t)))

// Normally every page is touched once first, so later numbers measure the algorithm and not
// the disk. With ANYTHING_COLD set that is skipped: the first index pass then reads from disk.
if ProcessInfo.processInfo.environment["ANYTHING_COLD"] == nil {
    t = Date()
    var sum: UInt64 = 0
    var o = 0
    while o < size { sum &+= UInt64(doc.file.base[o]); o += 16384 }
    print(String(format: "page-in         %8.0f ms   (checksum %llu)", ms(t), sum))
}

// ANYTHING_ONLY=find skips indexing, so a cold search can be timed on its own.
let only = ProcessInfo.processInfo.environment["ANYTHING_ONLY"]
for pass in 1...3 where only != "find" {
    t = Date()
    let index = TextIndex(file: doc.file)
    while !index.status().done { usleep(200) }
    let s = index.status()
    let m = ms(t)
    print(String(format: "index pass %d    %8.1f ms   %@   %d rows, %d lines", pass, m, rate(size, m), s.rows, s.lines))
    if pass == 3 {
        t = Date()
        let last = index.rows(start: s.rows - 1, count: 1).rows.first ?? ""
        print(String(format: "last row fetch  %8.3f ms   \"%@\"", ms(t), String(last.prefix(40))))
    }
}

for pass in 1...3 {
    t = Date()
    let m = doc.find(Array(needle.utf8), from: 0, backwards: false)
    let e = ms(t)
    print(String(format: "find pass %d     %8.1f ms   %@   %@", pass, e, rate(m.map { $0.offset } ?? size, e), m.map { "match at byte \($0.offset), row \($0.row)" } ?? "no match (full scan)"))
}

// Structured formats: how long until the first screen of a tree or table can be shown.
if args[1].hasSuffix(".json") {
    for pass in 1...3 {
        t = Date()
        let fresh = try Document(fd: open(args[1], O_RDONLY), name: "bench.json")
        let root = fresh.jsonNodes(parent: -1, skip: 0, count: 1)
        let e = ms(t)
        print(String(format: "json pass %d     %8.1f ms   %@   %@", pass, e, rate(size, e), root == nil ? "INVALID" : "root has \(root!.items[0].count) children"))
    }
}
if args[1].hasSuffix(".csv") {
    for pass in 1...3 {
        t = Date()
        let fresh = try Document(fd: open(args[1], O_RDONLY), name: "bench.csv")
        var info = fresh.tableInfo()!
        while !info.done { usleep(200); info = fresh.tableInfo()! }
        let e = ms(t)
        print(String(format: "csv pass %d      %8.1f ms   %@   %d records", pass, e, rate(size, e), info.sheets[0].rows))
    }
}
