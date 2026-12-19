import AppKit
import IOSurface
import Shared

/// Gets small pictures of photos for the grid, from the thumbnail renderers. The app opens each
/// file and hands over the descriptor; what comes back is a surface of pixels, checked before use.
///
/// Views say which pictures they want, most wanted first, and say it again whenever that changes.
/// Nothing is queued: a request is only made when a worker is free to take it, so a picture that
/// scrolled away before its turn was never sent anywhere. One for the whole app, main thread only.
final class ThumbnailLoader {
    static let shared = ThumbnailLoader()

    /// A file as the folder listing described it. A file that changes gets a new size or date and
    /// so a new identity; what was made from the old one is simply never asked for again.
    struct File: Hashable {
        let path: String
        let size: Int64
        let modified: Double
        /// Worked out once. A file is looked up many times for each time it is described, and
        /// hashing a whole path on every one of those is most of what a lookup would cost.
        private let hash: Int

        init(path: String, size: Int64, modified: Double) {
            self.path = path
            self.size = size
            self.modified = modified
            var hasher = Hasher()
            hasher.combine(path)
            hasher.combine(size)
            hasher.combine(modified)
            hash = hasher.finalize()
        }

        /// A file in a folder as the listing described it. The grid and the viewer must describe
        /// the same file the same way, or each would make its own pictures of it.
        init(folder: URL, entry: DirEntry) {
            let path = folder.path
            self.init(path: (path.hasSuffix("/") ? path : path + "/") + entry.name, size: entry.size,
                      modified: entry.modified?.timeIntervalSinceReferenceDate ?? 0)
        }

        static func == (a: File, b: File) -> Bool {
            a.hash == b.hash && a.size == b.size && a.modified == b.modified && a.path == b.path
        }

        func hash(into hasher: inout Hasher) { hasher.combine(hash) }
    }

    struct Key: Hashable {
        let file: File
        /// The longest edge asked for, in pixels.
        let tier: Int
    }

    struct Thumbnail {
        let surface: IOSurface
        /// The picture's own size, after orientation.
        let width: Int
        let height: Int
        /// False for a preview the file carried that is smaller than was asked for: it is shown
        /// at once, and the picture is decoded properly when there is time.
        let sharp: Bool
    }

    enum State {
        /// Not asked for yet, or on its way.
        case unknown
        case image(Thumbnail)
        /// No picture will come. `notAnImage` when the file is something else under a photo's name.
        case failed(notAnImage: Bool)
    }

    /// The sizes thumbnails are made at. A few fixed ones, so that zooming reuses what is cached.
    static let tiers = [160, 320, 640, 1024]
    /// The sizes a photo is made at to fill a window. The same renderers make them, so that the
    /// photos either side of the one showing can be ready before they are stepped to.
    static let viewerTiers = [2048, 3072]

    private enum Stage {
        /// The file carries no preview: only a decode will give a picture.
        case noPreview
        /// A carried preview is in hand, smaller than asked for.
        case preview
        case sharp
        case failed(notAnImage: Bool)
        /// The app could not open the file. Not held against it for long: see `resume`.
        case unreadable
    }

    private final class Entry {
        let key: Key
        var thumbnail: Thumbnail?
        var stage: Stage
        var cost = 0
        unowned(unsafe) var newer: Entry?
        unowned(unsafe) var older: Entry?

        init(key: Key, stage: Stage) {
            self.key = key
            self.stage = stage
        }
    }

    private struct Wants {
        weak var owner: AnyObject?
        var visible: [Key]
        var ahead: [Key]
        var resting: Bool
        var decodeAhead: Int
        var onArrive: () -> Void
        var stamp: Int
    }

    private struct Flight {
        let key: Key
        let embeddedOnly: Bool
        let worker: Int
        /// The only request its worker has, so that if the worker dies there is no doubt why.
        let alone: Bool
        var sent = false
    }

    private struct Reply {
        let token: Int
        let status: Int
        let surface: IOSurface?
        let width: Int
        let height: Int
    }

    // MARK: Cache

