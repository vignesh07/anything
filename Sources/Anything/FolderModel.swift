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
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.testScans += 1
                if !unchanged {
                    self.all = found.entries
                    self.total = found.total
                    self.photoCount = found.photos
                    self.fileCount = found.entries.count - folders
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
        onChange?()
    }

    // Test support
    /// Reads that have finished, and how many of them changed the listing.
    private(set) var testScans = 0
    private(set) var testChanges = 0
    /// Names every read reports as kept in the cloud, since a test cannot put a file there.
    static var testCloudOnly: Set<String> = []
}
