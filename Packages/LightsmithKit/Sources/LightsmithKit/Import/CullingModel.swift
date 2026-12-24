import Combine
import CoreGraphics
import Foundation
import ImageCaptureCore

/// Import and culling, shared by the iPhone and Mac apps: camera catalog (or RAWs picked from
/// files) → shooting days → embedded RAF previews (cached on disk) → thumbnails + Vision
/// feature prints → moments → best-shot suggestions, merges and picks → kept frames.
/// The apps add only their UI (and image wrappers) on top.
///
/// Previews load through one serial queue (the camera answers one read at a time). On connect
/// it loads a few spread-out samples per day for the days list; opening a day moves that day's
/// shots to the front.
///
/// Connection lifecycle:
/// - Unplugging keeps everything (days, moments, analysis, the open screen) and shows a
///   reconnect overlay; only camera work stops.
/// - Reconnecting the same camera resumes: work for files still on the card carries over
///   (matched by `Shot.key`), files gone from the card drop out, new ones are added.
/// - A different camera starts a fresh session (views return to the day list).
/// - "Disconnect" ends the session and returns to the connect screen.
/// - RAFs picked from files (a folder with its subfolders, or files) are a session too, with
///   `filesID` as its camera: connected until closed, never reconnecting. Plugging in a camera
///   replaces it.
///
/// Late results are matched by `Shot.key`, so work that finishes after a reconnect or card
/// change can't land on a different file that reuses the same DSCF number.
///
/// The work is split by topic: previews and analysis (`+Previews`), moments and merges
/// (`+Moments`), picks and keeping (`+Picks`).
@MainActor
public final class CullingModel: ObservableObject {
    public struct Shot: Identifiable {
        public typealias Source = ShotSource

        /// Basename, e.g. DSCF3650. From files, numbered when folders share one
        /// ("DSCF3650 (2)"): ids name files in the caches, so they stay flat.
        public let id: String
        public let source: Source
        public let size: Int64
        public let date: Date?
        /// Camera + name + size: this exact file, across reconnects, cards and cameras. From
        /// files the name is the path below the picked folder.
        public let key: String
        public var previewURL: URL?
        public var thumbnail: CGImage?
        public var print: FeaturePrint?
        /// Best-shot measurements; arrive after the print.
        public var score: ShotScore?
        /// Scoring failed; the shot is left out of ranking rather than holding it up.
        public var scoreFailed = false
        public var error: String?
        /// Exposure settings from the preview's EXIF, for finding brackets.
        public var exposure: Exposure?
        /// A merged frame: the group's frame ids, in time order. Nil for camera frames.
        /// Its `source` is the first frame's file; it's never read, and its "RAW" is the merged
        /// DNG (`rawURL`).
        public var mergedFrom: [String]?
        /// A merged frame whose files were cleared from storage: shown dimmed with Merge again.
        /// Merges are never rebuilt without being asked.
        public var mergeMissing = false
        /// The camera that made it: at first from the file name and the USB device's name, then
        /// from the preview's metadata once it's read (`analyse`). Decides what the frame can
        /// take (DNG saves, merges).
        public var camera: CameraProfile

        init(id: String, source: Source, size: Int64, date: Date?, key: String, deviceName: String? = nil) {
            self.id = id
            self.source = source
            self.size = size
            self.date = date
            self.key = key
            camera = Cameras.profile(make: nil, model: deviceName, hint: Cameras.make(forFileName: source.fileName))
        }

        public var isMerged: Bool { mergedFrom != nil }