    /// Surfaces are counted by the memory behind them. 256 MB is about 800 tiles at 320 pixels.
    private static let budget = 256_000_000
    /// Results without a picture cost nothing to keep, but a folder can hold a million of them.
    private static let maxEntries = 100_000
    private var entries: [Key: Entry] = [:]
    private var newest: Entry?
    private var oldest: Entry?
    private var held = 0
    private var tiersHeld = Set<Int>()
    /// The window-size pictures held. Each is tens of megabytes, so only those a viewer has named are kept.
    private var large = Set<Key>()

    private func unlink(_ entry: Entry) {
        if let newer = entry.newer { newer.older = entry.older } else { newest = entry.older }
        if let older = entry.older { older.newer = entry.newer } else { oldest = entry.newer }
        entry.newer = nil
        entry.older = nil
    }

    private func touch(_ entry: Entry) {
        guard newest !== entry else { return }
        if entry.newer != nil || entry.older != nil || oldest === entry { unlink(entry) }
        entry.older = newest
        newest?.newer = entry
        newest = entry
        if oldest == nil { oldest = entry }
    }

    private func store(_ key: Key, _ stage: Stage, _ thumbnail: Thumbnail? = nil) {
        let entry = entries[key] ?? Entry(key: key, stage: stage)
        entries[key] = entry
        held -= entry.cost
        entry.stage = stage
        entry.thumbnail = thumbnail
        entry.cost = thumbnail?.surface.allocationSize ?? 0
        held += entry.cost
        if thumbnail != nil { tiersHeld.insert(key.tier) }
        if thumbnail != nil, key.tier > Self.tiers[Self.tiers.count - 1] { large.insert(key) }
        // One that arrives after its viewer has moved on is not kept.
        defer { if large.contains(key), !isKept(key) { trimLarge() } }
        touch(entry)
        // A surface dropped here stays alive for as long as a view is showing it.
        while held > Self.budget || entries.count > Self.maxEntries, let last = oldest, last !== entry {
            unlink(last)
            held -= last.cost
            entries[last.key] = nil
        }
    }

    func state(_ key: Key) -> State {
        if strikes[key.file, default: 0] >= 2 { return .failed(notAnImage: false) }
        guard let entry = entries[key] else { return .unknown }
        touch(entry)
        if let thumbnail = entry.thumbnail { return .image(thumbnail) }
        switch entry.stage {
        case .failed(let notAnImage): return .failed(notAnImage: notAnImage)
        case .unreadable: return .failed(notAnImage: false)
        default: return .unknown
        }
    }

    /// The same picture at another size, to show while the size asked for is on its way: the
    /// nearest larger one, or failing that the largest smaller one.
    func standIn(for key: Key) -> Thumbnail? {
        guard tiersHeld.contains(where: { $0 != key.tier }) else { return nil }
        let every = Self.tiers + Self.viewerTiers
        let larger = every.filter { $0 > key.tier }, smaller = every.filter { $0 < key.tier }.reversed()
        for tier in larger + smaller where tiersHeld.contains(tier) {
            if let found = entries[Key(file: key.file, tier: tier)]?.thumbnail { return found }
        }
        return nil
    }

    /// The largest picture of a file that is in hand, at whatever size it was made for.
    func held(_ file: File) -> Thumbnail? {
        for tier in (Self.tiers + Self.viewerTiers).reversed() where tiersHeld.contains(tier) {
            if let found = entries[Key(file: file, tier: tier)]?.thumbnail { return found }
        }
        return nil
    }

    // MARK: What is wanted

    private var wants: [ObjectIdentifier: Wants] = [:]
    private var stamp = 0

    /// Replaces everything `owner` wants. `visible` is what it is showing; `ahead` is what it will
    /// probably show next, nearest first. A carried preview is fetched for all of them. Pictures
    /// are only decoded once `resting` says the view has stopped moving, and then for what is
    /// visible and for as much of `ahead` again, which is the next screen.
    /// `decodeAhead` is how many of `ahead` to decode as well; left out, as many as are visible.
    func want(_ owner: AnyObject, visible: [Key], ahead: [Key], resting: Bool, decodeAhead: Int? = nil, onArrive: @escaping () -> Void) {
        stamp += 1
        wants[ObjectIdentifier(owner)] = Wants(owner: owner, visible: visible, ahead: ahead, resting: resting,
                                               decodeAhead: decodeAhead ?? visible.count, onArrive: onArrive, stamp: stamp)
        // What is on screen is the last thing to give up when memory runs short.
        for key in visible { if let entry = entries[key] { touch(entry) } }
        pump()
    }

