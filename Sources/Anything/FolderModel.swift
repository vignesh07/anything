import Foundation

/// One folder's entries, read once and shared by every view of that folder. Like the views, it
/// reads only names, sizes and dates; nothing here opens a file.
///
/// The window keeps the model while a file from the folder is on screen, so going back finds the
/// listing, its filter, its scroll position and its selection as they were left. Main thread only.
final class FolderModel {
    let url: URL
    /// Everything the last read returned, folders first, in listing order.
    private(set) var all: [DirEntry] = []
    /// What a view shows: `all`, narrowed by the filter.
    private(set) var entries: [DirEntry] = []
    /// How many items the folder holds, which can be more than were read.
    private(set) var total = 0
    private(set) var query = ""
    /// How many of `all` are photos, and how many are files of any kind.
    private(set) var photoCount = 0
    private var fileCount = 0
    /// False until the folder has been read once.
    private(set) var isLoaded = false
    /// Called after `entries` changed. One view shows a model at a time, and it sets this.
    var onChange: (() -> Void)?
    /// Where the view that last showed this folder was scrolled to, as the item at its top edge
    /// (fractional), and what was selected in it. A view writes these as it leaves and reads them
    /// as it arrives; counting in items lets a list and a grid hand the position to each other.
    var top: Double = 0
    var selectedNames: Set<String> = []
    /// Set when the selection was changed from outside the view, as by stepping through photos:
    /// the view that shows the folder next brings the selection into sight.
    var revealsSelection = false

    private var waiting: [() -> Void] = []
    private var watcher: DispatchSourceFileSystemObject?
    private var rescanPending = false
    private var scanning = false
    private var scanAgain = false

    init(url: URL) {
        self.url = url
        rescan()
        watch()
    }

    deinit { watcher?.cancel() }

