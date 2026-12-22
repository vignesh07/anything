import AppKit

/// The two things the app says to the outside world, both to GitHub and both by request or by a
/// setting that says so: asking whether a newer version exists, and opening a page on which the
/// user can report a problem.
///
/// Asking about a new version is the only connection the app itself ever makes. It sends
/// nothing but the request: no identifier, no list of files, no cookie. What comes back is
/// treated as untrusted text: a version number is read out of it and compared, the notes are
/// stripped to plain text, and the page that is then opened is one this code names, not one
/// the answer supplies.
enum Updates {
    static let repository = "vignesh07/anything"
    static var releasesPage: URL { URL(string: "https://github.com/\(repository)/releases/latest")! }
    private static var latest: URL { URL(string: "https://api.github.com/repos/\(repository)/releases/latest")! }

    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// On unless turned off: a first version with no way to hear of a fix would stay as it is on every Mac that has it.
    static var checksAutomatically: Bool {
        get { UserDefaults.standard.object(forKey: "CheckForUpdates") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "CheckForUpdates") }
    }

    /// The numbers of a version, "v0.10.2" as [0, 10, 2]. Nil for anything that is not numbers and dots.
    static func numbers(_ version: String) -> [Int]? {
        var text = Substring(version.trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("v") || text.hasPrefix("V") { text = text.dropFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var found: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 6, part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part) else { return nil }
            found.append(n)
        }
        return found
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let a = numbers(candidate), let b = numbers(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// The version and notes of a release, out of GitHub's answer. Nil if the answer is not one,
    /// is a draft or a pre-release, or names a version that is not numbers.
    static func release(from data: Data) -> (version: String, notes: String)? {
        guard data.count < 1 << 20, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String, let parts = numbers(tag),
              json["draft"] as? Bool != true, json["prerelease"] as? Bool != true else { return nil }
        let notes = (json["body"] as? String ?? "").split(whereSeparator: \.isNewline).prefix(12)
            .compactMap { PhotoFacts.clean(String($0), limit: 160) }.joined(separator: "\n")
        return (parts.map(String.init).joined(separator: "."), notes)
    }

    /// Test seam: stands in for the network.
    static var testFetch: ((URL, @escaping (Data?) -> Void) -> Void)?
    static var testShown: [String] = []
    static var testOpened: [URL] = []

    private static func fetch(_ done: @escaping (Data?) -> Void) {
        if let testFetch { return testFetch(latest, done) }
        var request = URLRequest(url: latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Anything/\(current)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request) { data, response, _ in
            done((response as? HTTPURLResponse)?.statusCode == 200 ? data : nil)
            session.finishTasksAndInvalidate()
        }.resume()
    }

    /// Asks now. When the user asked, every outcome is said; otherwise only a newer version is.
    static func check(userAsked: Bool) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "LastUpdateCheck")
        fetch { data in
            DispatchQueue.main.async {
                guard let data, let found = release(from: data) else {
                    if userAsked { say("Could not check for a new version", "GitHub did not answer, or there is no release yet. You can look yourself on the releases page.", offer: true) }
                    return
                }
                if isNewer(found.version, than: current) {
                    say("Anything \(found.version) is available", "You have \(current)." + (found.notes.isEmpty ? "" : "\n\n\(found.notes)"), offer: true)
                } else if userAsked {
                    say("You have the latest version", "Anything \(current) is the newest there is.", offer: false)
                }
            }
        }
    }

    /// At launch: at most once a day, and not at all if the setting is off.
    static func checkIfDue() {
        guard checksAutomatically else { return }
        let last = UserDefaults.standard.double(forKey: "LastUpdateCheck")
        if Date().timeIntervalSince1970 - last > 86_400 { check(userAsked: false) }
    }

    private static func say(_ title: String, _ detail: String, offer: Bool) {
        testShown.append(title)
        if testFetch != nil { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        if offer { alert.addButton(withTitle: "Open the Releases Page") }
        alert.addButton(withTitle: offer ? "Later" : "OK")
        if alert.runModal() == .alertFirstButtonReturn, offer { open(releasesPage) }
    }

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