        /// `Shot.key` for a camera file: `X-T1/DSCF1234-33554432`.
        public nonisolated static func key(camera: String, name: String, size: Int64) -> String { "\(camera)/\(name)-\(size)" }
        /// `Shot.key` for a merged frame.
        public static func mergeKey(camera: String, merge: String) -> String { "\(camera)/merge-\(merge)" }
        /// A key without its camera part (`DSCF1234-33554432`): the camera is named as each
        /// device sees it ("X-T1" over the iPhone's cable, the card's volume name, often
        /// "Untitled", in a Mac card reader, "Phone" for files), so devices match on this.
        public nonisolated static func fileIdentity(_ key: String) -> String {
            key.lastIndex(of: "/").map { String(key[key.index(after: $0)...]) } ?? key
        }
        /// The file name back from a key ("Merged" for a merge), for saves made before
        /// `LibraryPhotoRecord` kept it.
        public static func name(fromKey key: String) -> String {
            let file = fileIdentity(key)
            if file.hasPrefix("merge-") { return "Merged" }
            guard let dash = file.lastIndex(of: "-") else { return file }
            return String(file[..<dash])
        }

        public var isProcessed: Bool { thumbnail != nil || error != nil }
        /// Not yet read from the camera (and not failed).
        public var needsPreview: Bool { !isProcessed && previewURL == nil }
        /// Can take part in best-shot ranking (frames that failed don't block the others).
        public var isRankable: Bool { error == nil && !scoreFailed }

        /// Keeps the analysis of `old`, the same file (not its errors: those retry).
        mutating func carryOver(from old: Shot) {
            previewURL = old.previewURL
            thumbnail = old.thumbnail
            print = old.print
            score = old.score
            scoreFailed = old.scoreFailed
            exposure = old.exposure
        }
    }

    public struct Day: Identifiable, Hashable {
        public let id: String
        public let date: Date?
        public let shotIDs: [String]       // time order
        public let sampleIDs: [String]     // spread across the day

        public var title: String { DayGrouping.title(date) }
    }

    public enum Connection: Equatable {
        /// No session: show the connect screen.
        case none
        case connected
        /// Unplugged mid-session: keep everything and wait for the camera to come back.
        case reconnecting
    }

    /// Where a session's shots come from.
    public enum SessionSource: Equatable {
        case camera
        /// RAFs picked from files: the folder's name, or "3 files".
        case files(String)
    }

    /// `cameraID` of a session from files: its keys and cached previews get their own space.
    /// "Phone" because the iPhone came first: existing picks and caches are keyed by it.
    public static let filesID = "Phone"

    public let camera = CameraSession()
    public let configuration: ImportConfiguration
    /// Where kept frames go (the Lightsmith Library).
    public let destination: KeepDestination
    let store: CullingStore

    let cacheRoot = PreviewCache()
    /// The session camera's previews (its own folder under `cacheRoot`).
    var cache: PreviewCache? { cameraID.map(cacheRoot.scoped) }
    let rawCache = RawCache()
    /// In-flight RAF downloads by shot id, so two callers share one download. While any are
    /// running the preview queue waits: the camera answers one request at a time and a RAF
    /// someone is looking at matters more than background previews.
    var rawDownloads: [String: Task<URL?, Never>] = [:]

    @Published public internal(set) var connection = Connection.none
    /// The session's camera. Kept while unplugged; changes when the session ends (nil) or a
    /// different camera replaces it, which is when views return to the root.
    @Published public internal(set) var cameraID: String?
    /// Whether Settings offers Save RAW as DNG: without shots yet, or when any shot's camera
    /// takes the LibRaw path (`CameraProfile.linearProcessing`). Otherwise Settings says the
    /// session's cameras save their own RAW.
    public var offersDNG: Bool { shots.isEmpty || shots.values.contains { $0.camera.linearProcessing != nil } }

    /// The session's cameras that can't be saved as DNG, as Settings words them ("the Nikon D7200",
    /// "this camera" for one it can't name).
    public var camerasWithoutDNG: [String] {
        Set(shots.values.map(\.camera).filter { $0.linearProcessing == nil }.map { c in
            c.make == nil && c.model.isEmpty ? "this camera" : "the " + c.displayName
        }).sorted()
    }
    private var cameraObservation: AnyCancellable?
    /// Where the session's shots come from; nil without a session.
    @Published public internal(set) var source: SessionSource?
    /// Progress while finding RAFs in files (empty until dates are being read); nil when not
    /// scanning.
    @Published public internal(set) var fileStatus: String?
    /// Why the last pick of files didn't open (no RAFs in it); cleared by the next pick.
    @Published public internal(set) var fileMessage: String?
    /// The running file scan.
    private var fileScan: (task: Task<Void, Never>, stop: LocalFiles.StopFlag)?
    /// Picked folders or files whose security-scoped access is held for the session (the Mac
    /// ejects the card they're on).
    public private(set) var scopedURLs: [URL] = []

