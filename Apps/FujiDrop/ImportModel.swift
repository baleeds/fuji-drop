import Combine
import FujiDropKit
import ImageCaptureCore
import SwiftUI
import UIKit

/// Import pipeline for the main app: camera catalog (or RAFs picked on the phone) → shooting
/// days → embedded RAF previews (cached on disk) → thumbnails + Vision feature prints → moments.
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
/// - RAFs picked on the phone (a folder with its subfolders, or files) are a session too, with
///   `phoneID` as its camera: connected until closed, never reconnecting. Plugging in a camera
///   replaces it.
///
/// Late results are matched by `Shot.key`, so work that finishes after a reconnect or card
/// change can't land on a different file that reuses the same DSCF number.
@MainActor
final class ImportModel: ObservableObject {
    struct Shot: Identifiable {
        /// Where the shot's RAF lives.
        enum Source {
            case camera(ICCameraFile)
            case phone(LocalFiles.File)
        }

        /// Basename, e.g. DSCF3650. On the phone, numbered when folders share one
        /// ("DSCF3650 (2)"): ids name files in the caches, so they stay flat.
        let id: String
        let source: Source
        let size: Int64
        let date: Date?
        /// Camera + name + size: this exact file, across reconnects, cards and cameras. On the
        /// phone the name is the path below the picked folder.
        let key: String
        var previewURL: URL?
        var thumbnail: UIImage?
        var print: FeaturePrint?
        /// Best-shot measurements; arrive after the print.
        var score: ShotScore?
        /// Scoring failed; the shot is left out of ranking rather than holding it up.
        var scoreFailed = false
        var error: String?
        /// Exposure settings from the preview's EXIF, for finding brackets.
        var exposure: Exposure?
        /// A merged frame: the group's frame ids, in time order. Nil for camera frames.
        /// Its `source` is the first frame's file; it's never read, and its "RAW" is the merged
        /// DNG (`rawURL`).
        var mergedFrom: [String]?
        /// A merged frame whose files were cleared from storage: shown dimmed with Merge again.
        /// Merges are never rebuilt without being asked.
        var mergeMissing = false

        var isMerged: Bool { mergedFrom != nil }

        /// `Shot.key` for a camera file: `X-T1/DSCF1234-33554432`.
        static func key(camera: String, name: String, size: Int64) -> String { "\(camera)/\(name)-\(size)" }
        /// `Shot.key` for a merged frame.
        static func mergeKey(camera: String, merge: String) -> String { "\(camera)/merge-\(merge)" }
        /// The file name back from a key ("Merged" for a merge), for saves made before
        /// `KeeperRecord` kept it.
        static func name(fromKey key: String) -> String {
            let file = key.split(separator: "/").last.map(String.init) ?? key
            if file.hasPrefix("merge-") { return "Merged" }
            guard let dash = file.lastIndex(of: "-") else { return file }
            return String(file[..<dash])
        }

        var isProcessed: Bool { thumbnail != nil || error != nil }
        /// Not yet read from the camera (and not failed).
        var needsPreview: Bool { !isProcessed && previewURL == nil }
        /// Can take part in best-shot ranking (frames that failed don't block the others).
        var isRankable: Bool { error == nil && !scoreFailed }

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

    struct Day: Identifiable, Hashable {
        let id: String
        let date: Date?
        let shotIDs: [String]       // time order
        let sampleIDs: [String]     // spread across the day

        var title: String { DayGrouping.title(date) }
    }

    enum Connection: Equatable {
        /// No session: show the connect screen.
        case none
        case connected
        /// Unplugged mid-session: keep everything and wait for the camera to come back.
        case reconnecting
    }

    /// Where a session's shots come from.
    enum SessionSource: Equatable {
        case camera
        /// RAFs picked on the phone: the folder's name, or "3 files".
        case phone(String)
    }

    /// `cameraID` of a phone session: its keys and cached previews get their own space.
    static let phoneID = "Phone"

    let camera = CameraSession()
    private let cacheRoot = PreviewCache()
    /// The session camera's previews (its own folder under `cacheRoot`).
    private var cache: PreviewCache? { cameraID.map(cacheRoot.scoped) }
    private let rawCache = RawCache()
    /// In-flight RAF downloads by shot id, so two callers share one download. While any are
    /// running the preview queue waits: the camera answers one request at a time and a RAF
    /// someone is looking at matters more than background previews.
    private var rawDownloads: [String: Task<URL?, Never>] = [:]

    @Published private(set) var connection = Connection.none
    /// The session's camera. Kept while unplugged; changes when the session ends (nil) or a
    /// different camera replaces it, which is when views return to the root.
    @Published private(set) var cameraID: String?
    /// The session's body: decides whether DNG saves and Merge are offered.
    var fujiCamera: FujiCamera { FujiCamera(name: cameraID) }
    private var cameraObservation: AnyCancellable?
    /// Where the session's shots come from; nil without a session.
    @Published private(set) var source: SessionSource?
    /// Progress while finding RAFs on the phone (empty until dates are being read); nil when
    /// not scanning.
    @Published private(set) var phoneStatus: String?
    /// Why the last phone pick didn't open (no RAFs in it); cleared by the next pick.
    @Published private(set) var phoneMessage: String?
    /// The running phone scan.
    private var phoneScan: (task: Task<Void, Never>, stop: LocalFiles.StopFlag)?
    /// Picked folders or files whose security-scoped access is held for the phone session.
    private var scopedURLs: [URL] = []