    /// Whether a folder that is mostly photos opens as a grid without being asked. On unless
    /// the user turns it off; a folder's own remembered choice comes before this either way.
    static var opensPhotoFoldersAsGrid: Bool {
        get { UserDefaults.standard.object(forKey: "GridForPhotoFolders") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "GridForPhotoFolders") }
    }

    /// Whether a camera's RAW file and the JPEG it wrote beside it are shown as one photo in the
    /// grid. Off unless asked for: a viewer shows what is on the disk. The list always shows both.
    static var stacksRawWithJpeg: Bool {
        get { UserDefaults.standard.bool(forKey: "StackRawWithJpeg") }
        set { UserDefaults.standard.set(newValue, forKey: "StackRawWithJpeg") }
    }

    /// RAW files that stand behind a picture of the same name, by name, and for each such picture
    /// the RAW files behind it. Empty unless stacking is on.
    private(set) var stackedAway: Set<String> = []
    private(set) var stackBehind: [String: [String]] = [:]
    /// What the grid shows: `entries`, less the RAW files that are stacked.
    private(set) var gridEntries: [DirEntry] = []

    private static let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "pef", "srw"]
    private static let finishedExtensions: Set<String> = ["jpg", "jpeg", "heic"]

    /// Pairs RAW files with the finished picture a camera wrote under the same name, whatever the
    /// case of either: DSC_0118.NEF with DSC_0118.JPG. A RAW file with no such picture, and a
    /// picture with no RAW file, are left as they are.
    static func stacks(in entries: [DirEntry]) -> (away: Set<String>, behind: [String: [String]]) {
        var finished: [String: String] = [:]
        var raws: [(base: String, name: String)] = []
        for entry in entries where entry.isPhoto && !entry.isFolder {
            guard let dot = entry.name.lastIndex(of: "."), dot != entry.name.startIndex else { continue }
            let kind = entry.name[entry.name.index(after: dot)...].lowercased()
            let base = entry.name[..<dot].lowercased()
            if finishedExtensions.contains(kind) {
                // A JPEG before a HEIC of the same name, and otherwise the first met.
                if finished[base] == nil || kind != "heic" && finished[base]!.lowercased().hasSuffix("heic") { finished[base] = entry.name }
            } else if rawExtensions.contains(kind) {
                raws.append((base, entry.name))
            }
        }
        var away = Set<String>(), behind: [String: [String]] = [:]
        for raw in raws {
            guard let front = finished[raw.base] else { continue }
            away.insert(raw.name)
            behind[front, default: []].append(raw.name)
        }
        return (away, behind)
    }

    /// Works the stacks out again, as when the preference changes.
    func restack() {
        (stackedAway, stackBehind) = Self.stacksRawWithJpeg ? Self.stacks(in: all) : ([], [:])
        apply()
    }

    /// How to show this folder when the user has not said: a grid once at least half of eight
    /// or more files are photos, a list otherwise. Folders inside it do not count either way.
    var suggestedMode: FolderMode {
        Self.opensPhotoFoldersAsGrid && fileCount >= 8 && photoCount * 2 >= fileCount ? .grid : .list
    }

    /// Runs `body` once the folder has been read: now if it already has been.
    func whenLoaded(_ body: @escaping () -> Void) {
        if isLoaded { body() } else { waiting.append(body) }
    }

    /// Reads the folder again, off the main thread. One read runs at a time and a request made
    /// meanwhile is folded into one more, so results land in order and a folder that changes
    /// faster than it can be read still gets shown.
    func rescan() {
        guard !scanning else {
            scanAgain = true
            return
        }
        scanning = true
        let url = url, known = isLoaded ? all : nil, knownTotal = total, cloud = Self.testCloudOnly
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var found = DirectoryScanner.scan(url)
            if !cloud.isEmpty { found.entries = found.entries.map { cloud.contains($0.name) ? $0.markedCloudOnly() : $0 } }
            let folders = found.entries.firstIndex { !$0.isFolder } ?? found.entries.count
            // Most re-reads find what is already shown: a hidden file was written, or the folder
            // was only being checked on the way back to it. Those must not disturb the views.
            let unchanged = known.map { found.total == knownTotal && Self.same($0, found.entries) } ?? false
            // Worked out here, with the read, so that a large folder costs the main thread nothing.
            let stacks = !unchanged && Self.stacksRawWithJpeg ? Self.stacks(in: found.entries) : ([], [:])
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.testScans += 1
                if !unchanged {
                    self.all = found.entries
                    self.total = found.total
                    self.photoCount = found.photos
                    self.fileCount = found.entries.count - folders
                    (self.stackedAway, self.stackBehind) = Self.stacksRawWithJpeg ? stacks : ([], [:])
                    self.testChanges += 1
                    self.apply()
                }
                if !self.isLoaded {
                    self.isLoaded = true
                    let ready = self.waiting
                    self.waiting = []
                    ready.forEach { $0() }
                }
                if self.scanAgain {
                    self.scanAgain = false
                    self.rescan()
                }
            }
        }
    }

    private static func same(_ a: [DirEntry], _ b: [DirEntry]) -> Bool {
        guard a.count == b.count else { return false }
        for i in a.indices {
            let x = a[i], y = b[i]
            if x.size != y.size || x.modified != y.modified || x.isFolder != y.isFolder || x.isCloudOnly != y.isCloudOnly
                || x.isPhoto != y.isPhoto || x.name != y.name { return false }
        }
        return true
    }

    /// Keeps the listing current as files are added, removed or renamed, without polling:
    /// the kernel reports changes to the folder, and bursts are folded into one re-read.
    private func watch() {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, !self.rescanPending else { return }
            self.rescanPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.rescanPending = false
                self?.rescan()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    /// Narrows the listing to names containing `text`, ignoring case.
    func filter(_ text: String) {
        guard text != query else { return }
        // Typing one more character can only narrow the result, so search what is already shown.
        let narrowing = !query.isEmpty && text.hasPrefix(query)
        query = text
        apply(from: narrowing ? entries : all)
    }

    private func apply(from source: [DirEntry]? = nil) {
        entries = query.isEmpty ? all : DirectoryScanner.filter(source ?? all, query: query)
        gridEntries = stackedAway.isEmpty ? entries : entries.filter { !stackedAway.contains($0.name) }
        onChange?()
    }

    // Test support
    /// Reads that have finished, and how many of them changed the listing.
    private(set) var testScans = 0
    private(set) var testChanges = 0
    /// Names every read reports as kept in the cloud, since a test cannot put a file there.
    static var testCloudOnly: Set<String> = []
}