    func forget(_ owner: AnyObject) {
        wants[ObjectIdentifier(owner)] = nil
        guard let left = largeKept.removeValue(forKey: ObjectIdentifier(owner)) else { return }
        // The viewer of the next photo replaces this one, and wants the pictures this one had
        // made ready for it: they are held until it has said so, or for a moment if none comes.
        departed.formUnion(left)
        departures += 1
        let mine = departures
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.departures == mine else { return }
            self.departed = []
            self.trimLarge()
        }
    }

    /// The window-size pictures each viewer has said it is using.
    private var largeKept: [ObjectIdentifier: Set<Key>] = [:]
    /// Those of viewers that have just gone.
    private var departed = Set<Key>()
    private var departures = 0

    /// Names the only window-size pictures `owner` still has a use for; the rest of its are let go.
    /// Stepping through a folder would otherwise push the grid's thumbnails out of the cache a
    /// screenful at a time.
    func keepLarge(_ keep: Set<Key>, for owner: AnyObject) {
        largeKept[ObjectIdentifier(owner)] = keep
        departed = []
        trimLarge()
    }

    private func isKept(_ key: Key) -> Bool { departed.contains(key) || largeKept.values.contains { $0.contains(key) } }

    private func trimLarge() {
        for key in large where !isKept(key) {
            if let entry = entries[key] {
                unlink(entry)
                held -= entry.cost
                entries[key] = nil
            }
            large.remove(key)
        }
    }

    var testLargeHeld: Int { large.count }

    // MARK: Workers

    private let workers: Int
    /// How many requests one worker is given at a time: enough between them to keep every core
    /// busy, and few enough that a picture which scrolled away is not waited for.
    private let credits: Int
    private var load: [Int]
    /// Workers that hold a request sent alone.
    private var reserved = Set<Int>()
    private var flights: [Int: Flight] = [:]
    private var flying: [Key: Int] = [:]
    private var nextToken = 0
    /// How many times a worker has died with this file in its hands. Once, and the file may only
    /// be sent alone; twice, alone, and it is never sent again.
    private var strikes: [File: Int] = [:]
    private var deaths: [Date] = []
    /// Thumbnail workers kept dying, so no more are asked for until a folder is opened again.
    private(set) var isPaused = false

    private let lock = NSLock()
    private var arrived: [Reply] = []
    private var opened: [(token: Int, descriptor: Int32)] = []
    private var drainScheduled = false
    private let openers: Openers

    private init() {
        workers = Renderer.shared.thumbnailWorkerCount
        credits = max(1, (ProcessInfo.processInfo.activeProcessorCount + workers - 1) / max(workers, 1))
        load = Array(repeating: 0, count: workers)
        openers = Openers(count: 2)
        openers.done = { [unowned self] token, descriptor in
            self.lock.lock()
            self.opened.append((token, descriptor))
            self.scheduleDrain()
            self.lock.unlock()
        }
        let center = NotificationCenter.default
        center.addObserver(forName: Renderer.thumbnailerDidReset, object: nil, queue: nil) { [unowned self] note in
            self.workerDied(note.userInfo?["worker"] as? Int)
        }
        // Work that was waiting for a worker can go on now that one is back.
        center.addObserver(forName: Renderer.thumbnailerDidReturn, object: nil, queue: nil) { [unowned self] _ in self.pump() }
    }

    /// A folder was opened: whatever went wrong before, try again.
    func resume() {
        isPaused = false
        deaths = []
        // A file the app could not open may be readable by now.
        for (key, entry) in entries {
            if case .unreadable = entry.stage {
                unlink(entry)
                entries[key] = nil
            }
        }
    }

    /// The next few requests worth making, in the order they should be made.
    private func candidates(_ limit: Int) -> [(key: Key, embeddedOnly: Bool)] {
        var found: [(Key, Bool)] = []
        var taken = Set<Key>()
        /// `decode` nil asks for the carried preview; otherwise for a decode, of the files that
        /// have a preview to show meanwhile (true) or of those that have nothing (false).
        func consider(_ key: Key, decode havingPreview: Bool?) {
            guard found.count < limit, flying[key] == nil, !taken.contains(key), strikes[key.file, default: 0] < 2 else { return }
            if let entry = entries[key] {
                switch (entry.stage, havingPreview) {
                case (.noPreview, false?), (.preview, true?): found.append((key, false))
                default: return
                }
            } else {
                guard havingPreview == nil else { return }
                found.append((key, true))
            }
            taken.insert(key)
        }
        // The window used last is served first.
        for want in wants.values.sorted(by: { $0.stamp > $1.stamp }) where want.owner != nil {
            for key in want.visible { consider(key, decode: nil) }
            // An empty tile is filled before a soft one is sharpened.
            if want.resting { for key in want.visible { consider(key, decode: false) } }
            if want.resting { for key in want.visible { consider(key, decode: true) } }
            for key in want.ahead { consider(key, decode: nil) }
            if want.resting {
                let next = want.ahead.prefix(want.decodeAhead)
                for key in next { consider(key, decode: false) }
                for key in next { consider(key, decode: true) }
            }
            if found.count >= limit { break }
        }
        return found
    }

    private func pump() {
        guard !isPaused else { return }
        wants = wants.filter { $0.value.owner != nil }
        let pool = Renderer.shared
        let healthy = (0..<workers).filter { pool.thumbnailWorkerIsHealthy($0) && !reserved.contains($0) }
        let free = healthy.reduce(0) { $0 + max(0, credits - load[$1]) }
        guard free > 0 else { return }
        for (key, embeddedOnly) in candidates(free) {
            // A file that was with a worker when it died goes to a worker with nothing else to
            // do. Nothing overtakes it meanwhile, or a busy grid would keep it waiting for ever.
            let alone = strikes[key.file, default: 0] > 0
            let able = healthy.filter { !reserved.contains($0) && (alone ? load[$0] == 0 : load[$0] < credits) }
            guard let worker = able.min(by: { load[$0] < load[$1] }) else { break }
            nextToken += 1
            flights[nextToken] = Flight(key: key, embeddedOnly: embeddedOnly, worker: worker, alone: alone)
            flying[key] = nextToken
            load[worker] += 1
            if alone { reserved.insert(worker) }
            openers.open(nextToken, key.file.path)
        }
    }

    private func release(_ flight: Flight) {
        load[flight.worker] = max(0, load[flight.worker] - 1)
        if flight.alone { reserved.remove(flight.worker) }
        flying[flight.key] = nil
    }

    /// Called with the lock held, from any thread.
    private func scheduleDrain() {
        guard !drainScheduled else { return }
        drainScheduled = true
        DispatchQueue.main.async { [self] in drain() }
    }

    /// Everything that came back since the last turn of the main queue, in one go: a screenful of
    /// thumbnails arriving together costs the views one update, not one each.
    private func drain() {
        let began = CACurrentMediaTime()
        defer { testWorstDrain = max(testWorstDrain, (CACurrentMediaTime() - began) * 1000) }
        lock.lock()
        let files = opened, replies = arrived
        opened = []
        arrived = []
        drainScheduled = false
        lock.unlock()
        var changed = false
        for (token, descriptor) in files where send(token, descriptor) { changed = true }
        for reply in replies {
            // A worker that died had its requests written off; an answer that got out first is welcome,
            // one that turns up afterwards is not.
            guard let flight = flights.removeValue(forKey: reply.token) else { continue }
            release(flight)
            settle(flight, reply)
            changed = true
        }
        pump()
        if changed { notify() }
    }

    private func notify() {
        for want in wants.values where want.owner != nil { want.onArrive() }
    }

    /// Hands an opened file to the worker chosen for it. True if that settled anything a view shows.
    private func send(_ token: Int, _ descriptor: Int32) -> Bool {
        guard var flight = flights[token] else {
            if descriptor >= 0 { close(descriptor) }
            return false
        }
        guard descriptor >= 0 else {
            flights[token] = nil
            release(flight)
            store(flight.key, .unreadable)
            return true
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // The worker chosen may have died while the file was being opened. Nothing was sent, so
        // nothing is held against the file; it will be chosen again.
        guard Renderer.shared.thumbnailWorkerIsHealthy(flight.worker), !isPaused else {
            flights[token] = nil
            release(flight)
            return false
        }
        flight.sent = true
        flights[token] = flight
        let path = flight.key.file.path
        if UITest.running {
            testSent[path, default: 0] += 1
            testWorkers[path, default: []].append(flight.worker)
            if testCrashInstead?(path) == true || testLeaving.remove(flight.worker) != nil {
                Renderer.shared.crashThumbnailWorker(flight.worker)
                return false
            }
            if testTimeOutInstead?(path) == true {
                testLeaving.insert(flight.worker)
                lock.lock()
                arrived.append(Reply(token: token, status: ThumbStatus.timedOut.rawValue, surface: nil, width: 0, height: 0))
                scheduleDrain()
                lock.unlock()
                return false
            }
        }
        Renderer.shared.thumbnail(worker: flight.worker, file: handle, maxPixel: flight.key.tier, embeddedOnly: flight.embeddedOnly) { [self] status, surface, width, height in
            lock.lock()
            arrived.append(Reply(token: token, status: status, surface: surface, width: width, height: height))
            scheduleDrain()
            lock.unlock()
        }
        return false
    }

    /// The trust boundary for thumbnails. A renderer's answer is believed only as far as it can be
    /// checked: a known status that fits the question, a surface of the right shape and no larger
    /// than asked for, and a picture size within reason. Anything else is a failure.
    private func settle(_ flight: Flight, _ reply: Reply) {
        let key = flight.key
        func picture(sharp: Bool) -> Thumbnail? {
            guard let surface = validSurface(reply.surface, maxEdge: key.tier),
                  (1...1_000_000).contains(reply.width), (1...1_000_000).contains(reply.height) else { return nil }
            return Thumbnail(surface: surface, width: reply.width, height: reply.height, sharp: sharp)
        }
        switch (ThumbStatus(rawValue: reply.status), flight.embeddedOnly) {
        case (.embedded, true):
            // Sharp enough if it is as large as was asked for, or as large as the picture itself.
            let wanted = min(key.tier, max(reply.width, reply.height))
            // Within a few pixels of what was asked is what was asked: previews are stored at rounded sizes.
            if let preview = picture(sharp: max(reply.surface?.width ?? 0, reply.surface?.height ?? 0) * 100 >= wanted * 97) {
                store(key, preview.sharp ? .sharp : .preview, preview)
            } else {
                store(key, .failed(notAnImage: false))
            }
        case (.noEmbedded, true):
            store(key, .noPreview)
        case (.decoded, false):
            if let decoded = picture(sharp: true) { store(key, .sharp, decoded) } else { giveUp(key, notAnImage: false) }
        case (.notAnImage, _):
            giveUp(key, notAnImage: true)
        case (.timedOut, _):
            // The worker is about to exit over this file. That is a death like any other: the
            // file gets one more try, alone. The worker is dead from this answer on, not from when
            // its exit is noticed, or that try and whatever else is waiting would go down with it.
            Renderer.shared.thumbnailWorkerIsLeaving(flight.worker)
            strikes[key.file, default: 0] += 1
            return
        default:
            // Too large, failed, a status that does not fit the question, or one that does not exist.
            giveUp(key, notAnImage: false)
        }
        // Whatever it was suspected of, it has now been through a worker and back.
        if case .sharp? = entries[key]?.stage { strikes[key.file] = nil }
        if case .failed? = entries[key]?.stage { strikes[key.file] = nil }
    }

    /// No better picture of this file will come. A decode that fails must not take away a preview
    /// already on screen: that preview is then the picture.
    private func giveUp(_ key: Key, notAnImage: Bool) {
        if let had = entries[key]?.thumbnail {
            store(key, .sharp, Thumbnail(surface: had.surface, width: had.width, height: had.height, sharp: true))
        } else {
            store(key, .failed(notAnImage: notAnImage))
        }
    }

    private func workerDied(_ worker: Int?) {
        let now = Date()
        deaths = deaths.filter { now.timeIntervalSince($0) < 120 } + [now]
        // Every request it had is suspect, and none of them will be answered.
        for (token, flight) in flights where flight.worker == worker && flight.sent {
            flights[token] = nil
            release(flight)
            strikes[flight.key.file, default: 0] += 1
        }
        // One bad file costs two deaths. Three such files in two minutes is a folder that is not
        // worth more of them.
        if deaths.count >= 6 { isPaused = true }
        pump()
        notify()
    }

    // MARK: Test support

    /// How many times each path has been sent to a worker. Counted only while the interaction test runs.
    private(set) var testSent: [String: Int] = [:]
    /// When this says yes for a path, the worker is killed in place of being asked for its thumbnail.
    var testCrashInstead: ((String) -> Bool)?
    /// Which worker each of those went to, in the order they were sent.
    private(set) var testWorkers: [String: [Int]] = [:]
    /// When this says yes for a path, the answer is `timedOut` without the worker being asked.
    var testTimeOutInstead: ((String) -> Bool)?
    /// Workers that have answered `timedOut` that way and not yet exited. In place of the moment a
    /// real one takes to go, each stays until the test kills it, and dies with the next request
    /// sent to it: the worst that timing could do, every time.
    var testLeaving = Set<Int>()
    var testInFlight: Int { flights.count }
    /// The longest the main thread has spent taking in one batch of answers, in milliseconds, views included.
    var testWorstDrain = 0.0

    /// Puts an answer through the checks one from a worker gets, and says what a view would then be shown.
    func testAnswer(_ key: Key, embeddedOnly: Bool, status: Int, surface: IOSurface?, width: Int, height: Int) -> State {
        // No worker gave this answer, so none is named: a `timedOut` here must not retire a real one.
        settle(Flight(key: key, embeddedOnly: embeddedOnly, worker: -1, alone: false),
               Reply(token: 0, status: status, surface: surface, width: width, height: height))
        return state(key)
    }
    var testHeld: (entries: Int, bytes: Int) { (entries.count, held) }
    /// Whether the app itself would open this path for a worker.
    static func testWouldOpen(_ path: String) -> Bool {
        let descriptor = Openers.open(path)
        if descriptor >= 0 { close(descriptor) }
        return descriptor >= 0
    }

    /// Whether every thread that opens files has been told never to fetch one from the cloud.
    var testRefusesDownloads: Bool { openers.refuseDownloads }
}