    @Published public internal(set) var days: [Day] = []
    @Published public internal(set) var selectedDayID: String?
    @Published public internal(set) var shots: [String: Shot] = [:]
    /// Shots of the selected day in time order (filename breaks ties within a second).
    @Published public internal(set) var order: [String] = []
    @Published public internal(set) var moments: [[String]] = []
    @Published public internal(set) var cacheUsage = PreviewCache.Usage(files: 0, bytes: 0)
    @Published public internal(set) var skippedNonRAW = 0
    /// Picks and keeps (see `PickBook`), written to the store as they change.
    /// Keys kept somewhere this device's picks don't know about: the Lightsmith Library, which
    /// may hold frames kept on another device ("kept anywhere counts"). The app sets it; they
    /// show as kept, and deselecting one removes it from the library. Matched by file name and
    /// size (`keptElsewhereKey`), not the camera part of the key.
    @Published public var keptElsewhere: Set<String> = [] {
        didSet { keptElsewhereByFile = Dictionary(keptElsewhere.map { (Shot.fileIdentity($0), $0) }, uniquingKeysWith: { a, _ in a }) }
    }
    /// `keptElsewhere` by `Shot.fileIdentity`.
    private(set) var keptElsewhereByFile: [String: String] = [:]

    @Published public internal(set) var book: PickBook {
        didSet { book.persist(since: oldValue, to: store) }
    }
    /// Saves selections in the background (see `KeepQueue` and `keep(id:key:)`).
    public lazy var saves = KeepQueue(host: self)
    /// Moment grouping (Settings › Moments), kept across launches.
    @Published public var grouper: MomentGrouper {
        didSet {
            guard grouper != oldValue else { return }
            store.grouper = grouper
            regroup()
        }
    }
    /// Exposure brackets of the selected day (frame ids in time order), and each frame's.
    public internal(set) var brackets: [[String]] = []
    var bracketOf: [String: Int] = [:]
    /// What Merge works on: brackets, bursts and runs of them (at most six frames), and each
    /// frame's.
    public internal(set) var groups: [[String]] = []
    var groupOf: [String: Int] = [:]
    let mergeGroups = MergeGroups()
    /// Merges running or failed, by merge key (see `mergeKey`).
    @Published public internal(set) var merging: [String: MergeState] = [:]
    var mergeTasks: [String: Task<MergeCache.Entry?, Never>] = [:]
    let mergeCache = MergeCache()
    /// Finished merges on disk, by merge key, so `regroup` and the viewer never touch the file
    /// system on the main actor. Filled when a merge finishes and by one background lookup per
    /// bracket (`mergeLookups`); cleared after pruning so the lookups run again.
    var mergeEntries: [String: MergeCache.Entry] = [:]
    var mergeLookups: Set<String> = []
    /// Groups merged at some point, by merge key, so their merged frame shows (and is rebuilt
    /// if the cache was pruned) whenever the day is open.
    var knownMerges: Set<String> {
        didSet { store.merges = knownMerges }
    }

    public enum MergeState: Equatable {
        case running(String)
        case failed(String)
    }

