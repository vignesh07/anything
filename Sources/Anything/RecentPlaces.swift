import AppKit

/// Access to a place outside the sandbox, given back by a bookmark. It lasts as long as this
/// object does: the window showing the place holds it, and letting go of it gives the access up.
/// Every start is matched by a stop that way, without anyone having to count.
final class ScopedAccess {
    let url: URL
    private let started: Bool
    private static let lock = NSLock()
    private static var count = 0

    /// How many places are being reached through a bookmark right now.
    static var live: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    init(_ url: URL) {
        self.url = url
        started = url.startAccessingSecurityScopedResource()
        if started { Self.adjust(1) }
    }

    deinit {
        guard started else { return }
        url.stopAccessingSecurityScopedResource()
        Self.adjust(-1)
    }

    private static func adjust(_ by: Int) {
        lock.lock()
        count += by
        lock.unlock()
    }
}

/// The files and folders the user opened lately, most recent first.
///
/// A sandboxed app loses its access to a place the user chose when it quits. What it may keep is
/// a bookmark: a token made while it had access, which the system will turn back into access for
/// this app alone, and here for reading only. Bookmarks are kept in the app's preferences and
/// name places; nothing of a file's contents is in one, and resolving one opens nothing.
enum RecentPlaces {
    struct Place: Equatable {
        let path: String
        let isFolder: Bool
        let bookmark: Data

        var name: String { (path as NSString).lastPathComponent }
    }

    static let didChange = Notification.Name("RecentPlacesDidChange")
    static let limit = 10
    /// Where the list is kept. Tests name a key of their own, so the user's list is never theirs to change.
    static var key = UserDefaults.standard.string(forKey: "RecentPlacesKey") ?? "RecentPlaces"
    /// Bookmarks are made one at a time and in the order asked for, so the last place opened ends up first.
    private static let work = DispatchQueue(label: "app.anything.recent-places", qos: .utility)

    /// Main thread only, like everything that changes the list.
    static var all: [Place] {
        get {
            (UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? []).compactMap {
                guard let path = $0["path"] as? String, let bookmark = $0["bookmark"] as? Data else { return nil }
                return Place(path: path, isFolder: $0["folder"] as? Bool ?? false, bookmark: bookmark)
            }
        }
        set {
            let kept = newValue.prefix(limit).map { ["path": $0.path, "folder": $0.isFolder, "bookmark": $0.bookmark] as [String: Any] }
            if kept.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(kept, forKey: key) }
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    static func path(of url: URL) -> String { url.standardizedFileURL.path }

    /// Remembers a place the app has access to at this moment. `first` is false for a place the
    /// user gave access to without opening it, which must not become the one reopened at launch.
    /// `holding` keeps a place reached through a bookmark reachable until its new bookmark is made.
    static func note(_ url: URL, first: Bool = true, holding: ScopedAccess? = nil) {
        let path = path(of: url)
        work.async {
            // Making a bookmark reads the file system, which on a slow disk is no work for the main thread.
            var st = stat()
            let exists = stat(path, &st) == 0
            let bookmark = exists ? try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                          includingResourceValuesForKeys: nil, relativeTo: nil) : nil
            DispatchQueue.main.async {
                _ = holding
                var places = all
                let known = places.firstIndex { $0.path == path }
                // A place whose bookmark cannot be made again keeps the one it has.
                guard let place = bookmark.map({ Place(path: path, isFolder: (st.st_mode & S_IFMT) == S_IFDIR, bookmark: $0) })
                    ?? known.map({ places[$0] }) else { return }
                if let known { places.remove(at: known) }
                places.insert(place, at: first || known == 0 ? 0 : min(1, places.count))
                all = places
            }
        }
    }

    static func forget(_ path: String) {
        let places = all
        if places.contains(where: { $0.path == path }) { all = places.filter { $0.path != path } }
        if roots.contains(where: { $0.path == path }) { roots = roots.filter { $0.path != path } }
    }