/// Opens files for the thumbnail workers, on two threads of its own. Opening is the one thing here
/// that can block, on a slow disk or a share that has gone away, so it is kept off the main thread;
/// and these threads are marked so that opening a file kept in the cloud fails instead of
/// downloading it. That mark belongs to a thread, which is why these are not borrowed from a pool.
private final class Openers {
    private let condition = NSCondition()
    private var waiting: [(token: Int, path: String)] = []
    private var marked = 0
    private let count: Int
    /// Called on an opener thread with the token it was given and a descriptor, or -1. Set once, before the first file is asked for.
    var done: (Int, Int32) -> Void = { _, _ in }

    init(count: Int) {
        self.count = count
        for i in 0..<count {
            let thread = Thread { [self] in
                let refused = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
                condition.lock()
                if refused { marked += 1 }
                condition.unlock()
                while true {
                    condition.lock()
                    while waiting.isEmpty { condition.wait() }
                    let next = waiting.removeFirst()
                    condition.unlock()
                    done(next.token, Self.open(next.path))
                }
            }
            thread.name = "thumbnail.open.\(i)"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    var refuseDownloads: Bool {
        condition.lock()
        defer { condition.unlock() }
        return marked == count
    }

    func open(_ token: Int, _ path: String) {
        condition.lock()
        waiting.append((token, path))
        condition.signal()
        condition.unlock()
    }

    /// A descriptor for a file worth sending to a worker, or -1. The name said "photo"; this is
    /// where the app finds out what is really there. Only a regular file with something in it and
    /// its contents on this Mac gets through: not a pipe, which would never finish; not a device,
    /// which never ends; not a file in the cloud, which would be downloaded by being read.
    static func open(_ path: String) -> Int32 {
        func worth(_ status: stat) -> Bool {
            (status.st_mode & S_IFMT) == S_IFREG && status.st_size > 0 && status.st_flags & UInt32(SF_DATALESS) == 0
        }
        // Asked before opening as well as after: looking does not fetch a cloud file, and opening might.
        var before = stat()
        guard stat(path, &before) == 0, worth(before) else { return -1 }
        // Non-blocking, so that a pipe put there since the look cannot hold this thread.
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return -1 }
        var after = stat()
        guard fstat(descriptor, &after) == 0, worth(after) else {
            close(descriptor)
            return -1
        }
        return descriptor
    }
}