    /// When preview reading for the selected day started, and how many were already done then.
    var previewStart: (date: Date, alreadyDone: Int)?
    var queue: [String] = []
    var worker: Task<Void, Never>?
    /// Shots waiting for best-shot scoring (which also finds faces), scored one at a time.
    /// Frames of the moment on screen (`urgentScores`) go first, at a higher priority.
    var scoreQueue: [String] = []
    var scoreWorker: Task<Void, Never>?
    var urgentScores: Set<String> = []
    var scoreLogCount = 0
    var decodeLogCount = 0
    /// Bumped whenever camera work stops, so a worker or read finishing late is ignored.
    var workerGeneration = 0
    /// The open day's RAFs still to copy, in order (`+DayCopy`), the copy running, and how far
    /// it's got (published as a count, not per shot).
    var copyQueue: [String] = []
    var copyWorker: Task<Void, Never>?
    @Published public internal(set) var dayCopy = DayCopyProgress()
    /// The moment on screen (`focus`), scored first.
    var focusedMoment: [String] = []
    /// Feature-print distances by `Shot.key` pair, so they survive reconnecting.
    var distanceCache: [String: Float] = [:]
    var pendingRegroup: Task<Void, Never>?

    /// - Parameters:
    ///   - destination: where kept frames go.
    ///   - store: picks, keeps and settings across launches.
    ///   - configuration: the platform's limits (`.iPhone`).
    public init(destination: KeepDestination,
                store: CullingStore = UserDefaultsCullingStore(),
                configuration: ImportConfiguration = .iPhone) {
        self.destination = destination
        self.store = store
        self.configuration = configuration
        book = PickBook(store: store)
        grouper = store.grouper
        knownMerges = store.merges
        VisionGate.limit = configuration.visionRequestsAtOnce
        FullResolutionCache.shared.costLimit = configuration.fullResolutionCacheBytes

        pruneCache()
        switch configuration.rawCache {
        case .recent:
            clearRawCache() // left over from a previous session
        case .retained(let age):
            // The Mac keeps a day's RAFs across launches, until ejected or unused this long.
            let raws = rawCache
            Task.detached(priority: .utility) { raws.prune(olderThan: age) }
        }
        // Editor burst stacks (removed: Merge does both now) kept their DNGs here.
        Task.detached(priority: .utility) {
            let stacks = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Stacks", isDirectory: true)
            try? FileManager.default.removeItem(at: stacks)
        }
        // The model drives its own connection state from the camera session.
        cameraObservation = camera.$catalogComplete
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main) // after the change has landed
            .sink { [weak self] complete in
                MainActor.assumeIsolated {
                    if complete { self?.catalogReady() } else { self?.cameraDisconnected() }
                }
            }
    }

    // MARK: Connection

    /// The camera's catalog is complete: start a session, or resume the current one.
    public func catalogReady() {
        guard let id = camera.cameraID else { return }
        if !configuration.cameraReplacesFiles, fileStatus != nil || cameraID == Self.filesID {
            camera.record("\(id) plugged in: staying with the files already open.")
            return
        }
        fileMessage = nil
        if fileStatus != nil {
            camera.record("\(id) plugged in: phone import stopped.")
            clearSession()
        }
        if let current = cameraID, current != id {
            camera.record(current == Self.filesID ? "\(id) plugged in: phone photos closed."
                          : "A different camera (\(id)) replaced \(current): starting over.")
            clearSession()
        }
        let resuming = cameraID == id
        cameraID = id
        // The shots are rebuilt below, merged frames included: look their merges up again so
        // one whose files were cleared is shown dimmed with Merge again, not as a plain frame.
        mergeLookups = []

        let pairs = camera.shots
        let old = shots
        var fresh: [Shot] = pairs.compactMap { pair in
            pair.raw.map { file in
                Shot(id: pair.basename, source: .camera(file), size: Int64(file.fileSize), date: file.creationDate,
                     key: Shot.key(camera: id, name: pair.basename, size: Int64(file.fileSize)), deviceName: id)
            }
        }
        var kept = 0
        for i in fresh.indices {
            if let previous = old[fresh[i].id], previous.key == fresh[i].key {
                fresh[i].carryOver(from: previous)
                kept += 1
            }
        }
        skippedNonRAW = pairs.count - fresh.count
        source = .camera
        load(fresh)
        let undated = fresh.filter { $0.date == nil }.count
        if resuming {
            let gone = old.values.filter { shots[$0.id]?.key != $0.key }.count
            camera.record("Reconnected: \(kept) shots resumed, \(fresh.count - kept) new, \(gone) no longer on the card.")
        } else {
            camera.record("Import: \(fresh.count) RAW shots over \(days.count) days; \(undated) undated, \(skippedNonRAW) non-RAW skipped.")
        }
        resume()
    }

    /// Shows `fresh` as the session's shots, grouped into days.
    private func load(_ fresh: [Shot]) {
        shots = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let samples = configuration.daySamples
        days = DayGrouping.days(fresh, date: \.date, id: \.id, samples: samples).map { day in
            Day(id: day.id, date: day.day, shotIDs: day.items.map(\.id), sampleIDs: day.samples.map(\.id))
        }
    }

    /// Connected with the shots loaded: back to the open day, and work starts.
    private func resume() {
        connection = .connected

        // Resume the open day (its moments, its queue), if it's still on the card.
        if let day = selectedDayID, hasDay(day) {
            select(dayID: day)
        } else {
            selectedDayID = nil
            order = []
            moments = []
        }
        // Day collage samples, newest day first.
        loadDaySamples()
        // Selections whose save was cut off (unplugged, app closed) carry on.
        saves.save(unsavedSelections())
    }

    // MARK: Files

    /// Starts a session from RAFs already on this device (on the iPhone: Files, On My iPhone,
    /// iCloud Drive, an SD card reader or USB drive): a picked folder, searched with its
    /// subfolders, or picked files. Shots pair by folder and basename; other formats are
    /// counted as skipped, as on the card. Ends any session first.
    public func importFiles(_ urls: [URL], folder: Bool) {
        // Replace an open session, but leave a camera search running: a camera plugged in later
        // still takes over.
        if connection != .none || fileStatus != nil { endSession() }
        fileMessage = nil
        scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        let name = folder
            ? (urls.first?.lastPathComponent ?? "Folder")
            : (urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files")
        fileStatus = ""
        camera.record("Phone import: \(folder ? "folder" : "files") \(name)")
        let stop = LocalFiles.StopFlag()
        let task = Task { [weak self] in
            let found = await Background.decode {
                folder ? urls.flatMap { LocalFiles.scan(folder: $0, stop: stop) } : LocalFiles.files(urls)
            }
            guard let self, !Task.isCancelled else { return }
            let pairs = ShotPairing.pair(found, name: \.relativePath)
            let rafs = pairs.compactMap { pair in pair.raw.map { (path: pair.basename, file: $0) } }
            var dates: [Date?] = []
            let chunkSize = 200
            for start in stride(from: 0, to: rafs.count, by: chunkSize) {
                self.fileStatus = "Reading dates \(start) of \(rafs.count)"
                let files = rafs[start..<min(start + chunkSize, rafs.count)].map(\.file)
                dates += await Background.decode { LocalFiles.captureDates(of: files) }
                guard !Task.isCancelled else { return }
            }
            var taken: [String: Int] = [:]
            let fresh = zip(rafs, dates).map { raf, date in
                let base = (raf.path as NSString).lastPathComponent
                let n = taken[base.uppercased(), default: 0] + 1
                taken[base.uppercased()] = n
                return Shot(id: n == 1 ? base : "\(base) (\(n))", source: .file(raf.file), size: raf.file.size,
                            date: date, key: Shot.key(camera: Self.filesID, name: raf.path, size: raf.file.size))
            }
            guard !fresh.isEmpty else {
                // Nothing to show: stay on the Connect sheet and say why, rather than open an
                // empty session.
                let other = found.count == 0 ? "no photos"
                    : (found.count == 1 ? "1 other file" : "\(found.count) other files")
                self.camera.record("Phone import: no RAWs in \(name) (\(found.count) files).")
                self.clearSession()
                self.fileMessage = "No RAW files in \(name), only \(other)."
                return
            }
            self.fileScan = nil
            self.fileStatus = nil
            self.cameraID = Self.filesID
            self.source = .files(name)
            self.skippedNonRAW = pairs.count - rafs.count
            self.load(fresh)
            let remote = rafs.filter { !$0.file.isDownloaded }.count
            self.camera.record("Phone import: \(fresh.count) RAWs (\(remote) still in iCloud) over \(self.days.count) days from \(found.count) files; \(self.skippedNonRAW) non-RAW skipped.")
            self.resume()
        }
        fileScan = (task, stop)
    }

    /// Stops a file scan that hasn't finished.
    public func cancelFileImport() {
        guard fileStatus != nil else { return }
        clearSession()
    }

    /// The camera went away (unplugged, turned off). Keep the session; stop camera work.
    public func cameraDisconnected() {
        guard connection == .connected, source == .camera else { return }
        connection = .reconnecting
        stopCameraWork()
        camera.record("Camera disconnected: keeping your place until it's back.")
    }

    /// Ends the session on purpose: back to the Library.
    public func endSession() {
        let files = cameraID == Self.filesID
        clearSession()
        if !files { camera.stop() }
    }

    private func clearSession() {
        saves.reset()
        stopCameraWork()
        clearRawCache()
        cameraID = nil
        connection = .none
        source = nil
        fileScan?.task.cancel()
        fileScan?.stop.stop()
        fileScan = nil
        fileStatus = nil
        scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        scopedURLs = []
        days = []; selectedDayID = nil; shots = [:]; order = []; moments = []
        copyQueue = []; dayCopy = DayCopyProgress(); focusedMoment = []
        previewStart = nil; distanceCache = [:]
        scoreQueue = []; urgentScores = []
        brackets = []; bracketOf = [:]; groups = []; groupOf = [:]
        mergeTasks.values.forEach { $0.cancel() }
        mergeTasks = [:]; merging = [:]
        mergeEntries = [:]; mergeLookups = []
    }

    /// Stops everything that talks to the camera. Analysis of previews already on disk
    /// carries on: it doesn't need the camera.
    func stopCameraWork() {
        worker?.cancel()
        worker = nil
        workerGeneration += 1
        queue = []
        // The copy stops but keeps its place: it carries on when the camera is back.
        copyWorker?.cancel()
        copyWorker = nil
        rawDownloads.values.forEach { $0.cancel() }
        rawDownloads = [:]
    }

    /// Whether camera work started at `generation` still belongs to the live connection.
    func isCurrent(_ generation: Int) -> Bool {
        generation == workerGeneration && connection == .connected
    }

    /// The ids still on the card (after reconnecting with a changed card, some may be gone).
    public func onCard(_ ids: [String]) -> [String] {
        ids.filter { shots[$0] != nil }
    }

    public func hasDay(_ id: String) -> Bool {
        days.contains { $0.id == id }
    }

    /// Applies a change to a shot only if it's still the same file.
    @discardableResult
    func update(_ id: String, key: String, _ change: (inout Shot) -> Void) -> Bool {
        guard var shot = shots[id], shot.key == key else { return false }
        change(&shot)
        shots[id] = shot
        return true
    }

    // MARK: Day → previews

    public func select(dayID: String) {
        guard let day = days.first(where: { $0.id == dayID }) else { return }
        selectedDayID = dayID
        order = day.shotIDs
        previewStart = (Date(), dayProcessed)
        regroup()
        enqueue(order, atFront: true)
        startDayCopy()
    }

    /// Selected day's shots that have a thumbnail (or failed).
    public var dayProcessed: Int { order.filter { shots[$0]?.isProcessed == true }.count }

    /// Rough time left for the selected day's previews, once there's enough to estimate from.
    public var previewTimeRemaining: TimeInterval? {
        guard let start = previewStart else { return nil }
        let done = dayProcessed - start.alreadyDone
        let left = order.count - dayProcessed
        guard done >= 5, left > 0 else { return nil }
        return Date().timeIntervalSince(start.date) / Double(done) * Double(left)
    }

    public func dayTimeSpan(_ day: Day) -> String? {
        DayGrouping.timeSpan([day.shotIDs.first, day.shotIDs.last].compactMap { $0.flatMap { shots[$0]?.date } })
    }
}
