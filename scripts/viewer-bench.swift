// Times how long an app takes to show a file, by watching its window from outside.
// The same stopwatch for every app: nothing is asked of the app being timed.
//
//   swiftc -O scripts/viewer-bench.swift -o /tmp/viewer-bench
//   viewer-bench <App.app> <file-or-folder> [runs]
//
// For each run the app is quit, then launched on the file, and its largest window is captured
// about sixty times a second. Reported, in milliseconds from the launch request:
//   window   a window of the app's is on screen
//   content  the middle of that window is no longer one flat colour
//   settled  the window has stopped changing for 400 ms (its last change is the time given)
//   memory   the footprint of the app and of helper processes it started, once settled
// The terminal running this needs Screen Recording permission. A cold run would need the
// file cache flushed first; these are warm.
import AppKit
import CoreGraphics
import ScreenCaptureKit

setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: viewer-bench <App.app> <file> [runs]"); exit(2) }
let appURL = URL(fileURLWithPath: args[1]), fileURL = URL(fileURLWithPath: args[2])
let runs = args.count > 3 ? Int(args[3]) ?? 3 : 3
guard let bundleID = Bundle(url: appURL)?.bundleIdentifier else { print("not an app: \(args[1])"); exit(2) }

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
func running() -> [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) }

func quit() {
    for app in running() { app.terminate() }
    let deadline = now() + 4000
    while !running().isEmpty, now() < deadline { usleep(50_000) }
    for app in running() { app.forceTerminate() }
    usleep(400_000)
}

var listed = Set<CGWindowID>()
var complained = false
/// The largest ordinary window belonging to any of these processes.
func window(of pids: Set<pid_t>) -> (id: CGWindowID, bounds: CGRect)? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    var best: (CGWindowID, CGRect)?
    for info in list {
        guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
              (info[kCGWindowLayer as String] as? Int) == 0,
              let id = info[kCGWindowNumber as String] as? CGWindowID,
              let box = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
        let rect = CGRect(x: box["X"] ?? 0, y: box["Y"] ?? 0, width: box["Width"] ?? 0, height: box["Height"] ?? 0)
        if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil, !listed.contains(id) {
            listed.insert(id)
            print("    window \(id) \(Int(rect.width)) x \(Int(rect.height)) alpha \(info[kCGWindowAlpha as String] ?? "?") sharing \(info[kCGWindowSharingState as String] ?? "?") name \(info[kCGWindowName as String] ?? "")")
        }
        // A window that forbids capture cannot be watched; another of the app's may be the one with the file in it.
        if (info[kCGWindowSharingState as String] as? Int) == 0 { continue }
        if rect.width >= 300, rect.height >= 200, rect.width * rect.height > (best?.1.width ?? 0) * (best?.1.height ?? 0) { best = (id, rect) }
    }
    return best
}

/// The window as ScreenCaptureKit knows it. Looked up once per window: the list is slow to fetch.
var known: [CGWindowID: SCWindow] = [:]
func shareable(_ id: CGWindowID) -> SCWindow? {
    if let found = known[id] { return found }
    let done = DispatchSemaphore(value: 0)
    var found: SCWindow?
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
        found = content?.windows.first { $0.windowID == id }
        done.signal()
    }
    _ = done.wait(timeout: .now() + 3)
    known[id] = found
    return found
}

/// A small grey copy of the middle of a window: enough to tell blank from drawn, and one frame from the next.
func sample(_ id: CGWindowID) -> [UInt8]? {
    guard let target = shareable(id) else {
        if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil, !complained { complained = true; print("    window \(id) is not among the windows that can be captured") }
        return nil
    }
    let config = SCStreamConfiguration()
    config.width = 256
    config.height = 256
    config.showsCursor = false
    let done = DispatchSemaphore(value: 0)
    var captured: CGImage?
    SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config) { image, error in
        if image == nil, ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil, !complained { complained = true; print("    capture failed: \(error.map { "\($0)" } ?? "no image")") }
        captured = image
        done.signal()
    }
    _ = done.wait(timeout: .now() + 2)
    guard let image = captured else { return nil }
    let side = 96
    var pixels = [UInt8](repeating: 0, count: side * side)
    let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let ctx = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        // The middle 70% across and the lower 75%: past sidebars' edges and under the title bar.
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard let middle = image.cropping(to: CGRect(x: w * 0.25, y: h * 0.2, width: w * 0.7, height: h * 0.75)) else { return false }
        ctx.interpolationQuality = .low
        ctx.draw(middle, in: CGRect(x: 0, y: 0, width: side, height: side))
        return true
    }
    return ok ? pixels : nil
}