    /// Deletes every stored bookmark.
    static func clear() {
        all = []
        roots = []
    }

    /// Folders the user has said the app may browse: their home folder, a disk. Kept apart from
    /// the recent places, which push one another out, so that being allowed to browse lasts.
    static var roots: [Place] {
        get {
            (UserDefaults.standard.array(forKey: key + "Roots") as? [[String: Any]] ?? []).compactMap {
                guard let path = $0["path"] as? String, let bookmark = $0["bookmark"] as? Data else { return nil }
                return Place(path: path, isFolder: true, bookmark: bookmark)
            }
        }
        set {
            let kept = newValue.prefix(12).map { ["path": $0.path, "bookmark": $0.bookmark] as [String: Any] }
            if kept.isEmpty { UserDefaults.standard.removeObject(forKey: key + "Roots") } else { UserDefaults.standard.set(kept, forKey: key + "Roots") }
        }
    }

    /// Remembers a folder the user has just allowed the app to browse, while it can be reached.
    static func allow(_ folder: URL) {
        let path = path(of: folder)
        work.async {
            guard let bookmark = try? folder.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                         includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
            DispatchQueue.main.async { roots = [Place(path: path, isFolder: true, bookmark: bookmark)] + roots.filter { $0.path != path } }
        }
    }

    /// The folder among them that contains `folder`, or is it, so that its bookmark reaches it.
    static func covering(_ folder: URL) -> Place? {
        let path = path(of: folder)
        return (roots + all).first { $0.isFolder && (path == $0.path || $0.path == "/" || path.hasPrefix($0.path + "/")) }
    }

    /// Test seam: how long the system takes to answer, as it might for a disk that has stopped responding.
    static var testStall: TimeInterval = 0

    /// Turns a stored bookmark back into access, off the main thread, and answers on it exactly
    /// once: with nil for a place that is gone, whose bookmark is then dropped, and with nil
    /// after `patience` for one that has not answered, such as a file server that stopped
    /// responding. Access that arrives after that is given straight back.
    /// Whether the disk a path was on is attached. Other disks are mounted under /Volumes by name;
    /// anything else is on the disk the system runs from.
    static func diskAttached(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "Volumes" else { return true }
        var st = stat()
        return stat("/Volumes/" + parts[1], &st) == 0
    }

    static func resolve(_ place: Place, patience: TimeInterval = 5, reply: @escaping (ScopedAccess?) -> Void) {
        // Let go of once used, so that nothing the caller gave is kept until the patience runs out.
        var waiting: ((ScopedAccess?) -> Void)? = reply
        let answer: (ScopedAccess?) -> Void = { access in
            let reply = waiting
            waiting = nil
            reply?(access)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + patience) { answer(nil) }
        let stall = testStall
        DispatchQueue.global(qos: .userInitiated).async {
            if stall > 0 { Thread.sleep(forTimeInterval: stall) }
            var stale = false
            // No interface and no mounting: a place on a disk that is not attached fails here at
            // once, rather than putting up a window or waiting for a server.
            let url = try? URL(resolvingBookmarkData: place.bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
            var access = url.map(ScopedAccess.init)
            var st = stat()
            // Asking whether it is still there reads no contents, and downloads nothing from the cloud.
            if let found = access, stat(found.url.path, &st) != 0 { access = nil }
            let outdated = stale
            // A place on a disk that is not plugged in is not gone, only out of reach: it is kept
            // for when the disk comes back, and forgotten only if its disk is here without it.
            let reachable = access != nil || diskAttached(place.path)
            DispatchQueue.main.async {
                guard let access else {
                    if reachable { forget(place.path) }
                    return answer(nil)
                }
                // A bookmark follows its file when it is moved or renamed, and one the system calls
                // stale will stop working: either way it is made again while the place is in reach.
                if outdated || path(of: access.url) != place.path {
                    let head = all.first == place
                    forget(place.path)
                    note(access.url, first: head, holding: access)
                }
                answer(access)
            }
        }
    }
}
