import Foundation

/// `-Trace 1` on the command line writes, to trace.txt in the app's temporary folder, how long
/// after the process started each step of opening a file was reached. It is how the time between
/// a double-click and a picture is accounted for; without the argument it costs one check.
enum Trace {
    static let on = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["Trace"] != nil
    private static var lines: [String] = []
    private static let lock = NSLock()

    /// Seconds since the kernel started this process, which is before any of its code ran.
    static func processAge() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let started = info.kp_proc.p_starttime
        return Date().timeIntervalSince1970 - (Double(started.tv_sec) + Double(started.tv_usec) / 1e6)
    }

    static func mark(_ what: @autoclosure () -> String) {
        guard on else { return }
        let line = String(format: "%7.1f ms  %@", processAge() * 1000, what())
        lock.lock()
        lines.append(line)
        let text = lines.joined(separator: "\n") + "\n"
        lock.unlock()
        try? Data(text.utf8).write(to: FileManager.default.temporaryDirectory.appendingPathComponent("trace.txt"))
    }
}