func isDrawn(_ p: [UInt8]) -> Bool {
    var low = 255, high = 0
    for v in p { low = min(low, Int(v)); high = max(high, Int(v)) }
    return high - low > 24
}

func differs(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    var changed = 0
    for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 6 { changed += 1 }
    return changed > a.count / 500
}

func footprintMB(_ pids: Set<pid_t>) -> Double {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/footprint")
    task.arguments = pids.map { String($0) }
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = Pipe()
    guard (try? task.run()) != nil else { return 0 }
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    var total = 0.0
    for line in text.split(separator: "\n") where line.contains("Footprint:") {
        let words = line.split(separator: " ").map(String.init)
        guard let at = words.firstIndex(of: "Footprint:"), at + 2 < words.count, let value = Double(words[at + 1]) else { continue }
        switch words[at + 2] { case "KB": total += value / 1024; case "GB": total += value * 1024; default: total += value }
    }
    return total
}

/// The app's processes and those started on its behalf: XPC helpers name the app as responsible.
func family() -> Set<pid_t> {
    var pids = Set(running().map(\.processIdentifier))
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/ps")
    task.arguments = ["-axo", "pid=,ppid=,comm="]
    let pipe = Pipe()
    task.standardOutput = pipe
    guard (try? task.run()) != nil else { return pids }
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    let inside = appURL.resolvingSymlinksInPath().path + "/"
    for line in text.split(separator: "\n") {
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3, let pid = pid_t(parts[0]), let parent = pid_t(parts[1]) else { continue }
        if pids.contains(parent) || parts[2].hasPrefix(inside) { pids.insert(pid) }
    }
    return pids
}

// An app that is already open belongs to whoever opened it, with whatever they have in it.
guard running().isEmpty else { print("SKIPPED \(appURL.deletingPathExtension().lastPathComponent): already running, and this would quit it"); exit(3) }

var rows: [(window: Double, content: Double, settled: Double, memory: Double)] = []
for run in 0..<runs {
    quit()
    known = [:]
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    config.addsToRecentItems = false
    let start = now()
    NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: config) { _, _ in }
    var windowAt: Double?, contentAt: Double?, lastChange = start, previous: [UInt8]?
    var frames = 0, missed = 0
    let deadline = start + 20_000
    while now() < deadline {
        let pids = Set(running().map(\.processIdentifier))
        if let found = window(of: pids) {
            if windowAt == nil { windowAt = now() }
            guard let pixels = sample(found.id) else { missed += 1; usleep(8_000); continue }
            do {
                frames += 1
                let at = now()
                if contentAt == nil, isDrawn(pixels) { contentAt = at }
                if let previous, differs(previous, pixels) { lastChange = at }
                if previous == nil { lastChange = at }
                previous = pixels
                if contentAt != nil, at - lastChange > 400 { break }
            }
        }
        usleep(8_000)
    }
    usleep(300_000)
    let processes = family()
    if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil {
        for pid in processes.sorted() { print(String(format: "    pid %d  %.0f MB", pid, footprintMB([pid]))) }
    }
    // One at a time: asked about several, the tool adds a line for their total, which would count everything twice.
    let memory = processes.reduce(0) { $0 + footprintMB([$1]) }
    let row = (windowAt.map { $0 - start } ?? -1, contentAt.map { $0 - start } ?? -1, lastChange - start, memory)
    if row.1 >= 0 { rows.append(row) }
    print(String(format: "run %d  window %5.0f  content %5.0f  settled %5.0f  memory %5.0f MB  (%d frames read, %d not)", run + 1, row.0, row.1, row.2, row.3, frames, missed))
    if row.1 < 0 { print("       not counted: " + (windowAt == nil ? "no window appeared in 20 s" : frames == 0 ? "the window could not be read" : "nothing was drawn in the window in 20 s")) }
}
quit()
func median(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
guard !rows.isEmpty else { print("NO RESULT \(appURL.deletingPathExtension().lastPathComponent) | \(fileURL.lastPathComponent) | no run showed content within 20 s"); exit(1) }
print(String(format: "MEDIAN of %d %@ | %@ | window %.0f ms | content %.0f ms | settled %.0f ms | memory %.0f MB",
             rows.count, appURL.deletingPathExtension().lastPathComponent, fileURL.lastPathComponent,
             median(rows.map(\.window)), median(rows.map(\.content)), median(rows.map(\.settled)), median(rows.map(\.memory))))
