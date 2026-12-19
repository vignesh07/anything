import AppKit

/// `-Soak <seconds>` on the command line drives the window the app opened as a person in a hurry
/// would, for that long: scrolls a folder from end to end, opens photos, steps through them,
/// zooms, shows the info panel, changes the order and the view, and goes back. It is how the app
/// is worked hard on a real folder, which the tests' own made-up folders cannot stand in for.
///
/// It writes soak.txt in the app's temporary folder as it goes: what it did, the longest the main
/// thread was ever held up, and the app's own memory at its highest. `scripts/soak.sh` runs it
/// and watches from outside what the app cannot see of itself.
enum Soak {
    private static var began = 0.0
    private static var actions = 0
    private static var worstStall = 0.0
    private static var worstDuring = ""
    private static var doing = "starting"
    private static var peak: UInt64 = 0
    private static var lastBeat = 0.0
    private static let lock = NSLock()

    static var seconds: Double? {
        (UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["Soak"] as? String).flatMap(Double.init)
    }

    static func start() {
        guard let length = seconds, length > 0 else { return }
        began = CACurrentMediaTime()
        lastBeat = began
        // A thread of its own asks the main thread the time, over and over. How long an answer
        // takes is how long the app would have ignored a click.
        Thread.detachNewThread {
            while CACurrentMediaTime() - began < length + 5 {
                let asked = CACurrentMediaTime()
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                while answered.wait(timeout: .now() + 0.25) == .timedOut { note(stall: CACurrentMediaTime() - asked, final: false) }
                note(stall: CACurrentMediaTime() - asked, final: true)
                usleep(5_000)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { step(until: began + length) }
    }

    private static func note(stall: Double, final: Bool) {
        lock.lock()
        if stall > worstStall { (worstStall, worstDuring) = (stall, doing) }
        lock.unlock()
        // Written while still held up, so that a freeze leaves a record of what it was doing.
        if !final { write(finished: false) }
    }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func write(finished: Bool) {
        lock.lock()
        let text = String(format: "%@ after %.0f s\nactions: %d\nlast action: %@\nlongest the main thread was held up: %.0f ms, while: %@\napp's own memory at its highest: %.0f MB\n",
                          finished ? "finished" : "running", CACurrentMediaTime() - began, actions, doing, worstStall * 1000, worstDuring, Double(peak) / 1_048_576)
        lock.unlock()
        try? Data(text.utf8).write(to: FileManager.default.temporaryDirectory.appendingPathComponent("soak.txt"))
    }

    private static var phase = 0
    private static var stepsLeft = 0
    private static var scrollTo = 0

    private static func step(until end: Double) {
        peak = max(peak, footprint())
        guard CACurrentMediaTime() < end, let window = DocumentWindowController.all.last else {
            lock.lock(); doing = "done"; lock.unlock()
            write(finished: true)
            return NSApp.terminate(nil)
        }
        var pause = 0.03
        func say(_ what: String) { lock.lock(); doing = what; actions += 1; lock.unlock() }
        if let grid = window.testContent as? PhotoGridView {
            let count = grid.testNames.count
            switch phase % 6 {
            case 0:
                // Down through the folder a screen or so at a time, faster than pictures can be made.
                say("scrolling the grid down, at item \(scrollTo) of \(count)")
                grid.testScroll(toItem: scrollTo)
                scrollTo += max(8, count / 120)
                if scrollTo >= count { scrollTo = max(0, count - 1); phase += 1 }
            case 1:
                say("scrolling the grid back up, at item \(scrollTo)")
                grid.testScroll(toItem: scrollTo)
                scrollTo -= max(8, count / 60)
                if scrollTo <= 0 { scrollTo = 0; phase += 1 }
            case 2:
                say("resting on the grid")
                pause = 1.2
                phase += 1
            case 3:
                // Open a photo part of the way down, and step from there.
                let names = grid.testNames
                let from = min(count - 1, max(0, count / 3 + (phase * 37) % max(1, count / 3)))
                let pick = (from..<count).first { index in ["jpg", "jpeg", "heic", "nef", "cr2", "arw", "dng", "png"].contains((names[index] as NSString).pathExtension.lowercased()) }
                say("opening \(pick.map { "item \($0)" } ?? "nothing: no photo found")")
                if let pick, let root = window.testFolderModel?.url {
                    window.navigate(to: root.appendingPathComponent(names[pick]))
                    stepsLeft = 150
                    pause = 0.3
                }
                phase += 1
            case 4:
                say("changing the order")
                let orders: [FolderSort] = [.modified, .size, .kind, .name]
                (NSApp.delegate as? AppDelegate)?.sort(by: orders[(phase / 6) % orders.count], ascending: (phase / 6) % 2 == 0)
                pause = 0.5
                phase += 1
            default:
                say("switching to the list and back")
                window.testChooseMode(0)
                pause = 0.6
                phase += 1
            }
        } else if let picture = window.testContent as? ImageContentView {
            if stepsLeft > 0 {
                stepsLeft -= 1
                switch stepsLeft {
                case 100:
                    say("zooming in")
                    picture.testZoom(to: 1, x: 0.5, y: 0.5)
                    pause = 0.4
                case 70:
                    say("showing the info panel")
                    window.togglePhotoInfo(nil)
                    pause = 0.3
                case 40:
                    say("zooming back out and hiding the info panel")
                    picture.zoomFit(nil)
                    window.togglePhotoInfo(nil)
                    pause = 0.3
                default:
                    // Mostly forward and fast; now and then a pause long enough for the file to be opened.
                    say("stepping \(stepsLeft % 23 == 0 ? "back" : "forward"), \(stepsLeft) to go")
                    window.stepPhoto(stepsLeft % 23 == 0 ? -1 : 1)
                    pause = stepsLeft % 17 == 0 ? 0.35 : 0.016
                }
            } else {
                say("going back to the folder")
                window.goBack(nil)
                pause = 0.8
            }
        } else if window.testContent is FolderContentView {
            say("switching to the grid")
            window.testChooseMode(1)
            pause = 0.8
            // A folder with no photos stays a list: nothing more to do there but wait the time out.
        } else {
            say("waiting for a folder")
            pause = 0.3
        }
        if actions % 50 == 0 { write(finished: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + pause) { step(until: end) }
    }
}
