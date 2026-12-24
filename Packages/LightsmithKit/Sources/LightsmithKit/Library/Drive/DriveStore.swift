import Foundation
import os

/// The Google Drive store (docs/LIBRARY-FORMAT-PLAN.md, "Stores › Google Drive"): a visible
/// `Lightsmith Library` folder in My Drive holding
///
/// - `Originals/`: the RAF/DNG files, flat across all days, each with `appProperties.key`;
/// - `Records/`: one JSON per photo with its item and all its variants (`DriveRecordFile`);
/// - `Previews/`: each photo's shared `preview.heic`, as `<name>.heic`;
/// - `Small Previews/`: its small copy (`PreviewTiers.smallPixels`), as `<name>.heic`, what a
///   phone fetches instead; followed in the feed, listed once where it never was;
/// - `Measurements/`: the photos' measurement files (`PhotoMeasurements`' records and masks),
///   as `<name>-<file>`, each with `appProperties` key, file and kind "measurement"; looked up
///   by key and file anywhere in the library (two devices may each have made the folder), not
///   followed in the feed;
/// - `Presets/`: the library's own records (`SharedRecord`), one JSON each, with
///   `appProperties.record` its file name; followed in the feed, listed once on a first sync;
/// - `snapshot.json`: every record and the change-feed page token it was made at, so a new
///   device reads one file instead of thousands.
///
/// The library writes one record at a time, but Drive holds one file per photo, so `write`
/// reads that photo's file, replaces the one record and writes the file back. Drive has no
/// compare-and-swap, so before rewriting it checks the file's `headRevisionId` against the
/// last one seen; if it moved, it rereads and replaces again (settling the record with the
/// library's own merge rules if another device changed that same record meanwhile).
///
/// Originals upload with Drive's resumable protocol through a foreground session, one at a
/// time, chunk by chunk: the session URI and confirmed offset are saved after every chunk,
/// so a failure, a quit or a reboot resumes from what Google says it has. `putOriginal`
/// queues the upload and returns; `originalState` reports stored once Google has the whole
/// file. `pendingUploads()`, `suspendUploads()` and `backgroundTransfer(for:)` let the app
/// hand an unfinished upload to a background session when it leaves the foreground.
///
/// Sync state (folder IDs, page token, preview and original file IDs) is saved in
/// `stateDirectory` by `saveState()`, after the library has saved its catalog, so the page
/// token never runs ahead of the catalog. Each photo's record file, as last read or written
/// with its revision, is kept beside it (`DriveRecords/`) and pending uploads in
/// `drive-uploads.json`, both written as they change.
public actor DriveStore: LibraryStore {
    public static let libraryFolderName = "Lightsmith Library"
    static let originalsName = "Originals"
    static let recordsName = "Records"
    static let previewsName = "Previews"
    /// Each variant's own preview, apart from `Previews/` (the photos' shared ones), so the
    /// change feed and the shared-preview lookups never mistake one for the other.
    static let variantPreviewsName = "Variant Previews"
    static let smallPreviewsName = "Small Previews"
    static let measurementsName = "Measurements"
    static let presetsName = "Presets"
    static let snapshotName = "snapshot.json"

    public struct Options: Sendable {
        /// Bytes per upload request. Google wants multiples of 256 KiB (except the last).
        public var uploadChunkSize: Int
        /// Bytes per ranged download request (each one reports progress).
        public var downloadChunkSize: Int

        public init(uploadChunkSize: Int = 8 * 1_048_576, downloadChunkSize: Int = 4 * 1_048_576) {
            self.uploadChunkSize = uploadChunkSize
            self.downloadChunkSize = downloadChunkSize
        }
    }

    /// An original on its way to Drive.
    public struct PendingUpload: Codable, Sendable, Equatable {
        /// "key/fileName".
        public var id: String
        public var key: String
        public var fileName: String
        public var size: Int64
        /// The staged file, relative to the home directory when inside it (app container
        /// paths change between installs).
        var sourcePath: String
        public var sessionURI: URL?
        /// Bytes Google has confirmed.
        public var confirmed: Int64
        public var started: Date

        public var source: URL { DriveStore.resolve(sourcePath) }
    }

    public let client: DriveClient
    public nonisolated let options: Options
    private let stateURL: URL?
    private let uploadsURL: URL?
    private let mirrorDirectory: URL?
    private let cacheDirectory: URL
    private let cellular: @Sendable () -> Bool

    struct FileRef: Codable, Equatable {
        var id: String
        var revision: String?
    }

    /// A library-wide record's file and, as they're small, its bytes at `revision` (nil when
    /// found by search and not read yet).
    struct SharedFile: Codable, Equatable {
        var id: String
        var revision: String?
        var data: Data?
    }

    /// A variant's own preview in `Variant Previews/`, and the recipe it was made from.
    struct VariantPreviewRef: Codable, Equatable {
        var id: String
        var key: String
        var variant: UUID
        var version: String
    }

    struct OriginalRef: Codable, Equatable {
        var id: String
        var key: String
        var fileName: String
        var size: Int64
    }

    struct SyncState: Codable {
        var version = 1
        var library: String?
        var originals: String?
        var records: String?
        var previews: String?
        var variantPreviews: String?
        var smallPreviews: String?
        var presets: String?
        /// `Measurements/`, made when first written to (nil: not looked for yet).
        var measurements: String?
        var snapshot: String?
        var pageToken: String?
        /// Key → its preview file.
        var previewFiles: [String: FileRef] = [:]
        /// Key → its preview's small copy in `Small Previews/`. Nil until the folder has been
        /// listed once (state or a snapshot from before small previews).
        var smallPreviewFiles: [String: FileRef]?
        /// "key/fileName" → the original in `Originals/` (only complete uploads are files).
        var originalFiles: [String: OriginalRef] = [:]
        /// Key → variant → its preview in `Variant Previews/`. Nil until the folder has been
        /// listed once (state from before variant previews were followed, or with the older
        /// shape this replaced); use the helpers below.
        var variantPreviewsByKey: [String: [UUID: VariantPreviewRef]]?
        /// `SharedRecord.fileName` → its file in `Presets/` and bytes, at the revision last read
        /// or written here.
        var sharedFiles: [String: SharedFile]?
        /// `Presets/` has been listed here. Its own flag: writing a preset fills `sharedFiles`
        /// before any listing, and a device that kept syncing on an app that didn't follow
        /// presets moved its change feed past the ones made elsewhere.
        var presetsListed: Bool?
    }

    /// A photo's record file as last read or written here.
    struct MirrorEntry: Codable {
        var key: String
        var fileId: String
        var revision: String?
        var name: String?
        var file: Data
    }

    private var state = SyncState()
    private var mirror: [String: MirrorEntry] = [:]
    private var uploads: [String: PendingUpload] = [:]
    /// Names claimed for photos not yet written (key → name).
    private var claims: [String: String] = [:]
    private var pump: Task<Void, Never>?
    private var uploadsPaused = false
    /// Downloads of originals under way, one per original (key/fileName).
    private var downloads: [String: Task<URL, Error>] = [:]
    /// Finding or making the folders, shared by everything that needs them at once.
    private var folderSetup: Task<Void, Error>?

    /// Why the last `changes()` couldn't reach Drive (it throws `folderUnavailable`), so the
    /// app can tell "signed out" from "offline".
    public private(set) var lastSyncError: Error?
    /// Why the last upload attempt stopped; uploads are tried again on the next
    /// `putOriginal`, `changes()` or `resumeUploads()`.
    public private(set) var lastUploadError: Error?

    static let log = Logger(subsystem: "LightsmithKit", category: "DriveStore")

    /// `stateDirectory` holds the sync state (nil: memory only, for tests);
    /// `cacheDirectory` holds downloaded originals (purgeable).
    /// `cellular`: whether originals may go up and down on cellular now (the owner's setting);
    /// records and previews always may.
    public init(client: DriveClient, stateDirectory: URL?, cacheDirectory: URL, options: Options = Options(),
                cellular: @escaping @Sendable () -> Bool = { true }) {
        self.client = client
        self.cellular = cellular
        self.options = options
        self.cacheDirectory = cacheDirectory
        stateURL = stateDirectory?.appendingPathComponent("drive-state.json")
        uploadsURL = stateDirectory?.appendingPathComponent("drive-uploads.json")
        mirrorDirectory = stateDirectory?.appendingPathComponent("DriveRecords")
        if let stateURL, let data = try? Data(contentsOf: stateURL),
           let loaded = try? JSONDecoder().decode(SyncState.self, from: data), loaded.version == 1 {
            state = loaded
        }
        if let uploadsURL, let data = try? Data(contentsOf: uploadsURL),
           let loaded = try? JSONDecoder().decode([String: PendingUpload].self, from: data) {
            uploads = loaded
        }
        if let mirrorDirectory {
            let decoder = JSONDecoder()
            for url in (try? FileManager.default.contentsOfDirectory(at: mirrorDirectory, includingPropertiesForKeys: nil)) ?? []
            where url.pathExtension == "json" {
                if let data = try? Data(contentsOf: url), let entry = try? decoder.decode(MirrorEntry.self, from: data) {
                    mirror[entry.key] = entry
                }
            }
        }
    }

    /// A store signed in with `auth`, over a foreground `URLSession`.
    public init(auth: DriveAuth, stateDirectory: URL?, cacheDirectory: URL, options: Options = Options(),
                cellular: @escaping @Sendable () -> Bool = { true }) {
        self.init(client: DriveClient(transport: URLSessionDriveTransport(), tokens: auth),
                  stateDirectory: stateDirectory, cacheDirectory: cacheDirectory, options: options, cellular: cellular)
    }

    public func forgetReads() throws {
        for key in Array(mirror.keys) { dropMirror(key) }
        state.pageToken = nil
        state.sharedFiles = nil
        state.presetsListed = nil
        try saveState()
    }

    public func saveState() throws {
        guard let stateURL else { return }
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    // MARK: Local state

    private func saveUploads() {
        guard let uploadsURL else { return }
        do {
            try FileManager.default.createDirectory(at: uploadsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(uploads).write(to: uploadsURL, options: .atomic)
        } catch {
            Self.log.error("Uploads not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func mirrorURL(_ key: String) -> URL? {
        mirrorDirectory?.appendingPathComponent("\(LibraryCoding.digest(key)).json")
    }

    private func setMirror(_ entry: MirrorEntry) {
        mirror[entry.key] = entry
        guard let url = mirrorURL(entry.key) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entry).write(to: url, options: .atomic)
        } catch {
            Self.log.error("Record copy not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func dropMirror(_ key: String) {
        mirror[key] = nil
        if let url = mirrorURL(key) { try? FileManager.default.removeItem(at: url) }
    }

    private func mirrorEntry(key: String, file: DriveFile, data: Data) -> MirrorEntry {
        let name = (try? DriveRecordFile(data: data)).flatMap { $0.itemData }
            .flatMap { try? LibraryCoding.decoder().decode(LibraryPhotoItem.self, from: $0) }?.name
        return MirrorEntry(key: key, fileId: file.id, revision: file.headRevisionId, name: name ?? file.appProperties["name"], file: data)
    }

    private func stored(_ key: String) -> StoredPhoto? {
        guard let entry = mirror[key] else { return nil }
        guard let file = try? DriveRecordFile(data: entry.file), var stored = file.stored(previewTag: previewTag(key)) else {
            Self.log.error("Unreadable record file for \(key, privacy: .public)")
            return nil
        }
        stored.variantPreviews = (state.variantPreviewsByKey?[key] ?? [:]).mapValues(\.version)
        stored.smallPreviewTag = state.smallPreviewFiles?[key].map { $0.revision ?? $0.id }
        return stored
    }

    private func setVariantPreview(_ ref: VariantPreviewRef) {
        if state.variantPreviewsByKey == nil { state.variantPreviewsByKey = [:] }
        state.variantPreviewsByKey![ref.key, default: [:]][ref.variant] = ref
    }

    /// The variant preview that is file `id`, if any.
    private func variantPreview(file id: String) -> VariantPreviewRef? {
        state.variantPreviewsByKey?.values.lazy.compactMap { $0.values.first { $0.id == id } }.first
    }

    /// A file in `Variant Previews/`, from the feed or a listing.
    private func noteVariantPreview(_ file: DriveFile, _ pass: inout Pass) {
        guard let key = file.appProperties["key"], let variant = file.appProperties["variant"].flatMap(UUID.init),
              let version = file.appProperties["version"] else { return }
        let ref = VariantPreviewRef(id: file.id, key: key, variant: variant, version: version)
        pass.goneFiles.remove(file.id)
        let known = state.variantPreviewsByKey?[key]?[variant]
        // Already known (this device's own upload coming back), or a second one for the variant
        // (made on two devices at once; the lowest ID stays, as everywhere): nothing changed.
        if let known, known == ref || known.id < file.id { return }
        setVariantPreview(ref)
        pass.touched.insert(key)
    }

    /// Lists `Variant Previews/` (a first sync, or state from before they were followed).
    private func listVariantPreviews(_ pass: inout Pass) async throws {
        state.variantPreviewsByKey = [:]
        for file in try await client.list(DriveQuery().inParent(state.variantPreviews!).notTrashed()) {
            noteVariantPreview(file, &pass)
        }
    }

    /// Lists `Small Previews/` (a first sync, or state from before they were followed).
    private func listSmallPreviews() async throws {
        var found: [String: FileRef] = [:]
        for file in try await client.list(DriveQuery().inParent(state.smallPreviews!).notTrashed()) {
            if let key = file.appProperties["key"] { found[key] = FileRef(id: file.id, revision: file.headRevisionId) }
        }
        state.smallPreviewFiles = found
    }

    private func previewTag(_ key: String) -> String? {
        state.previewFiles[key].map { $0.revision ?? $0.id }
    }

    static func slot(_ key: String, _ fileName: String) -> String { "\(key)/\(fileName)" }

    static func storedPath(_ url: URL) -> String {
        let home = NSHomeDirectory()
        let path = url.standardizedFileURL.path
        return path.hasPrefix(home + "/") ? "~/" + path.dropFirst(home.count + 1) : path
    }

    static func resolve(_ path: String) -> URL {
        path.hasPrefix("~/") ? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(String(path.dropFirst(2)))
            : URL(fileURLWithPath: path)
    }

    private func cachedOriginalURL(_ key: String, _ fileName: String) -> URL {
        cacheDirectory.appendingPathComponent("Originals").appendingPathComponent(LibraryCoding.digest(key))
            .appendingPathComponent(fileName)
    }

    // MARK: Folders

    /// Finds or makes `Lightsmith Library` and its folders. With `drive.file`, Lightsmith only sees
    /// what it made, so a folder the owner made by hand with the same name isn't used.
    private func ensureFolders() async throws {
        if state.library != nil, state.originals != nil, state.records != nil, state.previews != nil,
           state.variantPreviews != nil, state.smallPreviews != nil, state.presets != nil { return }
        if let folderSetup { return try await folderSetup.value }
        let setup = Task { try await self.makeFolders() }
        folderSetup = setup
        defer { folderSetup = nil }
        try await setup.value
    }

    private func makeFolders() async throws {
        if state.library == nil {
            let query = DriveQuery().inParent("root").named(Self.libraryFolderName).folders().notTrashed()
            let found = try await client.list(query).min { $0.id < $1.id }
            let made: DriveFile
            if let found {
                made = found
            } else {
                made = try await client.createFolder(Self.libraryFolderName, parent: nil, appProperties: ["keepers": "library"])
            }
            state.library = made.id
        }
        let library = state.library!
        func folder(_ name: String) async throws -> String {
            let query = DriveQuery().inParent(library).named(name).folders().notTrashed()
            if let found = try await client.list(query).min(by: { $0.id < $1.id }) { return found.id }
            return try await client.createFolder(name, parent: library).id
        }
        if state.originals == nil { state.originals = try await folder(Self.originalsName) }
        if state.records == nil { state.records = try await folder(Self.recordsName) }
        if state.previews == nil { state.previews = try await folder(Self.previewsName) }
        if state.variantPreviews == nil { state.variantPreviews = try await folder(Self.variantPreviewsName) }
        if state.smallPreviews == nil { state.smallPreviews = try await folder(Self.smallPreviewsName) }
        if state.presets == nil { state.presets = try await folder(Self.presetsName) }
    }

    // MARK: Record files

    /// The file as Drive has it now, or nil if it's gone or in the trash.
    private func liveFile(_ id: String) async throws -> DriveFile? {
        do {
            let meta = try await client.get(id)
            return meta.trashed ? nil : meta
        } catch DriveError.notFound {
            return nil
        }
    }

    /// The photo's record file as Drive has it now (downloaded only when its revision moved),
    /// or nil if there's none.
    private func current(_ key: String) async throws -> MirrorEntry? {
        try await ensureFolders()
        if let entry = mirror[key] {
            guard let meta = try await liveFile(entry.fileId) else {
                dropMirror(key)
                return try await lookup(key)
            }
            if meta.headRevisionId == entry.revision { return entry }
            let fresh = mirrorEntry(key: key, file: meta, data: try await client.download(meta.id))
            setMirror(fresh)
            return fresh
        }
        return try await lookup(key)
    }

    /// Searches `Records/` for the photo's file (kept on another device, not yet in the feed).
    private func lookup(_ key: String) async throws -> MirrorEntry? {
        let query = DriveQuery().inParent(state.records!).property("key", key).notTrashed()
        guard let file = try await client.list(query).min(by: { $0.id < $1.id }) else { return nil }
        let entry = mirrorEntry(key: key, file: file, data: try await client.download(file.id))
        setMirror(entry)
        return entry
    }

    public func read(_ record: RecordName, of item: LibraryPhotoItem) async throws -> Data? {
        guard let entry = try await current(item.key) else { return nil }
        return try DriveRecordFile(data: entry.file).record(record)
    }

    public func write(_ data: Data, as record: RecordName, of item: LibraryPhotoItem) async throws {
        try await ensureFolders()
        let key = item.key
        // What the library saw when it read the record just before (read → settle → write).
        var base = mirror[key].flatMap { try? DriveRecordFile(data: $0.file).record(record) }
        var value = data
        for _ in 0..<8 {
            let entry: MirrorEntry
            if let known = mirror[key] {
                entry = known
            } else if let found = try await lookup(key) {
                entry = found
            } else {
                try await createRecordFile(value, as: record, of: item)
                return
            }
            guard let meta = try await liveFile(entry.fileId) else {
                // Deleted on another device: writing brings the photo back (the library only
                // writes to a photo it still has).
                dropMirror(key)
                continue
            }
            if meta.headRevisionId != entry.revision {
                // Changed since we last read it: read again, and check again before writing.
                setMirror(mirrorEntry(key: key, file: meta, data: try await client.download(meta.id)))
                continue
            }
            var file = try DriveRecordFile(data: entry.file)
            if file.isReadOnly { throw LibraryError.readOnly }
            let theirs = file.record(record)
            if let theirs, theirs != base, theirs != value {
                // Another device changed this very record after the library read it: settle the
                // two by the library's rules, as it would have.
                value = LibraryMerge.settle(ours: value, theirs: theirs, record: record)
            }
            base = theirs
            if theirs == value { return }
            file.set(value, for: record)
            if file.itemData == nil { file.set(try LibraryCoding.encoder().encode(item), for: .item) }
            let bytes = try file.encoded()
            let updated = try await client.update(entry.fileId, data: bytes, mimeType: DriveRecordFile.mimeType)
            setMirror(mirrorEntry(key: key, file: updated, data: bytes))
            return
        }
        throw DriveError.busy
    }

    private func createRecordFile(_ data: Data, as record: RecordName, of item: LibraryPhotoItem) async throws {
        var file = DriveRecordFile(key: item.key)
        file.set(record == .item ? data : try LibraryCoding.encoder().encode(item), for: .item)
        if record != .item { file.set(data, for: record) }
        let bytes = try file.encoded()
        let made = try await client.create("\(item.name).json", parent: state.records!,
                                           appProperties: ["key": item.key, "name": item.name],
                                           data: bytes, mimeType: DriveRecordFile.mimeType)
        setMirror(mirrorEntry(key: item.key, file: made, data: bytes))
        claims[item.key] = nil
    }

    // MARK: Claim

    public func claim(key: String, name base: String, date: Date, fileExtension ext: String) async throws -> StoreClaim {
        do {
            if let entry = try await current(key), let stored = stored(entry.key) { return .existing(stored) }
        } catch let error where Self.isOffline(error) || error as? DriveError == .signedOut {
            // Offline: keep anyway. Names only need to be unique for the owner browsing Drive,
            // and records and originals are found by key, so a clash found later is harmless.
            Self.log.info("Claiming \(key, privacy: .public) offline")
            if let stored = stored(key) { return .existing(stored) }
            return .new(name: claims[key] ?? localName(base, ext: ext, key: key))
        }
        if let name = claims[key] { return .new(name: name) }
        var name = base
        var attempt = 1
        while try await isTaken(name, ext: ext, key: key) {
            attempt += 1
            name = "\(base)-\(attempt)"
        }
        claims[key] = name
        return .new(name: name)
    }

    /// An error for the log: a network error by its code only (its description can carry the
    /// request's URL, which for an upload holds the session).
    public static func describe(_ error: Error) -> String {
        if let error = error as? URLError { return "URLError \(error.code.rawValue)" }
        return String(describing: error)
    }

    static func isOffline(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case DriveError.http(let status, let reason, _) = error { return DriveClient.isRetryable(status, reason: reason) }
        return false
    }

    private func takenLocally(_ name: String, ext: String, key: String) -> Bool {
        let fileName = ext.isEmpty ? name : "\(name).\(ext)"
        if claims.contains(where: { $0.key != key && $0.value == name }) { return true }
        if mirror.values.contains(where: { $0.key != key && $0.name == name }) { return true }
        if state.originalFiles.values.contains(where: { $0.key != key && $0.fileName == fileName }) { return true }
        return uploads.values.contains { $0.key != key && $0.fileName == fileName }
    }

    private func localName(_ base: String, ext: String, key: String) -> String {
        var name = base
        var attempt = 1
        while takenLocally(name, ext: ext, key: key) {
            attempt += 1
            name = "\(base)-\(attempt)"
        }
        claims[key] = name
        return name
    }

    /// Another frame has the name: a record by that name, or an original by that file name,
    /// anywhere in the library (`Originals/` is flat across all days).
    private func isTaken(_ name: String, ext: String, key: String) async throws -> Bool {
        if takenLocally(name, ext: ext, key: key) { return true }
        let fileName = ext.isEmpty ? name : "\(name).\(ext)"
        let originals = try await client.list(DriveQuery().inParent(state.originals!).named(fileName).notTrashed())
        if originals.contains(where: { $0.appProperties["key"] != key }) { return true }
        let records = try await client.list(DriveQuery().inParent(state.records!).property("name", name).notTrashed())
        return records.contains { $0.appProperties["key"] != key }
    }

    // MARK: Changes

    public func changes() async throws -> StoreChanges {
        try await changes(arriving: { _ in })
    }

    public func changes(arriving: @escaping @Sendable ([StoredPhoto]) async -> Void) async throws -> StoreChanges {
        do {
            let out = try await fetchChanges(arriving: arriving)
            lastSyncError = nil
            if !uploads.isEmpty { startPump() }
            return out
        } catch let error as LibraryError {
            throw error
        } catch {
            lastSyncError = error
            Self.log.error("Drive unavailable: \(Self.describe(error), privacy: .public)")
            throw LibraryError.folderUnavailable
        }
    }

    /// What one pass over the feed (or a first load) found.
    private struct Pass {
        var touched = Set<String>()
        var removed = Set<String>()
        /// Record files to download: file ID → (key, revision).
        var fetch: [String: (key: String, revision: String?)] = [:]
        /// Keys with more than one record file: key → the extra files.
        var duplicates: [String: [DriveFile]] = [:]
        /// Second copies of an original (the frame kept on two devices at once).
        var extraOriginals = Set<String>()
        /// Record copies to drop, and preview and original files gone: applied only once the
        /// pass has succeeded, with the page token, so a pass that fails part way is replayed
        /// in full next time.
        var drops = Set<String>()
        var goneFiles = Set<String>()
        /// Library-wide records to download: file ID → (record, revision).
        var sharedFetch: [String: (record: SharedRecord, revision: String?)] = [:]
        /// Library-wide records read this pass (file name → file), taken into the state with
        /// the page token.
        var sharedRead: [String: SharedFile] = [:]
        var out = StoreChanges()

        /// The photo's record copy as this pass sees it.
        func known(_ key: String, in mirror: [String: MirrorEntry]) -> MirrorEntry? {
            drops.contains(key) ? nil : mirror[key]
        }
    }

    /// Takes a record copy this pass fetched (and undoes a drop of it earlier in the pass).
    private func takeRecord(_ entry: MirrorEntry, _ pass: inout Pass) {
        pass.drops.remove(entry.key)
        setMirror(entry)
    }

    /// Record files downloaded at once in a pass (each is small: the wait is the round trip).
    static let recordFetchesInFlight = 8
    /// Photos handed on per batch while a pass reads records (`changes(arriving:)`).
    static let arrivingBatch = 100

    private func fetchChanges(arriving: @escaping @Sendable ([StoredPhoto]) async -> Void) async throws -> StoreChanges {
        try await ensureFolders()
        var pass = Pass()
        var token: String
        let firstSync = state.pageToken == nil
        if let saved = state.pageToken {
            token = saved
        } else {
            // First use here: Drive's "now", then everything up to it.
            let start = try await client.startPageToken()
            if let snapshotToken = try await loadSnapshot(&pass) {
                token = snapshotToken
            } else {
                try await loadListing(&pass)
                token = start
            }
        }
        // Never listed here (a snapshot or state from before they were followed): once.
        if state.variantPreviewsByKey == nil { try await listVariantPreviews(&pass) }
        if state.smallPreviewFiles == nil { try await listSmallPreviews() }
        // Listed on a first sync, and once on state from before presets were followed.
        if firstSync || state.presetsListed != true { try await listSharedRecords(&pass) }
        while true {
            let page = try await client.changes(since: token)
            for change in page.changes { apply(change, &pass) }
            pass.out.looked += page.changes.count
            if let next = page.nextPageToken {
                token = next
                continue
            }
            if let fresh = page.newStartPageToken { token = fresh }
            break
        }
        // Photos are handed on as they're read only when no library-wide record (a refined
        // stock's version) is waiting: the library takes those before the photos on them.
        try await fetchRecords(&pass, arriving: pass.sharedFetch.isEmpty ? arriving : nil)
        try await settleDuplicates(&pass)
        try await fetchSharedRecords(&pass)
        for id in pass.extraOriginals.sorted() {
            try await client.trash(id)
            pass.out.duplicateOriginalsRemoved += 1
        }
        // Done: only now is the pass's position, and what it dropped, taken as read.
        for key in pass.drops { dropMirror(key) }
        for id in pass.goneFiles {
            for (key, ref) in state.previewFiles where ref.id == id { state.previewFiles[key] = nil }
            for (key, ref) in state.smallPreviewFiles ?? [:] where ref.id == id { state.smallPreviewFiles?[key] = nil }
            for (slot, ref) in state.originalFiles where ref.id == id { state.originalFiles[slot] = nil }
            if let ref = variantPreview(file: id) { state.variantPreviewsByKey?[ref.key]?[ref.variant] = nil }
            for (name, ref) in state.sharedFiles ?? [:] where ref.id == id { state.sharedFiles?[name] = nil }
        }
        state.sharedFiles = (state.sharedFiles ?? [:]).merging(pass.sharedRead) { $1 }
        state.presetsListed = true
        state.pageToken = token

        for key in pass.touched.sorted() {
            if let stored = stored(key) { pass.out.changed.append(stored) }
        }
        pass.out.removed = pass.removed.filter { mirror[$0] == nil }.sorted()
        return pass.out
    }

    private func apply(_ change: DriveChange, _ pass: inout Pass) {
        guard let file = change.file, !change.removed, !file.trashed else {
            forget(change.fileId, &pass)
            return
        }
        let parents = Set(file.parents)
        if let records = state.records, parents.contains(records) {
            guard let key = file.appProperties["key"] else { return }
            let known = pass.known(key, in: mirror)
            if let known, known.fileId != file.id {
                pass.duplicates[key, default: []].removeAll { $0.id == file.id }
                pass.duplicates[key, default: []].append(file)
            } else if known?.revision != file.headRevisionId || known == nil {
                pass.fetch[file.id] = (key, file.headRevisionId)
            }
            pass.touched.insert(key)
            pass.removed.remove(key)
        } else if let previews = state.previews, parents.contains(previews) {
            guard let key = file.appProperties["key"] else { return }
            state.previewFiles[key] = FileRef(id: file.id, revision: file.headRevisionId)
            pass.goneFiles.remove(file.id)
            pass.touched.insert(key)
        } else if let folder = state.smallPreviews, parents.contains(folder) {
            guard let key = file.appProperties["key"] else { return }
            let ref = FileRef(id: file.id, revision: file.headRevisionId)
            pass.goneFiles.remove(file.id)
            // This device's own upload coming back: nothing changed.
            guard state.smallPreviewFiles?[key] != ref else { return }
            if state.smallPreviewFiles == nil { state.smallPreviewFiles = [:] }
            state.smallPreviewFiles![key] = ref
            pass.touched.insert(key)
        } else if let originals = state.originals, parents.contains(originals) {
            noteOriginal(file, &pass)
        } else if let folder = state.variantPreviews, parents.contains(folder) {
            noteVariantPreview(file, &pass)
        } else if let folder = state.presets, parents.contains(folder) {
            noteSharedRecord(file, &pass)
        }
    }

    /// An original in `Originals/`. A second one for the same key and name with the same size
    /// (both devices uploaded the frame before either saw the other's) is trashed: the one
    /// with the higher ID, so every device keeps the same one.
    private func noteOriginal(_ file: DriveFile, _ pass: inout Pass) {
        guard let key = file.appProperties["key"] else { return }
        let slot = Self.slot(key, file.name)
        let ref = OriginalRef(id: file.id, key: key, fileName: file.name, size: file.size ?? 0)
        if let known = state.originalFiles[slot], known.id != ref.id, known.size == ref.size {
            let (keep, extra) = known.id < ref.id ? (known, ref) : (ref, known)
            state.originalFiles[slot] = keep
            pass.extraOriginals.insert(extra.id)
        } else {
            state.originalFiles[slot] = ref
        }
        pass.goneFiles.remove(file.id)
    }

    /// A file gone from the library (trashed, deleted, or no longer visible).
    private func forget(_ fileId: String, _ pass: inout Pass) {
        if let entry = mirror.values.first(where: { $0.fileId == fileId && !pass.drops.contains($0.key) }) {
            pass.drops.insert(entry.key)
            if var others = pass.duplicates[entry.key], !others.isEmpty {
                // Another device merged the photo's files into one and trashed this one.
                let next = others.removeFirst()
                pass.duplicates[entry.key] = others
                pass.fetch[next.id] = (entry.key, next.headRevisionId)
            } else {
                pass.touched.remove(entry.key)
                pass.removed.insert(entry.key)
            }
        }
        if let pending = pass.fetch.removeValue(forKey: fileId), pass.known(pending.key, in: mirror) == nil {
            pass.touched.remove(pending.key)
            pass.removed.insert(pending.key)
        }
        for (key, files) in pass.duplicates where files.contains(where: { $0.id == fileId }) {
            pass.duplicates[key] = files.filter { $0.id != fileId }
        }
        for files in [state.previewFiles, state.smallPreviewFiles ?? [:]] {
            if let (key, _) = files.first(where: { $0.value.id == fileId }) {
                pass.goneFiles.insert(fileId)
                if pass.known(key, in: mirror) != nil { pass.touched.insert(key) }
            }
        }
        if state.originalFiles.values.contains(where: { $0.id == fileId }) { pass.goneFiles.insert(fileId) }
        if let ref = variantPreview(file: fileId) {
            pass.goneFiles.insert(fileId)
            if pass.known(ref.key, in: mirror) != nil { pass.touched.insert(ref.key) }
        }
        pass.sharedFetch[fileId] = nil
        if state.sharedFiles?.values.contains(where: { $0.id == fileId }) ?? false { pass.goneFiles.insert(fileId) }
    }

    private func fetchRecords(_ pass: inout Pass, arriving: (@Sendable ([StoredPhoto]) async -> Void)?) async throws {
        let wanted = pass.fetch.sorted(by: { $0.key < $1.key })
        let client = client
        var start = 0
        while start < wanted.count {
            let batch = Array(wanted[start..<min(start + Self.arrivingBatch, wanted.count)])
            start += batch.count
            // Downloaded side by side; taken in order, as before.
            var downloads: [String: Data?] = [:]
            try await withThrowingTaskGroup(of: (String, Data?).self) { group in
                var next = batch.makeIterator()
                func add() {
                    guard let (fileId, _) = next.next() else { return }
                    group.addTask {
                        do { return (fileId, try await client.download(fileId)) } catch DriveError.notFound { return (fileId, nil) }
                    }
                }
                for _ in 0..<Self.recordFetchesInFlight { add() }
                while let (fileId, data) = try await group.next() {
                    downloads[fileId] = .some(data)
                    add()
                }
            }
            var taken: [String] = []
            for (fileId, wanted) in batch {
                guard let data = downloads[fileId] ?? nil else {
                    if pass.known(wanted.key, in: mirror) == nil { pass.touched.remove(wanted.key); pass.removed.insert(wanted.key) }
                    continue
                }
                pass.out.recordsRead += 1
                if let known = pass.known(wanted.key, in: mirror), known.fileId != fileId {
                    // Found as another file of a key already known: a duplicate.
                    pass.duplicates[wanted.key, default: []].append(DriveFile(id: fileId, name: "", headRevisionId: wanted.revision))
                    continue
                }
                let file = DriveFile(id: fileId, name: "", headRevisionId: wanted.revision)
                takeRecord(mirrorEntry(key: wanted.key, file: file, data: data), &pass)
                taken.append(wanted.key)
            }
            if let arriving, start < wanted.count {
                let photos = taken.filter { pass.duplicates[$0, default: []].isEmpty }.compactMap(stored)
                if !photos.isEmpty { await arriving(photos) }
            }
        }
    }

    /// Two record files for one photo (two devices kept the same frame before either saw the
    /// other's, or Drive's search hadn't caught up): merged into the one with the lowest ID, by
    /// the library's rules, and the others trashed. Every device picks the same one.
    private func settleDuplicates(_ pass: inout Pass) async throws {
        for (key, extras) in pass.duplicates where !extras.isEmpty {
            guard let known = pass.known(key, in: mirror) else { continue }
            var files: [(id: String, file: DriveRecordFile)] = []
            if let file = try? DriveRecordFile(data: known.file) { files.append((known.fileId, file)) }
            for extra in extras {
                guard let data = try? await client.download(extra.id), let file = try? DriveRecordFile(data: data) else { continue }
                pass.out.recordsRead += 1
                files.append((extra.id, file))
            }
            guard files.count > 1 else { continue }
            files.sort { $0.id < $1.id }
            let keep = files[0].id
            let merged = DriveRecordFile.merged(files.map(\.file))
            let bytes = try merged.encoded()
            let updated = try await client.update(keep, data: bytes, mimeType: DriveRecordFile.mimeType)
            takeRecord(mirrorEntry(key: key, file: updated, data: bytes), &pass)
            for other in files.dropFirst() {
                try await client.trash(other.id)
                pass.out.conflictsResolved += 1
            }
            pass.touched.insert(key)
        }
    }

    /// Lists the whole library (a first sync with no snapshot).
    private func loadListing(_ pass: inout Pass) async throws {
        let records = try await client.list(DriveQuery().inParent(state.records!).notTrashed())
        var seen = Set<String>()
        for file in records.sorted(by: { $0.id < $1.id }) {
            guard let key = file.appProperties["key"] else { continue }
            pass.out.looked += 1
            pass.touched.insert(key)
            if seen.contains(key) {
                pass.duplicates[key, default: []].append(file)
                continue
            }
            seen.insert(key)
            if let known = mirror[key], known.fileId == file.id, known.revision == file.headRevisionId { continue }
            setMirror(mirrorEntry(key: key, file: file, data: try await client.download(file.id)))
            pass.out.recordsRead += 1
        }
        for key in mirror.keys where !seen.contains(key) {
            pass.drops.insert(key)
            pass.removed.insert(key)
        }
        state.previewFiles = [:]
        for file in try await client.list(DriveQuery().inParent(state.previews!).notTrashed()) {
            if let key = file.appProperties["key"] { state.previewFiles[key] = FileRef(id: file.id, revision: file.headRevisionId) }
        }
        state.originalFiles = [:]
        for file in try await client.list(DriveQuery().inParent(state.originals!).notTrashed()) { noteOriginal(file, &pass) }
        try await listVariantPreviews(&pass)
        try await listSmallPreviews()
    }

    // MARK: Library-wide records

    /// A file in `Presets/`, from the feed or a listing: fetched when its revision isn't the
    /// one last read or written here (this device's own write coming back is skipped).
    private func noteSharedRecord(_ file: DriveFile, _ pass: inout Pass) {
        guard let name = file.appProperties["record"], let record = SharedRecord(fileName: name) else { return }
        pass.goneFiles.remove(file.id)
        if let known = pass.sharedRead[name] ?? state.sharedFiles?[name], known.id == file.id,
           known.revision == file.headRevisionId { return }
        pass.sharedFetch[file.id] = (record, file.headRevisionId)
    }

    /// Lists `Presets/` (a first sync, or state from before presets were followed).
    private func listSharedRecords(_ pass: inout Pass) async throws {
        for file in try await client.list(DriveQuery().inParent(state.presets!).notTrashed()) {
            noteSharedRecord(file, &pass)
        }
    }

    /// Downloads the records the pass found changed. Two files for one record (made on two
    /// devices before Drive's search found the other) are settled into the one with the lowest
    /// ID, by the library's rules, and the other trashed, so every device keeps the same one.
    private func fetchSharedRecords(_ pass: inout Pass) async throws {
        // Independent and small: downloaded together (a first sync may have many).
        let client = client
        let downloaded = try await withThrowingTaskGroup(of: (String, Data?).self) { group in
            for fileId in pass.sharedFetch.keys {
                group.addTask {
                    do {
                        return (fileId, try await client.download(fileId))
                    } catch DriveError.notFound {
                        return (fileId, nil)
                    }
                }
            }
            return try await group.reduce(into: [String: Data]()) { $0[$1.0] = $1.1 }
        }
        for (fileId, wanted) in pass.sharedFetch.sorted(by: { $0.key < $1.key }) {
            guard var data = downloaded[fileId] else { continue }
            let name = wanted.record.fileName
            pass.out.recordsRead += 1
            var keep = SharedFile(id: fileId, revision: wanted.revision, data: data)
            if let known = pass.sharedRead[name] ?? state.sharedFiles?[name], known.id != fileId {
                let other = known.data != nil ? known.data : try? await client.download(known.id)
                if let other {
                    let settled = LibraryMerge.settle(ours: data, theirs: other, shared: wanted.record)
                    let (low, high) = known.id < fileId ? (known.id, fileId) : (fileId, known.id)
                    if settled == (low == fileId ? data : other) {
                        // The file kept already holds the winner.
                        if low != fileId { keep = SharedFile(id: known.id, revision: known.revision, data: other) }
                    } else {
                        let updated = try await client.update(low, data: settled, mimeType: "application/json")
                        keep = SharedFile(id: updated.id, revision: updated.headRevisionId, data: settled)
                    }
                    try await client.trash(high)
                    pass.out.conflictsResolved += 1
                    data = settled
                }
            }
            pass.sharedRead[name] = keep
            pass.out.shared[wanted.record] = data
        }
    }

    /// The record's file in `Presets/`: the one known here, else found by search.
    private func sharedFile(_ record: SharedRecord) async throws -> SharedFile? {
        if let known = state.sharedFiles?[record.fileName] { return known }
        let query = DriveQuery().inParent(state.presets!).property("record", record.fileName).notTrashed()
        guard let file = try await client.list(query).min(by: { $0.id < $1.id }) else { return nil }
        return SharedFile(id: file.id, revision: nil, data: nil)
    }

    private func setSharedFile(_ record: SharedRecord, _ ref: SharedFile?) {
        if state.sharedFiles == nil { state.sharedFiles = [:] }
        state.sharedFiles![record.fileName] = ref
    }

    public func readShared(_ record: SharedRecord) async throws -> Data? {
        try await ensureFolders()
        guard let ref = try await sharedFile(record) else { return nil }
        guard let meta = try await liveFile(ref.id) else {
            setSharedFile(record, nil)
            return nil
        }
        // Downloaded only when it moved on since it was last read or written here.
        if meta.headRevisionId == ref.revision, let data = ref.data { return data }
        let data = try await client.download(meta.id)
        setSharedFile(record, SharedFile(id: meta.id, revision: meta.headRevisionId, data: data))
        return data
    }

    /// Replaces the record's file. Drive has no compare-and-swap, so if the file moved on since
    /// it was last read here (the library reads just before it writes), the two are settled
    /// again by the library's rules first.
    public func writeShared(_ data: Data, as record: SharedRecord) async throws {
        try await ensureFolders()
        for _ in 0..<8 {
            guard let ref = try await sharedFile(record) else {
                let made = try await client.create(record.fileName, parent: state.presets!,
                                                   appProperties: ["record": record.fileName],
                                                   data: data, mimeType: "application/json")
                setSharedFile(record, SharedFile(id: made.id, revision: made.headRevisionId, data: data))
                return
            }
            guard let meta = try await liveFile(ref.id) else {
                setSharedFile(record, nil)
                continue
            }
            var value = data
            if meta.headRevisionId != ref.revision {
                let theirs = try await client.download(meta.id)
                value = LibraryMerge.settle(ours: data, theirs: theirs, shared: record)
                if value == theirs {
                    setSharedFile(record, SharedFile(id: meta.id, revision: meta.headRevisionId, data: theirs))
                    return
                }
            }
            let updated = try await client.update(meta.id, data: value, mimeType: "application/json")
            setSharedFile(record, SharedFile(id: updated.id, revision: updated.headRevisionId, data: value))
            return
        }
        throw DriveError.busy
    }

    // MARK: Snapshot

    /// Loads `snapshot.json` if there is one; returns the page token it was made at.
    private func loadSnapshot(_ pass: inout Pass) async throws -> String? {
        let query = DriveQuery().inParent(state.library!).named(Self.snapshotName).notTrashed()
        guard let file = try await client.list(query).min(by: { $0.id < $1.id }) else { return nil }
        let data = try await client.download(file.id)
        guard let snapshot = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (snapshot["format"] as? NSNumber)?.intValue == 1,
              let token = snapshot["pageToken"] as? String else {
            Self.log.error("snapshot.json unreadable or from a newer app; listing instead")
            return nil
        }
        state.snapshot = file.id
        var seen = Set<String>()
        for record in snapshot["records"] as? [[String: Any]] ?? [] {
            guard let key = record["key"] as? String, let fileId = record["fileId"] as? String,
                  let object = record["file"] as? [String: Any],
                  let bytes = try? DriveRecordFile(object: object).encoded() else { continue }
            seen.insert(key)
            pass.touched.insert(key)
            pass.out.looked += 1
            setMirror(MirrorEntry(key: key, fileId: fileId, revision: record["revision"] as? String,
                                  name: record["name"] as? String, file: bytes))
        }
        for key in mirror.keys where !seen.contains(key) {
            pass.drops.insert(key)
            pass.removed.insert(key)
        }
        func previews(_ name: String) -> [String: FileRef]? {
            guard let list = snapshot[name] as? [[String: Any]] else { return nil }
            var files: [String: FileRef] = [:]
            for preview in list {
                guard let key = preview["key"] as? String, let id = preview["fileId"] as? String else { continue }
                files[key] = FileRef(id: id, revision: preview["revision"] as? String)
            }
            return files
        }
        state.previewFiles = previews("previews") ?? [:]
        // Absent from older snapshots: then nil, and listed.
        state.smallPreviewFiles = previews("smallPreviews")
        state.originalFiles = [:]
        for original in snapshot["originals"] as? [[String: Any]] ?? [] {
            guard let key = original["key"] as? String, let id = original["fileId"] as? String,
                  let name = original["fileName"] as? String else { continue }
            let size = (original["size"] as? NSNumber)?.int64Value ?? 0
            state.originalFiles[Self.slot(key, name)] = OriginalRef(id: id, key: key, fileName: name, size: size)
        }
        // Absent from older snapshots: then nil, and listed.
        state.variantPreviewsByKey = nil
        if let list = snapshot["variantPreviews"] as? [[String: Any]] {
            state.variantPreviewsByKey = [:]
            for p in list {
                guard let key = p["key"] as? String, let id = p["fileId"] as? String,
                      let variant = (p["variant"] as? String).flatMap(UUID.init), let version = p["version"] as? String
                else { continue }
                setVariantPreview(VariantPreviewRef(id: id, key: key, variant: variant, version: version))
            }
        }
        return token
    }

    /// Writes `snapshot.json`: every record file, preview and original this device knows, and
    /// the page token they're current to, for a new device to start from. Call it after a
    /// `changes()` (a reconcile), when the device has been quiet for a while, or after a bulk
    /// job. Returns how many photos it holds.
    @discardableResult
    public func writeSnapshot() async throws -> Int {
        guard let token = state.pageToken else { throw DriveError.notSynced }
        try await ensureFolders()
        var records: [[String: Any]] = []
        for entry in mirror.values.sorted(by: { $0.key < $1.key }) {
            guard let file = try? DriveRecordFile(data: entry.file) else { continue }
            var record: [String: Any] = ["key": entry.key, "fileId": entry.fileId, "file": file.raw]
            if let revision = entry.revision { record["revision"] = revision }
            if let name = entry.name { record["name"] = name }
            records.append(record)
        }
        func previews(_ files: [String: FileRef]) -> [[String: Any]] {
            files.sorted { $0.key < $1.key }.map {
                var p: [String: Any] = ["key": $0.key, "fileId": $0.value.id]
                if let revision = $0.value.revision { p["revision"] = revision }
                return p
            }
        }
        let originals: [[String: Any]] = state.originalFiles.values.sorted { ($0.key, $0.fileName) < ($1.key, $1.fileName) }.map {
            ["key": $0.key, "fileName": $0.fileName, "fileId": $0.id, "size": $0.size]
        }
        let variantPreviews: [[String: Any]] = (state.variantPreviewsByKey ?? [:]).values.flatMap(\.values)
            .sorted { ($0.key, $0.variant.uuidString) < ($1.key, $1.variant.uuidString) }
            .map { ["key": $0.key, "variant": $0.variant.uuidString, "fileId": $0.id, "version": $0.version] }
        var snapshot: [String: Any] = ["format": 1, "pageToken": token, "made": LibraryCoding.string(from: Date()),
                                       "records": records, "previews": previews(state.previewFiles), "originals": originals,
                                       "variantPreviews": variantPreviews]
        if let small = state.smallPreviewFiles { snapshot["smallPreviews"] = previews(small) }
        let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys, .withoutEscapingSlashes])
        var id = state.snapshot
        if id == nil {
            let query = DriveQuery().inParent(state.library!).named(Self.snapshotName).notTrashed()
            id = try await client.list(query).min(by: { $0.id < $1.id })?.id
        }
        if let existing = id {
            do {
                _ = try await client.update(existing, data: data, mimeType: "application/json")
                state.snapshot = existing
                return records.count
            } catch DriveError.notFound {}
        }
        let made = try await client.create(Self.snapshotName, parent: state.library!, appProperties: ["keepers": "snapshot"],
                                           data: data, mimeType: "application/json")
        state.snapshot = made.id
        return records.count
    }

    // MARK: Previews

    public func putPreview(_ data: Data, of item: LibraryPhotoItem) async throws {
        try await ensureFolders()
        let file = try await updateOrCreate(
            known: state.previewFiles[item.key]?.id,
            find: DriveQuery().inParent(state.previews!).property("key", item.key),
            update: { try await self.client.update($0, data: data, mimeType: "image/heic") },
            create: {
                try await self.client.create("\(item.name).heic", parent: self.state.previews!, appProperties: ["key": item.key],
                                             data: data, mimeType: "image/heic")
            })
        state.previewFiles[item.key] = FileRef(id: file.id, revision: file.headRevisionId)
    }

    public func putSmallPreview(_ data: Data, of item: LibraryPhotoItem) async throws {
        try await ensureFolders()
        let file = try await updateOrCreate(
            known: state.smallPreviewFiles?[item.key]?.id,
            find: DriveQuery().inParent(state.smallPreviews!).property("key", item.key),
            update: { try await self.client.update($0, data: data, mimeType: "image/heic") },
            create: {
                try await self.client.create("\(item.name).heic", parent: self.state.smallPreviews!, appProperties: ["key": item.key],
                                             data: data, mimeType: "image/heic")
            })
        if state.smallPreviewFiles == nil { state.smallPreviewFiles = [:] }
        state.smallPreviewFiles![item.key] = FileRef(id: file.id, revision: file.headRevisionId)
    }

    /// Updates the file (`known`, else the first `find` matches), or creates it if there's none
    /// or it went meanwhile.
    private func updateOrCreate(known: String?, find: DriveQuery, update: (String) async throws -> DriveFile,
                                create: () async throws -> DriveFile) async throws -> DriveFile {
        var id = known
        if id == nil { id = try await client.list(find.notTrashed()).min(by: { $0.id < $1.id })?.id }
        if let id {
            do { return try await update(id) } catch DriveError.notFound {}
        }
        return try await create()
    }

    /// The photo's shared preview (`preview.heic`, the main variant's), if it has one.
    public func readPreview(of item: LibraryPhotoItem) async throws -> Data? {
        try await ensureFolders()
        var id = state.previewFiles[item.key]?.id
        if id == nil {
            id = try await client.list(DriveQuery().inParent(state.previews!).property("key", item.key).notTrashed())
                .min(by: { $0.id < $1.id })?.id
        }
        guard let id else { return nil }
        do { return try await client.download(id) } catch DriveError.notFound { return nil }
    }

    /// As of the last sync: no request unless the feed or a listing said there's one.
    public func readSmallPreview(of item: LibraryPhotoItem) async throws -> Data? {
        guard let id = state.smallPreviewFiles?[item.key]?.id else { return nil }
        do { return try await client.download(id) } catch DriveError.notFound { return nil }
    }

    /// A variant's preview: one file per variant in `Variant Previews/`, its recipe's version in
    /// its properties.
    public func putVariantPreview(_ data: Data, variant: UUID, version: String, of item: LibraryPhotoItem) async throws {
        try await ensureFolders()
        let file = try await updateOrCreate(
            known: state.variantPreviewsByKey?[item.key]?[variant]?.id,
            find: DriveQuery().inParent(state.variantPreviews!).property("key", item.key).property("variant", variant.uuidString),
            // Content and recipe in one request, so they never disagree.
            update: { try await self.client.update($0, data: data, mimeType: "image/heic", appProperties: ["version": version]) },
            create: {
                try await self.client.create("\(item.name)-\(variant.uuidString).heic", parent: self.state.variantPreviews!,
                                             appProperties: ["key": item.key, "variant": variant.uuidString, "version": version],
                                             data: data, mimeType: "image/heic")
            })
        setVariantPreview(VariantPreviewRef(id: file.id, key: item.key, variant: variant, version: version))
    }

    public func readVariantPreview(variant: UUID, version: String, of item: LibraryPhotoItem) async throws -> Data? {
        // As of the last sync: no request unless the feed said there's one for this recipe.
        guard let ref = state.variantPreviewsByKey?[item.key]?[variant], ref.version == version else { return nil }
        do { return try await client.download(ref.id) } catch DriveError.notFound { return nil }
    }

    // MARK: Measurement files

    /// `Measurements/`, found or made on first use (not in `ensureFolders`: older state has no field).
    private func measurementsFolder() async throws -> String {
        try await ensureFolders()
        if let id = state.measurements { return id }
        let query = DriveQuery().inParent(state.library!).named(Self.measurementsName).folders().notTrashed()
        var id = try await client.list(query).min(by: { $0.id < $1.id })?.id
        if id == nil { id = try await client.createFolder(Self.measurementsName, parent: state.library!).id }
        state.measurements = id
        return id!
    }

    static let measurementKind = "measurement"

    /// The file by key and name in whichever `Measurements/` it went to; the lowest ID, as
    /// everywhere, if two devices wrote it at once.
    private func measurementFile(_ name: String, of item: LibraryPhotoItem) async throws -> DriveFile? {
        try await client.list(DriveQuery().property("key", item.key).property("file", name)
            .property("kind", Self.measurementKind).notTrashed())
            .min(by: { $0.id < $1.id })
    }

    public func putMeasurementFile(_ data: Data, named name: String, of item: LibraryPhotoItem) async throws {
        guard try await measurementFile(name, of: item) == nil else { return }
        let folder = try await measurementsFolder()
        let mimeType = name.hasSuffix(".png") ? "image/png" : "application/json"
        _ = try await client.create("\(item.name)-\(name)", parent: folder,
                                    appProperties: ["key": item.key, "file": name, "kind": Self.measurementKind],
                                    data: data, mimeType: mimeType)
    }

    public func readMeasurementFile(named name: String, of item: LibraryPhotoItem) async throws -> Data? {
        try await ensureFolders()
        guard let file = try await measurementFile(name, of: item) else { return nil }
        do { return try await client.download(file.id) } catch DriveError.notFound { return nil }
    }

    // MARK: Bringing an archive in (docs/DRIVE-ADOPT-PLAN.md)

    /// The `appProperties` an original brought in carries beside its key: `adopted` to find
    /// them again (Drive can only search a property by its value), `adoptedFrom`, the folder it
    /// came from, and `adoptedSource`, the archive file it's a copy of (none on the one moved
    /// by the first trial, Dec 23, before copying).
    public static let adoptedProperty = "adopted"
    public static let adoptedFromProperty = "adoptedFrom"
    public static let adoptedSourceProperty = "adoptedSource"

    /// `Originals/`, made if needed, and the library's own folders (`Lightsmith Library` and
    /// those in it), which an import never scans.
    public func adoptionFolders() async throws -> (originals: String, own: Set<String>) {
        try await ensureFolders()
        let own = [state.library, state.originals, state.records, state.previews, state.variantPreviews, state.smallPreviews, state.presets,
                   state.measurements].compactMap { $0 }
        return (state.originals!, Set(own))
    }

    /// Every photo's key, as this device last synced.
    public func keys() -> [String] { Array(mirror.keys) }

    /// Whether the photo has its record file, as this device knows.
    public func hasPhoto(_ key: String) -> Bool { mirror[key] != nil }

    /// Whether the photo was in the library and removed since: its record file is in Drive's
    /// trash (`remove` trashes, never deletes).
    public func wasRemoved(_ key: String) async throws -> Bool {
        try await ensureFolders()
        return try await client.list(DriveQuery().inParent(state.records!).property("key", key)).contains { $0.trashed }
    }

    /// A name for a photo brought in place, unique among what this device knows (call after a
    /// sync), held for `key` until its record is written.
    public func reserveName(_ base: String, ext: String, key: String) -> String {
        claims[key] ?? localName(base, ext: ext, key: key)
    }

    /// A name and key for a photo brought in whose name and size another frame already has
    /// (camera numbers wrap; uncompressed RAFs are all one size): the key takes the name it's
    /// given ("DSCF0001-2"), so it's its own.
    public func reserveDistinctName(_ base: String, ext: String, camera: String, size: Int64) -> (name: String, key: String) {
        func key(_ name: String) -> String { CullingModel.Shot.key(camera: camera, name: name, size: size) }
        var attempt = 2
        var name = "\(base)-\(attempt)"
        while takenLocally(name, ext: ext, key: key(name)) || mirror[key(name)] != nil {
            attempt += 1
            name = "\(base)-\(attempt)"
        }
        claims[key(name)] = name
        return (name, key(name))
    }

    /// Copies `file` into `Originals/` as `fileName`, tagged with its key and where it came
    /// from, with `mover`: a client that can see it (the library's own `drive.file` sign-in
    /// can't, but can read the copy, the app's own). `existing`: the copy an earlier run made.
    /// A copy that doesn't match the file's size and checksum is put in the trash, and throws.
    public func copyOriginal(_ file: DriveFile, as fileName: String, key: String, existing: DriveFile?,
                             mover: DriveClient) async throws -> DriveFile {
        try await ensureFolders()
        let copy: DriveFile
        if let existing {
            copy = existing
        } else {
            let from = file.appProperties[Self.adoptedFromProperty] ?? file.parents.first ?? ""
            let properties = ["key": key, Self.adoptedProperty: "1", Self.adoptedFromProperty: from, Self.adoptedSourceProperty: file.id]
            copy = try await mover.copy(file.id, to: state.originals!, name: fileName, appProperties: properties)
        }
        guard copy.size == file.size, copy.md5Checksum == file.md5Checksum else {
            try await mover.trash(copy.id)
            throw DriveError.malformed("the copy of \(file.name) doesn't match it")
        }
        state.originalFiles[Self.slot(key, copy.name)] = OriginalRef(id: copy.id, key: key, fileName: copy.name,
                                                                     size: copy.size ?? file.size ?? 0)
        return copy
    }

    /// Writes a photo brought in: its record file (item and first variant in one
    /// request, through the store's own client so every device can read it) and its shared
    /// preview. With `checkExisting` (resuming), a record file already in Drive is kept.
    public func adoptRecords(item: LibraryPhotoItem, itemData: Data, variant: UUID, variantData: Data,
                             preview: Data?, smallPreview: Data?, checkExisting: Bool) async throws {
        try await ensureFolders()
        let exists = mirror[item.key] != nil
        if !exists, !(checkExisting ? try await lookup(item.key) != nil : false) {
            var file = DriveRecordFile(key: item.key)
            file.set(itemData, for: .item)
            file.set(variantData, for: .variant(variant))
            let bytes = try file.encoded()
            let made = try await client.create("\(item.name).json", parent: state.records!,
                                               appProperties: ["key": item.key, "name": item.name],
                                               data: bytes, mimeType: DriveRecordFile.mimeType)
            setMirror(mirrorEntry(key: item.key, file: made, data: bytes))
        }
        claims[item.key] = nil
        if let preview, state.previewFiles[item.key] == nil {
            // The small copy first, as the library sends them (`putSmallPreview`).
            if let smallPreview { try await putSmallPreview(smallPreview, of: item) }
            try await putPreview(preview, of: item)
        }
    }

    /// Whether the store's own sign-in can read the file: the check before a whole archive is
    /// brought in (`DriveAdoption`). Throws for anything but "not found" (offline, say).
    public func canRead(_ fileId: String) async throws -> Bool {
        do {
            _ = try await client.get(fileId)
            return true
        } catch DriveError.notFound {
            return false
        }
    }

    // MARK: Removing

    public func remove(_ item: LibraryPhotoItem) async throws {
        try await ensureFolders()
        let key = item.key
        var ids = Set<String>()
        if let entry = mirror[key] { ids.insert(entry.fileId) }
        for folder in [state.records!, state.previews!, state.smallPreviews!, state.variantPreviews!, state.originals!] {
            for file in try await client.list(DriveQuery().inParent(folder).property("key", key).notTrashed()) { ids.insert(file.id) }
        }
        let measurements = DriveQuery().property("key", key).property("kind", Self.measurementKind).notTrashed()
        for file in try await client.list(measurements) { ids.insert(file.id) }
        if let preview = state.previewFiles[key] { ids.insert(preview.id) }
        for ref in state.originalFiles.values where ref.key == key { ids.insert(ref.id) }
        // Trashed rather than deleted: the owner can restore from Drive's trash, and every
        // device sees it as a change.
        for id in ids.sorted() { try await client.trash(id) }
        dropMirror(key)
        state.previewFiles[key] = nil
        state.smallPreviewFiles?[key] = nil
        for (slot, ref) in state.originalFiles where ref.key == key { state.originalFiles[slot] = nil }
        state.variantPreviewsByKey?[key] = nil
        for (id, upload) in uploads where upload.key == key { uploads[id] = nil }
        saveUploads()
        claims[key] = nil
        try? FileManager.default.removeItem(at: cachedOriginalURL(key, "x").deletingLastPathComponent())
    }

    // MARK: Originals

    public func originalState(named fileName: String, of item: LibraryPhotoItem) async -> OriginalState {
        let slot = Self.slot(item.key, fileName)
        guard let ref = state.originalFiles[slot] else { return .absent }
        let downloaded = FileManager.default.fileExists(atPath: cachedOriginalURL(item.key, fileName).path)
        return OriginalState(exists: true, size: ref.size, isDownloaded: downloaded, isStored: true)
    }

    /// The downloaded copy, if this device has one; nil means `downloadOriginal` first.
    public func originalURL(named fileName: String, of item: LibraryPhotoItem) async -> URL? {
        let url = cachedOriginalURL(item.key, fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Downloads an original into the cache, in ranged requests, reporting progress (0…1). A
    /// download cut short continues from what arrived.
    /// `asked`: the owner is waiting for it (open, edit, export), so it comes over cellular too;
    /// otherwise (making a missing preview) it follows the cellular setting.
    public func downloadOriginal(named fileName: String, of item: LibraryPhotoItem, asked: Bool = true,
                                 progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        // Asked twice at once (the viewer and an export, say): one download, both wait for it.
        let slot = Self.slot(item.key, fileName)
        if let running = downloads[slot] { return try await running.value }
        let task = Task { try await self.fetchOriginal(named: fileName, of: item, asked: asked, progress: progress) }
        downloads[slot] = task
        defer { downloads[slot] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func fetchOriginal(named fileName: String, of item: LibraryPhotoItem, asked: Bool,
                               progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let destination = cachedOriginalURL(item.key, fileName)
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { return destination }
        try await ensureFolders()
        var ref = state.originalFiles[Self.slot(item.key, fileName)]
        if ref == nil, let file = try await findOriginal(key: item.key, fileName: fileName) {
            ref = OriginalRef(id: file.id, key: item.key, fileName: fileName, size: file.size ?? 0)
            state.originalFiles[Self.slot(item.key, fileName)] = ref
        }
        guard let ref else { throw DriveError.notFound }
        let partial = destination.appendingPathExtension("part")
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: partial.path) { fm.createFile(atPath: partial.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        var offset = Int64(try handle.seekToEnd())
        if offset > ref.size {
            try handle.truncate(atOffset: 0)
            offset = 0
        }
        progress(ref.size > 0 ? Double(offset) / Double(ref.size) : 0)
        while offset < ref.size {
            try Task.checkCancellation()
            let end = min(offset + Int64(options.downloadChunkSize), ref.size)
            let data = try await client.download(ref.id, range: offset..<end, bulkOnCellular: asked || cellular())
            guard !data.isEmpty else { throw DriveError.malformed("empty download range") }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            progress(Double(offset) / Double(ref.size))
        }
        try handle.close()
        try fm.moveItem(at: partial, to: destination)
        return destination
    }

    private func findOriginal(key: String, fileName: String) async throws -> DriveFile? {
        try await client.list(DriveQuery().inParent(state.originals!).property("key", key).named(fileName).notTrashed())
            .min { $0.id < $1.id }
    }

    /// Queues the original for upload and returns; it goes up in the foreground, one at a
    /// time, and `originalState` says stored once Google has all of it. An original already
    /// in `Originals/` with the same size (the frame kept on another device) isn't sent again.
    public func putOriginal(_ file: URL, named fileName: String, of item: LibraryPhotoItem) async throws {
        let slot = Self.slot(item.key, fileName)
        guard let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value else {
            throw DriveError.sourceMissing
        }
        // An original is never replaced (`LibraryStore.putOriginal`).
        if let ref = state.originalFiles[slot] {
            if ref.size != size { Self.log.error("\(fileName, privacy: .public) is already in Drive at another size: left as it is") }
            return
        }
        if var pending = uploads[slot] {
            pending.sourcePath = Self.storedPath(file)
            uploads[slot] = pending
        } else {
            try await ensureFolders()
            if let existing = try await findOriginal(key: item.key, fileName: fileName) {
                state.originalFiles[slot] = OriginalRef(id: existing.id, key: item.key, fileName: fileName,
                                                        size: existing.size ?? size)
                return
            }
            uploads[slot] = PendingUpload(id: slot, key: item.key, fileName: fileName, size: size,
                                          sourcePath: Self.storedPath(file), sessionURI: nil, confirmed: 0, started: Date())
        }
        saveUploads()
        startPump()
    }

    /// Uploads not finished yet, oldest first, with what Google has confirmed of each.
    public func pendingUploads() -> [PendingUpload] {
        uploads.values.sorted { ($0.started, $0.id) < ($1.started, $1.id) }
    }

    /// Waits until the foreground uploads have finished or stopped on an error.
    public func waitForUploads() async {
        while let pump { await pump.value }
    }

    /// Stops foreground uploads (the app is leaving the foreground), asks Google how much of
    /// each arrived, and returns them, for `backgroundTransfer(for:)` to hand over.
    @discardableResult
    public func suspendUploads() async -> [PendingUpload] {
        uploadsPaused = true
        pump?.cancel()
        await waitForUploads()
        for id in uploads.keys.sorted() {
            guard let pending = uploads[id], let session = pending.sessionURI,
                  let status = try? await client.uploadStatus(session, size: pending.size) else { continue }
            await take(status, for: id)
        }
        saveUploads()
        return pendingUploads()
    }

    /// Stops foreground uploads without asking Google anything (Lightsmith launched in the
    /// background, where iOS's transfers carry them, or signing out).
    public func pauseUploads() {
        uploadsPaused = true
        pump?.cancel()
    }

    /// Foreground uploads again (back in the foreground, or a background transfer finished):
    /// each asks Google what arrived and sends the rest.
    public func resumeUploads() {
        uploadsPaused = false
        startPump()
    }

    /// For handing an upload to a background `URLSession`: a request sending the rest of the
    /// file from what Google has, and a file holding just those bytes (background uploads must
    /// come from a file). Nil when Google turns out to have it all already. When the transfer
    /// ends, call `resumeUploads()`: it asks Google and finishes or continues.
    public func backgroundTransfer(for id: String) async throws -> (request: URLRequest, body: URL)? {
        // Only while the store's own uploads are stopped: both at once would send the same bytes.
        guard uploadsPaused, var pending = uploads[id] else { return nil }
        if pending.sessionURI == nil {
            try await ensureFolders()
            pending.sessionURI = try await client.startUpload(pending.fileName, parent: state.originals!,
                                                              appProperties: ["key": pending.key], size: pending.size)
            pending.confirmed = 0
            uploads[id] = pending
            saveUploads()
        } else {
            await take(try await client.uploadStatus(pending.sessionURI!, size: pending.size), for: id)
            guard let updated = uploads[id] else { return nil }
            pending = updated
            guard pending.sessionURI != nil else { return try await backgroundTransfer(for: id) }
        }
        guard uploadsPaused else { return nil }
        let body = Self.backgroundBodyURL(for: id, in: cacheDirectory)
        try FileManager.default.createDirectory(at: body.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.copyTail(of: pending.source, from: pending.confirmed, to: body)
        return (client.uploadRequest(pending.sessionURI!, offset: pending.confirmed, size: pending.size, cellular: cellular()), body)
    }

    /// The file a background transfer of upload `id` sends from (`Uploads/` in the cache).
    public static func backgroundBodyURL(for id: String, in cacheDirectory: URL) -> URL {
        cacheDirectory.appendingPathComponent("Uploads").appendingPathComponent("\(LibraryCoding.digest(id)).part")
    }

    /// Copies `source` from `offset` to the end into `destination`, a few MB at a time.
    static func copyTail(of source: URL, from offset: Int64, to destination: URL) throws {
        let fm = FileManager.default
        let partial = destination.appendingPathExtension("writing")
        try? fm.removeItem(at: partial)
        fm.createFile(atPath: partial.path, contents: nil)
        do {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: partial)
            defer { try? output.close() }
            try input.seek(toOffset: UInt64(offset))
            while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            try output.close()
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: partial, to: destination)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
    }

    private func startPump() {
        guard pump == nil, !uploadsPaused, !uploads.isEmpty else { return }
        pump = Task { await self.runUploads() }
    }

    private func runUploads() async {
        var tried = Set<String>()
        while !uploadsPaused, !Task.isCancelled,
              let next = pendingUploads().first(where: { !tried.contains($0.id) }) {
            tried.insert(next.id)
            do {
                try await upload(next.id)
                lastUploadError = nil
            } catch is CancellationError {
                break
            } catch let error as URLError where error.code == .cancelled {
                break
            } catch DriveError.waitingForWiFi {
                // The same for every upload: they all wait.
                lastUploadError = DriveError.waitingForWiFi
                break
            } catch {
                lastUploadError = error
                Self.log.error("Upload of \(next.id, privacy: .public) stopped: \(Self.describe(error), privacy: .public)")
            }
        }
        pump = nil
    }

    /// Takes what Google said about an upload: the confirmed offset, the finished file, or an
    /// expired session.
    private func take(_ status: DriveUploadStatus, for id: String) async {
        guard var pending = uploads[id] else { return }
        switch status {
        case .incomplete(let confirmed):
            pending.confirmed = confirmed
            uploads[id] = pending
        case .complete(let file):
            finish(pending, file: file)
        case .expired:
            pending.sessionURI = nil
            pending.confirmed = 0
            uploads[id] = pending
        }
        saveUploads()
    }

    private func finish(_ pending: PendingUpload, file: DriveFile) {
        uploads[pending.id] = nil
        saveUploads()
        state.originalFiles[pending.id] = OriginalRef(id: file.id, key: pending.key, fileName: pending.fileName,
                                                      size: file.size ?? pending.size)
        // Keep a copy here, as if downloaded (a clone on APFS, so no extra space).
        let cached = cachedOriginalURL(pending.key, pending.fileName)
        let fm = FileManager.default
        if !fm.fileExists(atPath: cached.path) {
            try? fm.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: pending.source, to: cached)
        }
    }

    /// Sends one original: asks Google what it has when resuming, then the rest in chunks,
    /// saving the confirmed offset after each.
    private func upload(_ id: String) async throws {
        guard let first = uploads[id] else { return }
        guard FileManager.default.fileExists(atPath: first.source.path) else {
            // Staged copy gone (the photo was deleted, or kept from another device).
            uploads[id] = nil
            saveUploads()
            throw DriveError.sourceMissing
        }
        try await ensureFolders()
        var askFirst = first.sessionURI != nil
        var failures = 0
        while true {
            try Task.checkCancellation()
            guard let pending = uploads[id] else { return }   // removed meanwhile
            guard let session = pending.sessionURI else {
                var started = pending
                started.sessionURI = try await client.startUpload(pending.fileName, parent: state.originals!,
                                                                  appProperties: ["key": pending.key], size: pending.size)
                started.confirmed = 0
                uploads[id] = started
                saveUploads()
                askFirst = false
                continue
            }
            let status: DriveUploadStatus
            do {
                if askFirst || pending.confirmed >= pending.size {
                    status = try await client.uploadStatus(session, size: pending.size)
                } else {
                    let count = Int(min(Int64(options.uploadChunkSize), pending.size - pending.confirmed))
                    let chunk = try Self.read(pending.source, offset: pending.confirmed, count: count)
                    status = try await client.uploadChunk(session, data: chunk, offset: pending.confirmed, size: pending.size,
                                                          cellular: cellular())
                }
            } catch let error where Self.isOffline(error) {
                failures += 1
                guard failures < client.retry.maxAttempts else { throw error }
                try await client.retry.sleep(client.retry.delay(after: failures))
                askFirst = true
                continue
            }
            let asked = askFirst
            askFirst = false
            if case .incomplete(let confirmed) = status {
                if confirmed > pending.confirmed {
                    failures = 0
                } else if !asked {
                    // A chunk went and Google has no more than before.
                    failures += 1
                    guard failures < client.retry.maxAttempts else {
                        throw DriveError.http(status: 308, reason: "noProgress", message: "upload made no progress")
                    }
                    askFirst = true
                }
            }
            if case .complete(let file) = status, uploads[id] == nil {
                // Deleted while the last chunk was on its way.
                try? await client.trash(file.id)
                return
            }
            await take(status, for: id)
            if uploads[id] == nil { return }
        }
    }

    static func read(_ url: URL, offset: Int64, count: Int) throws -> Data {
        guard let handle = FileHandle(forReadingAtPath: url.path) else { throw DriveError.sourceMissing }
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: count) ?? Data()
    }

    // MARK: For tests and the app

    /// The page token this device has synced to (nil before the first sync).
    public var pageToken: String? { state.pageToken }

    /// Storage used and the limit, for "store is full" handling.
    public func storageQuota() async throws -> (used: Int64, limit: Int64?) {
        try await client.storageQuota()
    }
}
