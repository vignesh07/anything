import AppKit

/// Reporting a problem. Updates themselves are Sparkle's business: see `AppDelegate.updater`.
enum Updates {
    static let repository = "vignesh07/anything"
    static var releasesPage: URL { URL(string: "https://github.com/\(repository)/releases/latest")! }
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    static var testOpened: [URL] = []

    private static func open(_ url: URL) {
        testOpened.append(url)
        if !UITest.running { NSWorkspace.shared.open(url) }
    }

    // MARK: Reporting a problem

    /// What the app knows that a report needs: its version, the system and the chip, and the kind
    /// of thing that was open. Never the file: no name, no path.
    static func facts(showing kind: String?) -> String {
        var system = utsname()
        uname(&system)
        let chip = withUnsafePointer(to: &system.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "Anything \(current) (\(build)) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(chip)\n"
            + "Looking at: \(PhotoFacts.clean(kind, limit: 80) ?? "nothing open")"
    }

    /// The whole of a report as it will be posted: what the user wrote, then the facts.
    static func report(details: String, showing kind: String?) -> String {
        let written = String(details.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        return (written.isEmpty ? "**What happened**\n\n\n**What I expected**\n\n\n**Steps to make it happen again**\n1." : written)
            + "\n\n---\n" + facts(showing: kind)
            + "\n\nIf the app quit unexpectedly, the report is in Console ▸ Crash Reports: please attach it."
    }

    /// The page for a new issue with the report filled in. Nothing is sent by the app: the page
    /// opens in the user's browser, where they can read every word before choosing to submit it.
    static func problemPage(title: String = "", details: String = "", showing kind: String?) -> URL {
        var parts = URLComponents(string: "https://github.com/\(repository)/issues/new")!
        var items = [URLQueryItem(name: "labels", value: "bug"), URLQueryItem(name: "body", value: report(details: details, showing: kind))]
        let heading = PhotoFacts.clean(title, limit: 120) ?? ""
        if !heading.isEmpty { items.insert(URLQueryItem(name: "title", value: heading), at: 0) }
        parts.queryItems = items
        return parts.url ?? releasesPage
    }

    /// Asks what went wrong, in the app, shows what will be sent with it, and hands the finished
    /// report to GitHub in the browser. Filing it from here would need a GitHub login kept in the
    /// app, its own or each user's, and the app sending on its own account: this way it holds
    /// none and sends nothing.
    static func reportProblem(showing kind: String?) {
        if UITest.running { return open(problemPage(showing: kind)) }
        let alert = NSAlert()
        alert.icon = NSImage(systemSymbolName: "ladybug", accessibilityDescription: nil)
        alert.messageText = "Report a problem"
        alert.informativeText = "Say what happened. The next step opens GitHub with this filled in, for you to read and submit; you need a GitHub account for that. Nothing is sent from the app."
        let width: CGFloat = 440
        let title = NSTextField(frame: NSRect(x: 0, y: 196, width: width, height: 24))
        title.placeholderString = "A short title"
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 52, width: width, height: 136))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 136))
        text.isRichText = false
        text.font = .systemFont(ofSize: 13)
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.string = "What happened:\n\nWhat I expected:\n\nSteps to make it happen again:\n1. "
        scroll.documentView = text
        let included = NSTextField(wrappingLabelWithString: "Sent with it: " + facts(showing: kind).replacingOccurrences(of: "\n", with: " · ") + ". No file name or path.")
        included.font = .systemFont(ofSize: 11)
        included.textColor = .secondaryLabelColor
        included.frame = NSRect(x: 0, y: 0, width: width, height: 44)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 224))
        box.addSubview(title)
        box.addSubview(scroll)
        box.addSubview(included)
        alert.accessoryView = box
        alert.addButton(withTitle: "Continue on GitHub")
        alert.addButton(withTitle: "Copy Report")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = title
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            open(problemPage(title: title.stringValue, details: text.string, showing: kind))
        case .alertSecondButtonReturn:
            // For sending some other way, by someone with no GitHub account.
            clipboard.clearContents()
            clipboard.setString((title.stringValue.isEmpty ? "" : title.stringValue + "\n\n") + report(details: text.string, showing: kind), forType: .string)
        default:
            break
        }
    }
}