    @Published private(set) var days: [Day] = []
    @Published private(set) var selectedDayID: String?
    @Published private(set) var shots: [String: Shot] = [:]
    /// Shots of the selected day in time order (filename breaks ties within a second).
    @Published private(set) var order: [String] = []
    @Published private(set) var moments: [[String]] = []
    @Published private(set) var cacheUsage = PreviewCache.Usage(files: 0, bytes: 0)
    @Published private(set) var skippedNonRAW = 0
    /// Selected frames by `Shot.key` (any number per moment), so they survive reconnecting
    /// and never carry over to a different file (or camera) that reuses a DSCF number.
    @Published private(set) var picks: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: ImportModel.picksKey) ?? [])
    private static let picksKey = "picks.v2"
    /// Selections saved to Photos: `Shot.key` → Photos asset id. Kept so nothing saves twice,
    /// and so deselecting can delete the asset.
    @Published private(set) var saved: [String: String] =
        (UserDefaults.standard.dictionary(forKey: ImportModel.savedKey) as? [String: String]) ?? [:]
    private static let savedKey = "saved.v1"
    /// The format each save used (`SaveFormat`), by `Shot.key`, so changing the setting later
    /// neither re-saves anything nor leaves it unclear what's in Photos. Absent = RAF (saves
    /// from before the setting existed).
    private(set) var savedFormats: [String: String] =
        (UserDefaults.standard.dictionary(forKey: ImportModel.savedFormatsKey) as? [String: String]) ?? [:]
    private static let savedFormatsKey = "savedFormats.v1"
    /// What the Library needs about each selection: name, capture date and the moment it was
    /// picked from, by `Shot.key`. Written when a frame is selected and again when it saves.
    @Published private(set) var keepers: [String: KeeperRecord] = ImportModel.savedKeepers()
    private static let keepersKey = "keepers.v1"
    private static func savedKeepers() -> [String: KeeperRecord] {
        UserDefaults.standard.data(forKey: keepersKey)
            .flatMap { try? JSONDecoder().decode([String: KeeperRecord].self, from: $0) } ?? [:]
    }
    /// Saves selections to Photos in the background (see `SaveQueue`).
    lazy var saves = SaveQueue(model: self)
    /// Moment grouping (Settings › Moments), kept across launches.
    @Published var grouper = ImportModel.savedGrouper() {
        didSet {
            guard grouper != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(grouper), forKey: Self.grouperKey)
            regroup()
        }
    }
    private static let grouperKey = "grouping.v1"
    private static func savedGrouper() -> MomentGrouper {
        UserDefaults.standard.data(forKey: grouperKey)
            .flatMap { try? JSONDecoder().decode(MomentGrouper.self, from: $0) } ?? MomentGrouper()
    }
    /// Exposure brackets of the selected day (frame ids in time order), and each frame's.
    private(set) var brackets: [[String]] = []
    private var bracketOf: [String: Int] = [:]
    /// What Merge works on: brackets, bursts and runs of them (at most six frames), and each
    /// frame's.
    private(set) var groups: [[String]] = []
    private var groupOf: [String: Int] = [:]
    let mergeGroups = MergeGroups()
    /// Merges running or failed, by merge key (see `mergeKey`).
    @Published private(set) var merging: [String: MergeState] = [:]
    private var mergeTasks: [String: Task<MergeCache.Entry?, Never>] = [:]
    private let mergeCache = MergeCache()
    /// Finished merges on disk, by merge key, so `regroup` and the viewer never touch the file
    /// system on the main actor. Filled when a merge finishes and by one background lookup per
    /// bracket (`mergeLookups`); cleared after pruning so the lookups run again.
    private var mergeEntries: [String: MergeCache.Entry] = [:]
    private var mergeLookups: Set<String> = []
    /// Groups merged at some point, by merge key, so their merged frame shows (and is rebuilt
    /// if the cache was pruned) whenever the day is open.
    private var knownMerges = Set(UserDefaults.standard.stringArray(forKey: ImportModel.mergesKey) ?? [])
    private static let mergesKey = "merges.v1"

    enum MergeState: Equatable {
        case running(String)
        case failed(String)
    }

    /// When preview reading for the selected day started, and how many were already done then.
    private var previewStart: (date: Date, alreadyDone: Int)?
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    /// Shots waiting for best-shot scoring (which also finds faces), scored one at a time.
    /// Frames of the moment on screen (`urgentScores`) go first, at a higher priority.
    private var scoreQueue: [String] = []
    private var scoreWorker: Task<Void, Never>?
    private var urgentScores: Set<String> = []
    private var scoreLogCount = 0
    /// Bumped whenever camera work stops, so a worker or read finishing late is ignored.
    private var workerGeneration = 0
    /// Feature-print distances by `Shot.key` pair, so they survive reconnecting.
    private var distanceCache: [String: Float] = [:]

    init() {
        pruneCache()
        clearRawCache() // left over from a previous session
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
    func catalogReady() {
        guard let id = camera.cameraID else { return }
        phoneMessage = nil
        if phoneStatus != nil {
            camera.record("\(id) plugged in: phone import stopped.")
            clearSession()
        }
        if let current = cameraID, current != id {
            camera.record(current == Self.phoneID ? "\(id) plugged in: phone photos closed."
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
                     key: Shot.key(camera: id, name: pair.basename, size: Int64(file.fileSize)))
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
        days = DayGrouping.group(fresh, date: \.date).map { group in
            let sorted = group.items
                .sorted { ($0.date ?? .distantPast, $0.id) < ($1.date ?? .distantPast, $1.id) }
            return Day(id: group.id, date: group.day, shotIDs: sorted.map(\.id),
                       sampleIDs: TimeSampling.spread(sorted, count: DayCollageLayout.samples, date: \.date).map(\.id))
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

    // MARK: Phone

    /// Starts a session from RAFs already on the phone (Files: On My iPhone, iCloud Drive, an
    /// SD card reader or USB drive): a picked folder, searched with its subfolders, or picked
    /// files. Shots pair by folder and basename; other formats are counted as skipped, as on
    /// the card. Ends any session first.
    func importFromPhone(_ urls: [URL], folder: Bool) {
        // Replace an open session, but leave a camera search running: a camera plugged in later
        // still takes over.
        if connection != .none || phoneStatus != nil { endSession() }
        phoneMessage = nil
        scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        let name = folder
            ? (urls.first?.lastPathComponent ?? "Folder")
            : (urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files")
        phoneStatus = ""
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
                self.phoneStatus = "Reading dates \(start) of \(rafs.count)"
                let files = rafs[start..<min(start + chunkSize, rafs.count)].map(\.file)
                dates += await Background.decode { LocalFiles.captureDates(of: files) }
                guard !Task.isCancelled else { return }
            }
            var taken: [String: Int] = [:]
            let fresh = zip(rafs, dates).map { raf, date in
                let base = (raf.path as NSString).lastPathComponent
                let n = taken[base.uppercased(), default: 0] + 1
                taken[base.uppercased()] = n
                return Shot(id: n == 1 ? base : "\(base) (\(n))", source: .phone(raf.file), size: raf.file.size,
                            date: date, key: Shot.key(camera: Self.phoneID, name: raf.path, size: raf.file.size))
            }
            guard !fresh.isEmpty else {
                // Nothing to show: stay on the Connect sheet and say why, rather than open an
                // empty session.
                let other = found.count == 0 ? "no photos"
                    : (found.count == 1 ? "1 other file" : "\(found.count) other files")
                self.camera.record("Phone import: no RAFs in \(name) (\(found.count) files).")
                self.clearSession()
                self.phoneMessage = "No RAF files in \(name), only \(other)."
                return
            }
            self.phoneScan = nil
            self.phoneStatus = nil
            self.cameraID = Self.phoneID
            self.source = .phone(name)
            self.skippedNonRAW = pairs.count - rafs.count
            self.load(fresh)
            let remote = rafs.filter { !$0.file.isDownloaded }.count
            self.camera.record("Phone import: \(fresh.count) RAFs (\(remote) still in iCloud) over \(self.days.count) days from \(found.count) files; \(self.skippedNonRAW) non-RAW skipped.")
            self.resume()
        }
        phoneScan = (task, stop)
    }

    /// Stops a phone scan that hasn't finished.
    func cancelPhoneImport() {
        guard phoneStatus != nil else { return }
        clearSession()
    }

    /// The camera went away (unplugged, turned off). Keep the session; stop camera work.
    func cameraDisconnected() {
        guard connection == .connected, source == .camera else { return }
        connection = .reconnecting
        stopCameraWork()
        camera.record("Camera disconnected: keeping your place until it's back.")
    }

    /// Ends the session on purpose: back to the Library.
    func endSession() {
        let phone = cameraID == Self.phoneID
        clearSession()
        if !phone { camera.stop() }
    }

    private func clearSession() {
        saves.reset()
        stopCameraWork()
        clearRawCache()
        cameraID = nil
        connection = .none
        source = nil
        phoneScan?.task.cancel()
        phoneScan?.stop.stop()
        phoneScan = nil
        phoneStatus = nil
        scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        scopedURLs = []
        days = []; selectedDayID = nil; shots = [:]; order = []; moments = []
        previewStart = nil; distanceCache = [:]
        scoreQueue = []; urgentScores = []
        brackets = []; bracketOf = [:]; groups = []; groupOf = [:]
        mergeTasks.values.forEach { $0.cancel() }
        mergeTasks = [:]; merging = [:]
        mergeEntries = [:]; mergeLookups = []
    }

    /// Stops everything that talks to the camera. Analysis of previews already on disk
    /// carries on: it doesn't need the camera.
    private func stopCameraWork() {
        worker?.cancel()
        worker = nil
        workerGeneration += 1
        queue = []
        rawDownloads.values.forEach { $0.cancel() }
        rawDownloads = [:]
    }

    /// Whether camera work started at `generation` still belongs to the live connection.
    private func isCurrent(_ generation: Int) -> Bool {
        generation == workerGeneration && connection == .connected
    }

    /// The ids still on the card (after reconnecting with a changed card, some may be gone).
    func onCard(_ ids: [String]) -> [String] {
        ids.filter { shots[$0] != nil }
    }

    func hasDay(_ id: String) -> Bool {
        days.contains { $0.id == id }
    }

    /// Applies a change to a shot only if it's still the same file.
    @discardableResult
    private func update(_ id: String, key: String, _ change: (inout Shot) -> Void) -> Bool {
        guard var shot = shots[id], shot.key == key else { return false }
        change(&shot)
        shots[id] = shot
        return true
    }

    // MARK: Day → previews

    func select(dayID: String) {
        guard let day = days.first(where: { $0.id == dayID }) else { return }
        selectedDayID = dayID
        order = day.shotIDs
        previewStart = (Date(), dayProcessed)
        regroup()
        enqueue(order, atFront: true)
    }

    /// Selected day's shots that have a thumbnail (or failed).
    var dayProcessed: Int { order.filter { shots[$0]?.isProcessed == true }.count }

    /// Rough time left for the selected day's previews, once there's enough to estimate from.
    var previewTimeRemaining: TimeInterval? {
        guard let start = previewStart else { return nil }
        let done = dayProcessed - start.alreadyDone
        let left = order.count - dayProcessed
        guard done >= 5, left > 0 else { return nil }
        return Date().timeIntervalSince(start.date) / Double(done) * Double(left)
    }

    func dayTimeSpan(_ day: Day) -> String? {
        DayGrouping.timeSpan([day.shotIDs.first, day.shotIDs.last].compactMap { $0.flatMap { shots[$0]?.date } })
    }

    // MARK: Preview queue

    /// Re-queues the day collage samples (clearing earlier failures so they retry).
    func loadDaySamples() {
        enqueue(days.flatMap(\.sampleIDs), atFront: false)
    }

    /// Queues shots that need a preview. Earlier failures are cleared so they retry.
    private func enqueue(_ ids: [String], atFront: Bool) {
        for id in ids where shots[id]?.error != nil {
            shots[id]?.error = nil
            shots[id]?.previewURL = nil
        }
        let wanted = ids.filter { shots[$0]?.needsPreview == true }
        let set = Set(wanted)
        queue.removeAll { set.contains($0) }
        queue = atFront ? wanted + queue : queue + wanted
        guard connection == .connected, !queue.isEmpty, worker == nil else { return }
        camera.record("Preview queue: starting with \(queue.count) shots.")
        let generation = workerGeneration
        worker = Task { [weak self] in
            var loaded = 0, fromCache = 0, fromCamera = 0
            while let self, !Task.isCancelled, let id = self.nextQueued() {
                let waitStart = Date()
                while !self.rawDownloads.isEmpty, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                let waited = Date().timeIntervalSince(waitStart)
                if waited > 2 {
                    self.camera.record(String(format: "Preview queue: waited %.1f s for RAF downloads before %@", waited, id))
                }
                let started = Date()
                switch await self.loadPreview(id) {
                case .cache: fromCache += 1
                case .camera: fromCamera += 1
                case .none: break
                }
                loaded += 1
                if loaded <= 3 || loaded % 25 == 0 {
                    self.camera.record(String(format: "Preview queue: %@ done in %.2f s (%d so far, %d queued)",
                                              id, Date().timeIntervalSince(started), loaded, self.queue.count))
                }
            }
            guard let self, self.workerGeneration == generation else { return }
            self.camera.record("Preview queue: idle after \(loaded) shots (\(fromCache) from cache, \(fromCamera) read from camera).")
            self.worker = nil
            self.pruneCache()
        }
    }

    private func nextQueued() -> String? {
        queue.isEmpty ? nil : queue.removeFirst()
    }

    enum PreviewSource { case cache, camera }

    /// Loads one shot's preview from the cache or the camera. Returns where it came from (nil
    /// if nothing was loaded). Anything over 2 s logs how the time was spent.
    @discardableResult
    private func loadPreview(_ id: String) async -> PreviewSource? {
        guard let shot = shots[id], shot.needsPreview, let cache else { return nil }
        let key = shot.key, size = shot.size
        let generation = workerGeneration
        let t0 = Date()
        var lookup: TimeInterval = 0, store: TimeInterval = 0
        var read: CameraSession.EmbeddedPreview?
        do {
            // Cache file I/O off the main actor.
            let url: URL
            let cached = await Task.detached(priority: .userInitiated, operation: {
                cache.cachedURL(name: id, size: size)
            }).value
            lookup = Date().timeIntervalSince(t0)
            if let cached {
                url = cached
            } else {
                let jpeg: Data
                switch shot.source {
                case .camera(let file):
                    let preview = try await camera.embeddedPreview(of: file)
                    read = preview
                    jpeg = preview.jpeg
                case .phone(let file):
                    jpeg = try await Background.decode { Result { try LocalFiles.previewJPEG(of: file) } }.get()
                }
                // Disconnected or reset while reading: drop it (the shot is queued again on resume).
                guard isCurrent(generation) else { return nil }
                let t1 = Date()
                url = try await Task.detached(priority: .userInitiated) {
                    try cache.store(jpeg, name: id, size: size)
                }.value
                store = Date().timeIntervalSince(t1)
            }
            let total = Date().timeIntervalSince(t0)
            if total > 2 {
                if let read {
                    let other = total - lookup - read.headerSeconds - read.jpegSeconds - store
                    camera.record(String(format: "Slow preview %@: %.2f s = cache lookup %.2f, header read %.2f, JPEG read %.2f (%d KB), cache write %.2f, other %.2f",
                                         id, total, lookup, read.headerSeconds, read.jpegSeconds, read.jpeg.count / 1000, store, other))
                } else {
                    camera.record(String(format: "Slow preview %@: %.2f s, from cache (lookup %.2f)", id, total, lookup))
                }
            }
            guard update(id, key: key, { $0.previewURL = url }) else { return nil }
            analyse(id, key: key, url: url)
            return cached != nil ? .cache : .camera
        } catch {
            // A read cut short by unplugging isn't a problem with the file.
            guard isCurrent(generation) else { return nil }
            update(id, key: key) { $0.error = error.localizedDescription }
            camera.record(String(format: "Preview %@ failed after %.2f s: %@", id, Date().timeIntervalSince(t0), error.localizedDescription))
            return nil
        }
    }

    private var decodeLogCount = 0

    /// Thumbnail first so photos appear quickly, then the Vision print (serial, slower), then
    /// best-shot scoring. Works from the cached file, so it carries on while unplugged; it
    /// never blocks reading the next preview.
    private func analyse(_ id: String, key: String, url: URL) {
        let logDetail = decodeLogCount < 3
        decodeLogCount += 1
        let cache = self.cache, size = shots[id]?.size ?? 0
        Task { [weak self] in
            let t0 = Date()
            // The score and feature print saved from an earlier session, if still valid.
            let (thumb, exposure, savedScore, savedPrint) = await Background.decode {
                (ImageLoading.thumbnail(at: url, maxPixelSize: 360), Exposure(contentsOf: url),
                 cache?.readSidecar(.score, name: id, size: size).flatMap { SavedAnalysis.score(from: $0) },
                 cache?.readSidecar(.print, name: id, size: size).flatMap { SavedAnalysis.print(from: $0) })
            }
            if logDetail {
                self?.camera.record(String(format: "Decode %@: %@ in %.2f s; saved score %@, saved print %@", id,
                                           thumb == nil ? "failed" : "ok", Date().timeIntervalSince(t0),
                                           savedScore == nil ? "no" : "yes", savedPrint == nil ? "no" : "yes"))
            }
            guard let self, self.finishThumbnail(id, key: key, thumb) else { return }
            self.update(id, key: key) { $0.exposure = exposure }
            if let savedScore {
                self.update(id, key: key) { $0.score = savedScore }
            } else {
                // Scoring only needs the preview, so it doesn't wait for the feature print. It
                // runs at background priority (behind grouping) unless the frame is on screen.
                self.enqueueScore(id)
            }
            let print: FeaturePrint?
            if let savedPrint {
                print = savedPrint
            } else {
                let t1 = Date()
                print = await Background.vision { () -> FeaturePrint? in
                    guard let small = ImageLoading.thumbnail(at: url, maxPixelSize: 512) else { return nil }
                    return try? FeaturePrinter.featurePrint(of: small)
                }
                if logDetail {
                    self.camera.record(String(format: "Vision %@: %@ in %.2f s", id, print == nil ? "failed" : "ok", Date().timeIntervalSince(t1)))
                }
                if let print, let cache {
                    Task { await Background.decode { SavedAnalysis.encode(print).map { cache.writeSidecar($0, .print, name: id, size: size) } } }
                }
            }
            guard self.update(id, key: key, { $0.print = print }) else { return }
            if self.order.contains(id) { self.scheduleRegroup() }
        }
    }

    private func enqueueScore(_ id: String) {
        guard !scoreQueue.contains(id) else { return }
        if urgentScores.contains(id) { scoreQueue.insert(id, at: 0) } else { scoreQueue.append(id) }
        guard scoreWorker == nil else { return }
        scoreWorker = Task { [weak self] in
            while let self, !self.scoreQueue.isEmpty {
                let id = self.scoreQueue.removeFirst()
                guard let shot = self.shots[id], shot.score == nil, !shot.scoreFailed,
                      let url = shot.previewURL else { continue }
                let log = self.scoreLogCount < 3
                self.scoreLogCount += 1
                await self.scoreShot(id, key: shot.key, url: url, log: log, urgent: self.urgentScores.contains(id))
            }
            self?.scoreWorker = nil
        }
    }

    /// Scores these frames (the moment on screen) before any others. Frames whose preview
    /// hasn't arrived yet go first when it does.
    func prioritizeScoring(_ ids: [String]) {
        urgentScores = Set(ids)
        let waiting = scoreQueue.filter(urgentScores.contains)
        scoreQueue.removeAll { urgentScores.contains($0) }
        scoreQueue.insert(contentsOf: waiting, at: 0)
    }

    /// The moment left the screen: its frames lose their priority.
    func endScoringPriority(_ ids: [String]) {
        if urgentScores == Set(ids) { urgentScores = [] }
    }

    /// Whether a frame is still waiting to be scored (merged frames never are).
    private func isScoring(_ id: String) -> Bool {
        guard let shot = shots[id] else { return false }
        return shot.score == nil && shot.isRankable && !shot.isMerged
    }

    /// What's known about a frame's faces (found while scoring).
    enum FaceStatus {
        case pending
        case measured([FaceBox])
        /// Never measured: a merged frame, or scoring failed.
        case unavailable
    }

    func faceStatus(_ id: String) -> FaceStatus {
        if let score = shots[id]?.score { return .measured(score.faces) }
        return isScoring(id) ? .pending : .unavailable
    }

    /// Each person's face across the frames: one row per person, one entry per frame (nil
    /// where they weren't found, or the frame wasn't measured).
    func faceRows(_ ids: [String]) -> [[FaceBox?]] {
        FaceTracks.match(ids.map { if case .measured(let faces) = faceStatus($0) { faces } else { [] } })
    }

    /// Measures focus, faces and aesthetics on the full 1920 px preview.
    private func scoreShot(_ id: String, key: String, url: URL, log: Bool, urgent: Bool) async {
        let t0 = Date()
        let measured = await Background.score(urgent: urgent) { () -> (CGImage, ShotScore)? in
            guard let image = ImageLoading.thumbnail(at: url, maxPixelSize: 1920),
                  let score = try? ShotScorer.measure(image) else { return nil }
            return (image, score)
        }
        guard let measured else {
            update(id, key: key) { $0.scoreFailed = true }
            camera.record("Score \(id): failed")
            return
        }
        let image = measured.0
        var score = measured.1
        score.aesthetics = await ShotScorer.aesthetics(of: image)
        if log {
            camera.record(String(format: "Score %@ in %.2f s%@: sharp %.0f, face %@, aesthetics %@",
                                 id, Date().timeIntervalSince(t0), urgent ? " (on screen)" : "", score.sharpness,
                                 score.faceQuality.map { String(format: "%.2f", $0) } ?? "none",
                                 score.aesthetics.map { String(format: "%.2f", $0) } ?? "none"))
        }
        // A score whose aesthetics request failed (e.g. under memory pressure) is used this
        // session but not saved, so the next session measures it again.
        guard update(id, key: key, { $0.score = score }), score.aesthetics != nil,
              let cache, let size = shots[id]?.size else { return }
        let saved = score
        Task { await Background.decode { SavedAnalysis.encode(saved).map { cache.writeSidecar($0, .score, name: id, size: size) } } }
    }

    /// Returns whether analysis should continue.
    private func finishThumbnail(_ id: String, key: String, _ thumbnail: CGImage?) -> Bool {
        let applied: Bool
        if let thumbnail {
            applied = update(id, key: key) { $0.thumbnail = UIImage(cgImage: thumbnail) }
        } else {
            // A cached file that doesn't decode would fail forever: drop it so a retry reads
            // the preview from the camera again.
            let cache = self.cache
            applied = update(id, key: key) {
                cache?.remove(name: $0.id, size: $0.size)
                $0.error = "Could not decode preview"
                $0.previewURL = nil
            }
            camera.record("Preview \(id): could not decode; removed from the cache so it's read again.")
        }
        // No regroup: grouping uses dates and prints, which a thumbnail doesn't change.
        return applied && thumbnail != nil
    }

    // MARK: Full RAF

    /// The shot's RAF if it's already downloaded.
    func cachedRawURL(_ id: String) -> URL? {
        guard let shot = shots[id] else { return nil }
        if let sources = shot.mergedFrom { return mergeEntries[mergeKey(sources)]?.dng }
        return rawCache.cachedURL(name: id, size: shot.size)
    }

    /// A shot's RAF: the cached copy, or a download (about 1.4 s for 33 MB). While the camera
    /// is unplugged this waits for it to come back (a download cut off by unplugging is
    /// retried), so callers never need to check the connection. Nil only if the download
    /// fails, the file is no longer on the card, the session ends, or the caller is cancelled.
    func rawURL(_ id: String) async -> URL? {
        guard let key = shots[id]?.key else { return nil }
        // A merged frame's RAW is its DNG (nil if the merge was cleared: never re-merged here).
        if let sources = shots[id]?.mergedFrom { return await mergedEntry(sources)?.dng }
        while !Task.isCancelled {
            guard shots[id]?.key == key else { return nil }
            if let cached = cachedRawURL(id) { return cached }
            switch connection {
            case .none:
                return nil
            case .reconnecting:
                for await state in $connection.values where state != .reconnecting { break }
            case .connected:
                if let url = await download(id) { return url }
                // On the phone there's nothing to wait for.
                if source != .camera { return nil }
                // A read can fail a moment before the unplug is reported: let it settle, then
                // a failure while still connected is real. Otherwise loop and wait.
                try? await Task.sleep(for: .seconds(1))
                if connection == .connected, camera.catalogComplete { return nil }
            }
        }
        return nil
    }

    /// One RAF download, shared by concurrent callers.
    private func download(_ id: String) async -> URL? {
        guard let shot = shots[id] else { return nil }
        if let running = rawDownloads[id] { return await running.value }
        let cache = rawCache
        let task = Task { [weak self] () -> URL? in
            guard let self else { return nil }
            let started = Date()
            do {
                let downloaded: URL
                switch shot.source {
                case .camera(let file):
                    downloaded = try await self.camera.download(file, to: cache.incoming)
                case .phone(let file):
                    downloaded = try await Task.detached(priority: .userInitiated) {
                        try LocalFiles.copy(file, into: cache.incoming)
                    }.value
                }
                try Task.checkCancellation()
                let url = try await Task.detached(priority: .userInitiated) {
                    let url = try cache.adopt(downloaded, name: shot.id, size: shot.size)
                    cache.prune()
                    return url
                }.value
                self.camera.record(String(format: "RAF %@: %.1f MB in %.2f s", shot.id,
                                          Double(shot.size) / 1_000_000, Date().timeIntervalSince(started)))
                return url
            } catch {
                if !Task.isCancelled {
                    self.camera.record("RAF \(shot.id) failed: \(error.localizedDescription)")
                }
                return nil
            }
        }
        rawDownloads[id] = task
        let url = await task.value
        // Only clear our own entry: a reset may have replaced it with a newer download.
        if rawDownloads[id] == task { rawDownloads[id] = nil }
        return url
    }

    /// Empties the RAF cache now (a rename on this thread, so downloads that start right after
    /// get a fresh folder) and deletes the old files in the background, along with any left
    /// over from a session that ended before its deletion finished.
    private func clearRawCache() {
        _ = rawCache.detach()
        let parent = rawCache.directory.deletingLastPathComponent()
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            for url in (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
            where url.lastPathComponent.hasPrefix("RAF-old-") {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: Preview cache

    /// Trims the cache (30 days unused, 500 MB cap, all cameras) off the main actor, then
    /// refreshes usage. Runs at launch and whenever the preview queue goes idle.
    func pruneCache() {
        let cache = cacheRoot
        Task {
            let started = Date()
            let result = await Task.detached(priority: .utility) { cache.prune() }.value
            camera.record(String(format: "Preview cache: %d previews, %lld of %lld MB; trimmed %d (%lld MB) in %.2f s.",
                                 result.remaining.files, result.remaining.bytes / 1_000_000,
                                 PreviewCache.defaultMaxBytes / 1_000_000, result.removed.files,
                                 result.removed.bytes / 1_000_000, Date().timeIntervalSince(started)))
            cacheUsage = result.remaining
        }
    }

    func clearCache() {
        let cache = cacheRoot
        Task {
            _ = await Task.detached(priority: .utility) { cache.clear() }.value
            cacheUsage = await Task.detached { cache.usage() }.value
        }
    }

    // MARK: Moments

    /// Regroups once for a burst of new feature prints (saved ones arrive hundreds at a time)
    /// instead of once per print.
    private func scheduleRegroup() {
        guard pendingRegroup == nil else { return }
        pendingRegroup = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.pendingRegroup = nil
            self.regroup()
        }
    }

    private var pendingRegroup: Task<Void, Never>?

    private func regroup() {
        // Undated shots (camera clock never set) have no time to group by: keep each one on
        // its own, spaced far apart, instead of collapsing them all into one moment.
        let items = order.enumerated().compactMap { index, id in
            shots[id].map { ($0, $0.date ?? Date(timeIntervalSinceReferenceDate: -1e9 + Double(index) * 86400)) }
        }
        var grouped = grouper
            .group(items, date: { $0.1 }, distance: { [self] a, b in distance(a.0, b.0) })
            .map { $0.map { $0.0.id } }

        // Brackets (for ranking) and merge groups (brackets, bursts and runs of them), groups
        // kept within one moment, each followed by its merged frame once merged.
        let date = { (item: (Shot, Date)) in item.0.date }, exposure = { (item: (Shot, Date)) in item.0.exposure }
        let similarity = { [self] (a: (Shot, Date), b: (Shot, Date)) in self.distance(a.0, b.0) }
        let found = mergeGroups.find(items, date: date, exposure: exposure, distance: similarity)
        brackets = found.brackets.map { r in items[r].map { $0.0.id } }
        bracketOf = [:]
        for (i, ids) in brackets.enumerated() { for id in ids { bracketOf[id] = i } }
        groups = found.groups.map { r in items[r].map { $0.0.id } }
        groupOf = [:]
        for (i, ids) in groups.enumerated() { for id in ids { groupOf[id] = i } }
        grouped = BracketFinder.keepTogether(grouped, brackets: groups)
        // Merged groups, and brackets merged before groups existed whose bracket is now part of
        // a bigger group (their merged frame and any pending save keep the bracket's key).
        let earlier = brackets.filter { !groups.contains($0) && knownMerges.contains(mergeKey($0)) }
        for ids in groups.filter({ knownMerges.contains(mergeKey($0)) }) + earlier {
            let merged = addMergedShot(ids)
            if let m = grouped.firstIndex(where: { $0.contains(ids.last!) }),
               let i = grouped[m].firstIndex(of: ids.last!) {
                grouped[m].insert(merged, at: i + 1)
            }
        }
        moments = grouped
    }

    // MARK: Brackets, groups and merges

    /// The bracket a frame belongs to (frame ids in time order), if any.
    func bracket(of id: String) -> [String]? {
        if let sources = shots[id]?.mergedFrom { return sources }
        return bracketOf[id].map { brackets[$0] }
    }

    /// The merge group a frame belongs to (frame ids in time order), if any; a merged frame's
    /// is its sources.
    func group(of id: String) -> [String]? {
        if let sources = shots[id]?.mergedFrom { return sources }
        return groupOf[id].map { groups[$0] }
    }

    /// Stable key of a group's merge: its frames' exact files.
    func mergeKey(_ ids: [String]) -> String {
        MergeCache.key(for: ids.map { shots[$0]?.key ?? $0 })
    }

    /// The merged frame's id for a group, e.g. `DSCF2729-merged`; `-HDR` for a bracket merged
    /// before groups existed that's now inside a bigger group (as it was named then).
    func mergedID(_ ids: [String]) -> String { "\(ids.first ?? "")-\(groups.contains(ids) ? "merged" : "HDR")" }

    func isMerged(_ ids: [String]) -> Bool { knownMerges.contains(mergeKey(ids)) }

    /// The reference frame of a bracket or group: the middle exposure of its bracket (the one
    /// around the group's middle frame, for a burst of brackets), else the middle frame in time
    /// (a burst). The others are aligned to it, and it shows wherever something moved.
    func referenceFrame(_ ids: [String]) -> String? {
        guard !ids.isEmpty else { return nil }
        let middle = ids[ids.count / 2]
        let inside = brackets.filter { b in b.allSatisfy(ids.contains) }
        if let bracket = inside.first(where: { $0.contains(middle) }) ?? inside.first {
            let exposures = bracket.compactMap { shots[$0]?.exposure }
            if exposures.count == bracket.count { return bracket[BracketFinder.referenceIndex(exposures)] }
        }
        return middle
    }

    /// Adds (or refreshes) the synthetic merged frame for a merged group and returns its id.
    @discardableResult
    private func addMergedShot(_ ids: [String]) -> String {
        let id = mergedID(ids)
        let key = Shot.mergeKey(camera: cameraID ?? "", merge: mergeKey(ids))
        guard let first = ids.first.flatMap({ shots[$0] }) else { return id }
        let entry = mergeEntries[mergeKey(ids)]
        if entry == nil { lookUpMerge(ids) }
        if var existing = shots[id], existing.key == key {
            if existing.previewURL != entry?.jpeg {
                existing.previewURL = entry?.jpeg
                if entry != nil { existing.mergeMissing = false }
                shots[id] = existing
                if let jpeg = entry?.jpeg { loadMergedThumbnail(id, key: key, url: jpeg) }
                // Merged again after being cleared: a selection waiting on it can save now.
                if entry != nil, picks.contains(key), saved[key] == nil { saves.save([id]) }
            }
            return id
        }
        let reference = referenceFrame(ids).flatMap { shots[$0] }
        var shot = Shot(id: id, source: first.source, size: first.size, date: first.date, key: key)
        shot.mergedFrom = ids
        shot.previewURL = entry?.jpeg
        // The reference frame's thumbnail stands in until the merged one decodes (or while
        // a pruned merge is rebuilt).
        shot.thumbnail = reference?.thumbnail
        shot.exposure = reference?.exposure
        shots[id] = shot
        if let jpeg = entry?.jpeg { loadMergedThumbnail(id, key: key, url: jpeg) }
        // Selected but not yet saved (e.g. cut off by an unplug): carry on, if the merge is
        // still on disk (otherwise once it's merged again).
        if entry != nil, picks.contains(key), saved[key] == nil { saves.save([id]) }
        return id
    }

    /// Finds a finished merge on disk off the main actor (once per bracket), then shows it.
    /// If it's gone (pruned, iOS cleared the cache, or made by an older version of the merge),
    /// the merged frame is shown dimmed with Merge again: merges are never started automatically.
    private func lookUpMerge(_ ids: [String]) {
        let key = mergeKey(ids), name = mergedID(ids), cache = mergeCache
        guard mergeLookups.insert(key).inserted else { return }
        Task {
            if let entry = await Background.decode({ cache.entry(key: key, name: name) }) {
                mergeEntries[key] = entry
                if order.contains(ids[0]) { regroup() }
            } else if mergeTasks[key] == nil, let shot = shots[name], shot.mergedFrom != nil {
                update(name, key: shot.key) { $0.mergeMissing = true }
                camera.record("Merge \(name): merged files were cleared from storage; tap Merge again to rebuild.")
            }
        }
    }

    private func loadMergedThumbnail(_ id: String, key: String, url: URL) {
        Task {
            let thumb = await Background.decode { ImageLoading.thumbnail(at: url, maxPixelSize: 360) }
            if let thumb { update(id, key: key) { $0.thumbnail = UIImage(cgImage: thumb) } }
        }
    }

    /// Merges a bracket: the Merge and Merge again buttons, and nothing else (a merge is a
    /// minute or more of full CPU on the phone). Progress and failures are in `merging`;
    /// when done the merged frame appears in its moment.
    func merge(_ ids: [String]) {
        camera.record("Merge \(mergedID(ids)): requested.")
        Task { _ = await mergedEntry(ids, mergingIfMissing: true) }
    }

    /// The bracket's merged DNG and JPEG if they're on disk, or a merge already running.
    /// Only `merge` passes `mergingIfMissing`: downloads the RAFs (waiting out an unplug),
    /// then decodes and merges them on the RAW queue (shared by concurrent callers).
    func mergedEntry(_ ids: [String], mergingIfMissing: Bool = false) async -> MergeCache.Entry? {
        let key = mergeKey(ids), name = mergedID(ids)
        let cache = mergeCache
        if let entry = mergeEntries[key] { return entry }
        if let entry = await Background.decode({ cache.entry(key: key, name: name) }) {
            mergeEntries[key] = entry
            return entry
        }
        if let running = mergeTasks[key] { return await running.value }
        guard mergingIfMissing else { return nil }
        let task = Task { [weak self] () -> MergeCache.Entry? in
            guard let self else { return nil }
            return await self.runMerge(ids, key: key, name: name)
        }
        mergeTasks[key] = task
        let entry = await task.value
        if mergeTasks[key] == task { mergeTasks[key] = nil }
        return entry
    }

    private func runMerge(_ ids: [String], key: String, name: String) async -> MergeCache.Entry? {
        let started = Date()
        func fail(_ reason: String) -> MergeCache.Entry? {
            merging[key] = .failed(reason)
            camera.record("Merge \(name) failed: \(reason)")
            return nil
        }
        // Work from hard links in our own folder: the RAF cache keeps only a few files and
        // other downloads may prune these mid-merge.
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("Merge-\(key)", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var raws: [URL] = []
        for (i, id) in ids.enumerated() {
            merging[key] = .running("Downloading \(i + 1) of \(ids.count)")
            guard let cached = await rawURL(id) else {
                return Task.isCancelled ? nil : fail("Couldn't download \(id)")
            }
            let link = work.appendingPathComponent(cached.lastPathComponent)
            guard (try? FileManager.default.linkOrCopy(cached, to: link)) != nil else { return fail("Couldn't copy \(id)") }
            raws.append(link)
        }
        let previews = ids.map { shots[$0]?.previewURL }
        let folder = mergeCache.folder(key: key)
        let sources = raws
        merging[key] = .running("Merging")
        let report: @Sendable (String) -> Void = { [weak self] step in
            Task { @MainActor in
                if case .running = self?.merging[key] { self?.merging[key] = .running(step) }
            }
        }
        let reference = referenceFrame(ids).flatMap { ids.firstIndex(of: $0) } ?? 0
        let result = await Background.raw { () -> Result<MergePipeline.Output, Error> in
            Result {
                try MergePipeline.run(raws: sources, reference: reference, previews: previews, name: name, into: folder,
                                      progress: report)
            }
        }
        switch result {
        case .failure(let error):
            try? FileManager.default.removeItem(at: folder)
            return fail(error.localizedDescription)
        case .success(let output):
            merging[key] = nil
            output.report.forEach { camera.record("Merge \(name): \($0)") }
            camera.record(String(format: "Merge %@: %@, done in %.1f s", name, output.summary,
                                 Date().timeIntervalSince(started)))
            knownMerges.insert(key)
            UserDefaults.standard.set(Array(knownMerges), forKey: Self.mergesKey)
            let entry = MergeCache.Entry(dng: output.dng, jpeg: output.jpeg)
            mergeEntries[key] = entry
            let cache = mergeCache
            Task {
                await Background.decode { cache.prune() }
                // Some may be gone now: forget them all and look them up again.
                mergeEntries = mergeEntries.filter { $0.key == key }
                mergeLookups = [key]
            }
            // The shot picks up the new files (or appears, for a first merge).
            if order.contains(ids[0]) { regroup() }
            return entry
        }
    }

    private func distance(_ a: Shot, _ b: Shot) -> Float? {
        let key = "\(a.key)|\(b.key)"
        if let cached = distanceCache[key] { return cached }
        guard let pa = a.print, let pb = b.print, let d = pa.distance(to: pb) else { return nil }
        distanceCache[key] = d
        return d
    }

    /// The moment as it is now: a viewer keeps the ids it was opened with, but merging adds
    /// a merged frame (and regrouping may change it). Falls back to `ids`.
    func liveMoment(_ ids: [String]) -> [String] {
        guard let first = ids.first else { return ids }
        return moments.first { $0.contains(first) } ?? ids
    }

    /// "Merged" for a moment with a merged frame, "Bracket" or "Burst" for one with a group to
    /// merge.
    func bracketLabel(of ids: [String]) -> String? {
        if ids.contains(where: { shots[$0]?.isMerged == true }) { return "Merged" }
        if ids.contains(where: { bracketOf[$0] != nil }) { return "Bracket" }
        return ids.contains { groupOf[$0] != nil } ? "Burst" : nil
    }

    /// A moment's label: its time, or the first file name for undated shots.
    func timeLabel(of ids: [String]) -> String {
        guard let first = ids.first else { return "" }
        return shots[first]?.date?.formatted(date: .omitted, time: .shortened) ?? first
    }

    /// A moment's best-shot ranking: each frame's breakdown (score parts and flaws such as
    /// "Soft focus") and the suggested frame (nil for single frames).
    struct Ranking {
        let breakdowns: [String: BestShot.Breakdown]
        let suggested: String?
    }

    /// Ranks a moment once every frame that can be scored is scored. Frames that failed
    /// (unreadable preview, scoring error) are left out rather than holding up the rest.
    /// Compute it once per render and read everything from it.
    func ranking(of ids: [String]) -> Ranking? {
        // Brackets skip ranking: their dark and bright frames would be flagged as flawed.
        let candidates = ids.filter { shots[$0]?.isRankable == true && bracket(of: $0) == nil }
        let scores = candidates.compactMap { shots[$0]?.score }
        guard !candidates.isEmpty, scores.count == candidates.count else { return nil }
        let ranked = BestShot.rank(scores)
        let best = candidates.count > 1 ? BestShot.bestIndex(ranked).map { candidates[$0] } : nil
        return Ranking(breakdowns: Dictionary(uniqueKeysWithValues: zip(candidates, ranked)), suggested: best)
    }

    /// The frame that stands for a moment: the first selected, else the suggestion, else the
    /// middle frame that loaded (so the feed doesn't flicker or lead with a failed frame).
    func hero(of ids: [String], ranking: Ranking? = nil) -> String {
        if let pick = selected(in: ids).first ?? (ranking ?? self.ranking(of: ids))?.suggested { return pick }
        // A bracket's merged frame, else its middle exposure.
        if let merged = ids.first(where: { shots[$0]?.isMerged == true }) { return merged }
        if let bracket = ids.lazy.compactMap({ self.bracket(of: $0) }).first,
           let reference = referenceFrame(bracket) { return reference }
        let usable = ids.filter { shots[$0]?.error == nil }
        let pool = usable.isEmpty ? ids : usable
        return pool[pool.count / 2]
    }

    // MARK: Selection

    func isSelected(_ id: String) -> Bool {
        shots[id].map { picks.contains($0.key) } ?? false
    }

    /// Selected frames among `ids`, in their order.
    func selected(in ids: [String]) -> [String] {
        ids.filter(isSelected)
    }

    func isSaved(_ id: String) -> Bool {
        shots[id].map { saved[$0.key] != nil } ?? false
    }

    /// The Photos asset a saved frame was saved as.
    func assetID(_ id: String) -> String? {
        shots[id].flatMap { saved[$0.key] }
    }

    func selectionState(_ id: String) -> SelectionCircle.Kind {
        isSaved(id) ? .saved : isSelected(id) ? .selected : .unselected
    }

    /// Selecting saves to Photos in the background. Deselecting drops an unsaved frame from
    /// the queue, or asks iOS to delete a saved one from Photos (and stays selected if the
    /// owner keeps it), so selection always matches what's in Photos.
    func toggleSelection(_ id: String) {
        guard let key = shots[id]?.key else { return }
        guard picks.contains(key) else {
            picks.insert(key)
            persistPicks()
            recordKeeper(id)
            saves.save([id])
            return
        }
        if let asset = saved[key] {
            Task { await deleteKeeper(key: key, assetID: asset) }
        } else {
            forgetKeepers([key])
            saves.unqueue(key: key)
        }
    }

    /// Asks iOS to delete a kept photo from Photos; if it goes, it's forgotten (unsaved on the
    /// card again). Returns whether it was deleted.
    @discardableResult
    func deleteKeeper(key: String, assetID: String) async -> Bool {
        guard await PhotoSaver.delete(assetID: assetID) else { return false }
        forgetKeepers([key])
        return true
    }

    /// Forgets kept photos (Remove from Keepers, or deleted in Photos): they leave the Library
    /// and show as unsaved next time their card is plugged in. Photos is untouched.
    func forgetKeepers(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        for key in keys {
            saved[key] = nil
            savedFormats[key] = nil
            picks.remove(key)
            keepers[key] = nil
        }
        UserDefaults.standard.set(savedFormats, forKey: Self.savedFormatsKey)
        UserDefaults.standard.set(saved, forKey: Self.savedKey)
        persistPicks()
        persistKeepers()
    }

    /// Remembers a selected frame's name, date and moment for the Library. The moment is the
    /// one on screen when it was picked; a save that finishes later keeps it.
    private func recordKeeper(_ id: String) {
        guard let shot = shots[id] else { return }
        let moment = moments.first { $0.contains(id) }?.first.flatMap { shots[$0]?.key }
        let old = keepers[shot.key]
        let record = KeeperRecord(name: id, date: shot.date, moment: moment ?? old?.moment)
        guard record != old else { return }
        keepers[shot.key] = record
        persistKeepers()
    }

    private func persistKeepers() {
        UserDefaults.standard.set(try? JSONEncoder().encode(keepers), forKey: Self.keepersKey)
    }

    /// A save finished. Also (re)selects it: it's in Photos now, even if it was deselected
    /// while being written.
    func markSaved(id: String, key: String, assetID: String, format: SaveFormat) {
        if shots[id]?.key == key { recordKeeper(id) }
        saved[key] = assetID
        UserDefaults.standard.set(saved, forKey: Self.savedKey)
        savedFormats[key] = format.rawValue
        UserDefaults.standard.set(savedFormats, forKey: Self.savedFormatsKey)
        if picks.insert(key).inserted { persistPicks() }
    }

    private func persistPicks() {
        UserDefaults.standard.set(Array(picks), forKey: Self.picksKey)
    }

    /// Selected frames on the card not yet in Photos (e.g. cut off by an earlier unplug),
    /// in time order.
    private func unsavedSelections() -> [String] {
        shots.values
            .filter { picks.contains($0.key) && saved[$0.key] == nil }
            .sorted { ($0.date ?? .distantPast, $0.id) < ($1.date ?? .distantPast, $1.id) }
            .map(\.id)
    }

    /// The frame to compare `top` against: the best-ranked other frame, else the next one in
    /// time. Nil for single frames.
    func challenger(for top: String, in ids: [String], ranking: Ranking?) -> String? {
        let others = ids.filter { $0 != top }
        guard !others.isEmpty else { return nil }
        if let totals = ranking?.breakdowns.mapValues(\.total),
           let best = others.max(by: { (totals[$0] ?? -1) < (totals[$1] ?? -1) }) {
            return best
        }
        let i = ids.firstIndex(of: top) ?? 0
        return i + 1 < ids.count ? ids[i + 1] : ids[i - 1]
    }

    /// Time gap and visual distance from the previous frame in time order, for calibration.
    func stepFromPrevious(_ id: String) -> (gap: TimeInterval?, distance: Float?) {
        guard let i = order.firstIndex(of: id), i > 0,
              let current = shots[id], let previous = shots[order[i - 1]] else { return (nil, nil) }
        var gap: TimeInterval?
        if let c = current.date, let p = previous.date { gap = c.timeIntervalSince(p) }
        return (gap, distance(previous, current))
    }
}

/// What the Library knows about a kept photo besides its Photos asset (`keepers.v1`).
struct KeeperRecord: Codable, Equatable {
    /// The camera's file name, e.g. DSCF3650 (or DSCF2729-merged for a merge).
    var name: String
    /// When it was taken (the camera's clock).
    var date: Date?
    /// The `Shot.key` of the first frame of the moment it was picked from.
    var moment: String?
}
