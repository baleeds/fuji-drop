import CoreImage
import Foundation
import os
import Synchronization

/// One variant of one photo.
public struct VariantRef: Hashable, Sendable {
    public var key: String
    public var id: UUID

    public init(key: String, id: UUID) {
        self.key = key
        self.id = id
    }
}

/// Where a photo's original is, as the viewer's info line shows it (plan: "Original status").
/// The Library-wide "store unavailable" state is `LibraryError.folderUnavailable` from
/// `reconcile()`.
public enum OriginalStatus: String, Sendable, Equatable {
    /// On this device: everything works.
    case onDevice
    /// In the store's cloud, not downloaded: editing and full-size export download it first.
    case inCloud
    /// Kept here, but the store doesn't have it yet; the staged copy is used meanwhile.
    case waitingToUpload
    /// The record synced before the original, which is still on its way from another device.
    case notArrivedYet
    /// Gone or renamed: view, preview-size export, Find original…. (The editor works on the
    /// original only, so editing waits for Find original.)
    case missing

    /// The original can be had (here, or downloaded first), so edit and full-size export work.
    public var isAvailable: Bool { self != .missing && self != .notArrivedYet }
}

/// What `keep` stores for a new photo.
public struct KeepRequest: Sendable {
    /// `Shot.key`: camera, name and size; the camera part is as each device named it, so devices match on `Shot.fileIdentity` (`CullingModel.keptElsewhereKey`).
    public var key: String
    /// DSCF1234 / DSCF2729-merged; the files are named after it.
    public var name: String
    public var captureDate: Date?
    public var moment: String?
    /// The file to keep (RAF, DNG, merged DNG or JPEG). Copied, not moved.
    public var original: URL
    public var kind: Original.Kind
    /// With DNG saves, the RAF kept beside it.
    public var keptRAF: URL?
    /// The first variant's recipe (Auto) and name.
    public var settings: EditSettings
    public var variantName: String
    /// The main variant's shared preview (`preview.heic`), if already rendered.
    public var preview: Data?

    public init(key: String, name: String, captureDate: Date?, moment: String? = nil, original: URL,
                kind: Original.Kind, keptRAF: URL? = nil, settings: EditSettings, variantName: String,
                preview: Data? = nil) {
        self.key = key
        self.name = name
        self.captureDate = captureDate
        self.moment = moment
        self.original = original
        self.kind = kind
        self.keptRAF = keptRAF
        self.settings = settings
        self.variantName = variantName
        self.preview = preview
    }
}

/// What one `reconcile()` found and did.
public struct ReconcileReport: Sendable {
    /// Places the store looked at (`.keepers` folders, for a folder) and records it read.
    public var folders = 0
    public var filesRead = 0
    public var added: [String] = []
    public var updated: [String] = []
    public var removed: [String] = []
    /// Variants that changed elsewhere (their local previews are due again).
    public var changedVariants: [VariantRef] = []
    /// Photos whose shared preview changed.
    public var previewsChanged: [String] = []
    /// Conflicts the store settled (a folder's conflict copies and versions).
    public var conflictsResolved = 0
    /// Second copies of originals ("DSCF1234 (1).RAF") removed.
    public var duplicateOriginalsRemoved = 0
    /// Presets added, changed or deleted on another device.
    public var changedPresets: [UUID] = []
    /// Refined stocks added, renamed, moved to a new version or deleted on another device.
    public var changedRefinedStocks: [UUID] = []
    /// Refined stock versions that arrived (their photos' previews are due again).
    public var arrivedStockVersions: [String] = []
    /// Shuffle's days written on another device (`ShuffleDay.day`).
    public var changedShuffleDays: [String] = []
    /// Index rows another device's files changed here (`IndexMonthFile`).
    public var indexRowsRead = 0
    public var duration: TimeInterval = 0
}

/// Renders a variant's preview (~1920 px HEIC). The app supplies it, since the edit render
/// lives with the editor; the library only tracks which previews are due.
public protocol LibraryPreviewRendering: Sendable {
    /// `original` is nil when it isn't on this device; render from the base preview then.
    /// `masks`: the photo's saved masks when the recipe uses them (`LightsmithLibrary.masks(for:of:original:)`).
    func preview(of variant: Variant, item: LibraryPhotoItem, original: URL?, masks: EditMasks?) async throws -> Data
}

/// The library on this device (docs/LIBRARY-FORMAT-PLAN.md, "Sync engine"): a catalog that
/// caches the store, the outbox of writes not yet in it, and reconcile, which brings in what
/// other devices wrote.
///
/// The store is the truth. Every change lands in the catalog and the outbox first, then goes
/// to the store; offline, signed out or full, the outbox drains later (`flushOutbox`). A write
/// reads the store's copy first and settles the two with `LibraryMerge`, so it never undoes a
/// newer change from another device. `reconcile()` asks the store what changed and settles
/// it the same way: the newest `Stamp` wins per variant, and export histories are merged.
///
/// Local layout (`catalogDirectory`, normally `Application Support/Library/`):
/// `Library.sqlite` (the catalog: copies of the records, presets included, with the mirror and
/// index; excluded from backup), `Outbox/`, `Staging/` (excluded from backup), `Previews/`, and
/// `Sync/` for the store's own state.
public actor LightsmithLibrary {
    public nonisolated let store: LibraryStore
    public nonisolated let device: DeviceID
    public nonisolated let catalogDirectory: URL
    /// Two sizes of preview, on a device that can't hold every photo's full one (the phone);
    /// nil keeps the full preview of every photo (the Mac).
    /// Which full previews this device keeps (`PreviewTiers`).
    public nonisolated let tiers: PreviewTiers
    /// The database on this device (`LibraryDatabase`): the mirror the Library screens list
    /// from, kept up to date by `updateMirror`.
    public nonisolated let database: LibraryDatabase

    /// How long a record's original may take to arrive from another device before it counts
    /// as missing.
    public var arrivalGrace: TimeInterval = 14 * 24 * 3600
    /// How long a staged original is kept when the store never says it has it.
    public var stagingLimit: TimeInterval = 7 * 24 * 3600

    /// Variants whose local preview needs rendering: changed here, or arrived from elsewhere.
    public private(set) var previewsDue: Set<VariantRef> = []
    /// Photos whose shared preview this device should write: only the device that changed
    /// the main variant writes it.
    public private(set) var sharedPreviewsDue: Set<String> = []
    /// Editors open, counted (`holdPreviewRenders`). Locked, so an editor takes and releases
    /// its hold as it opens and closes, in that order.
    private nonisolated let holds = Mutex(0)
    /// The last error writing to the store (the outbox keeps the write).
    public private(set) var lastWriteError: Error?

    /// Internal for `Shuffle.swift`.
    let now: @Sendable () -> Date
    private let staging: LibraryStaging
    private let encoder = LibraryCoding.encoder()
    private let decoder = LibraryCoding.decoder()

    /// Internal for the mirror (`LibraryMirror.swift`); nothing else outside this file uses it.
    var entries = EntryTable(database: nil)
    /// The library's presets, deleted ones included (their markers), with their bytes as in
    /// the store.
    private var presetRecords: [UUID: (preset: Preset, data: Data)] = [:]
    /// Refined stocks' names (deleted ones' markers included) and their versions, with their
    /// bytes as in the store; registered with `RefinedStocks.shared` for the renderer.
    private var refinedStockRecords: [UUID: (stock: RefinedStock, data: Data)] = [:]
    private var stockVersionRecords: [String: (version: StockVersion, data: Data)] = [:]
    /// Shuffle's days (`ShuffleDay`), by day, with their bytes as in the store. Internal for
    /// `Shuffle.swift`.
    var shuffleDays: [String: (day: ShuffleDay, data: Data)] = [:]
    /// The catalog was read at open. False until the first reconcile has had the store forget
    /// what it read (`LibraryStore.forgetReads`), so nothing the catalog lost stays missing.
    private var catalogRead: Bool
    /// False until the first reconcile has had the store forget which library-wide records it
    /// read (`LibraryStore.forgetSharedReads`), when the database was made anew.
    private var indexFilesRead: Bool
    /// The catalog's lists as last saved (or read), so a save rewrites only those that changed.
    private var savedLists: [LibraryDatabase.CatalogList: LibraryDatabase.CatalogListRows] = [:]
    /// The catalog wasn't read from the database (none there, unreadable, or `catalog.plist`
    /// not yet taken in): the next save writes it whole, replacing whatever rows are there
    /// (never just what changed, which would mark a partial catalog stored or keep photos
    /// gone since), then removes `catalog.plist`.
    private var rewriteCatalog: Bool
    private var outbox: [String: OutboxEntry] = [:]
    private var nextSequence = 1
    private var flushing = false
    private var keeping: Set<String> = []
    /// Photos whose camera details are being read (`recordCamera`), so they're read once.
    private var readingCamera: Set<String> = []
    /// Keeps of a key waiting for the one under way.
    private var keepWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// What the reconcile under way has found (`reconcile()` returns it).
    private var tally = ReconcileReport()

    static let log = Logger(subsystem: "LightsmithKit", category: "Library")

    /// The store's own state goes in `catalogDirectory/Sync`.
    public static func syncDirectory(in catalogDirectory: URL) -> URL {
        catalogDirectory.appendingPathComponent("Sync")
    }

    /// Opens the catalog in `catalogDirectory` (made if needed) for `store`. Reads only the
    /// local catalog; call `reconcile()` to bring in the store.
    public init(store: LibraryStore, catalogDirectory: URL, device: DeviceID, tiers: PreviewTiers = PreviewTiers(),
                now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.store = store
        self.catalogDirectory = catalogDirectory
        self.tiers = tiers
        self.device = device
        self.now = now
        let fm = FileManager.default
        try fm.createDirectory(at: catalogDirectory.appendingPathComponent("Outbox"), withIntermediateDirectories: true)
        staging = LibraryStaging(directory: catalogDirectory.appendingPathComponent("Staging"))
        let database = try LibraryDatabase(url: catalogDirectory.appendingPathComponent("Library.sqlite"), device: device.id.uuidString)
        self.database = database
        let plist = catalogDirectory.appendingPathComponent("catalog.plist")
        let loading = Date()
        let catalog = Self.loadCatalog(from: database, plist: plist)
        LaunchTimeline.mark("catalog read: \(catalog.keys.count) photos")
        catalogRead = catalog.read
        Self.log.notice("Catalog read: \(catalog.keys.count, privacy: .public) photos \(catalog.plistEntries != nil ? "from catalog.plist" : catalog.fromDatabase ? "from the database" : "(none: a full sync follows)", privacy: .public) in \(Date().timeIntervalSince(loading), format: .fixed(precision: 2), privacy: .public) s")
        // A new database has none of the other devices' index files: the store reports the
        // library-wide records again.
        indexFilesRead = !database.isNew
        sharedPreviewsDue = catalog.sharedPreviewsDue
        presetRecords = catalog.presets
        refinedStockRecords = catalog.refinedStocks
        stockVersionRecords = catalog.stockVersions
        shuffleDays = catalog.shuffleDays
        let lists = Self.catalogLists(presets: presetRecords, refinedStocks: refinedStockRecords, stockVersions: stockVersionRecords,
                                      shuffleDays: shuffleDays, sharedPreviewsDue: sharedPreviewsDue, mirrorDue: catalog.mirrorDue)
        savedLists = lists
        rewriteCatalog = !catalog.fromDatabase
        // The catalog from before it moved into the database (`catalog.plist`): held until the
        // first save writes it whole (`rewriteCatalog`), then the file goes.
        entries = EntryTable(database: database, keys: catalog.keys, pinned: catalog.plistEntries ?? [:], due: catalog.mirrorDue)
        let pending = Self.loadOutbox(catalogDirectory.appendingPathComponent("Outbox"))
        outbox = pending
        nextSequence = (pending.values.map(\.sequence).max() ?? 0) + 1
        // Deleted, but the catalog was saved before: it stays deleted (unless kept again since).
        for entry in pending.values {
            guard case .remove = entry.operation,
                  !pending.values.contains(where: { $0.key == entry.key && $0.sequence > entry.sequence }) else { continue }
            entries[entry.key] = nil
            sharedPreviewsDue.remove(entry.key)
        }
    }

    /// A library in a Local folder, with the folder store's index in `Sync/`.
    public init(folder: LibraryFolder, catalogDirectory: URL, device: DeviceID,
                now: @escaping @Sendable () -> Date = { Date() }) throws {
        try self.init(store: FolderStore(folder: folder, stateDirectory: Self.syncDirectory(in: catalogDirectory)),
                      catalogDirectory: catalogDirectory, device: device, now: now)
    }

    // MARK: Reading

    /// Every kept key: "kept anywhere counts" for culling.
    public var keys: Set<String> { entries.keys }

    public var count: Int { entries.count }

    /// Photos by capture date; none if the catalog can't be read.
    public var items: [LibraryPhotoItem] {
        scan { try entries.items() }?.values.sorted { ($0.captureDate ?? .distantPast, $0.key) < ($1.captureDate ?? .distantPast, $1.key) } ?? []
    }

    /// A scan of the catalog (`EntryTable.photos(_:)`, `items(_:)`), or nil (logged) if the
    /// database can't be read: the scan does nothing this time.
    func scan<T>(_ read: () throws -> T) -> T? {
        do {
            return try read()
        } catch {
            Self.log.error("Catalog unreadable: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// The photos `scan` asks for; none if the database can't be read.
    private func scanned(_ scan: CatalogScan) -> [LibraryDatabase.CatalogPhoto] {
        self.scan { try entries.photos(scan) }.map { Array($0.values) } ?? []
    }

    public func item(_ key: String) -> LibraryPhotoItem? { entries[key]?.item }

    /// The photo's variants in the order they were made; tombstones only if asked.
    public func variants(of key: String, includingDeleted: Bool = false) -> [Variant] {
        guard let entry = entries[key] else { return [] }
        return entry.sortedVariants(includingDeleted: includingDeleted)
    }

    public func variant(_ id: UUID, of key: String) -> Variant? { entries[key]?.variants[id] }

    /// The main variant, or the first live one if the main was deleted elsewhere or hasn't
    /// arrived yet.
    public func mainVariant(of key: String) -> Variant? {
        entries[key]?.liveMain
    }

    /// None, ✓ or ● for the variant's status dot.
    public func exportState(of key: String, variant id: UUID) -> ExportState {
        entries[key]?.variants[id]?.exportState ?? .never
    }

    /// Writes not yet in the store.
    public var pendingWriteCount: Int { outbox.count }

    /// Originals kept here that the store hasn't confirmed ("3 originals waiting to upload").
    public var originalsWaitingToUpload: Int {
        staging.fileCount()
    }

    /// The original to read: the staged copy while it's uploading, else the store's.
    public func originalURL(of key: String) async -> URL? { await originalLocation(of: key)?.url }

    /// `originalURL`, and whether it's the staged copy (removed once its upload is done).
    public func originalLocation(of key: String) async -> (url: URL, staged: Bool)? {
        guard let entry = entries[key] else { return nil }
        let name = entry.item.original.fileName
        if staging.has(key: key, fileName: name) { return (staging.url(key: key, fileName: name), true) }
        return await store.originalURL(named: name, of: entry.item).map { ($0, false) }
    }

    public func originalStatus(of key: String) async -> OriginalStatus {
        guard let entry = entries[key] else { return .missing }
        return await originalStatus(of: entry.item, seen: entry.originalSeen, firstSeen: entry.firstSeen)
    }

    /// `originalStatus(of:)` for a photo whose record and bookkeeping are read already (a scan).
    func originalStatus(of item: LibraryPhotoItem, seen: Bool, firstSeen: Date) async -> OriginalStatus {
        let key = item.key, name = item.original.fileName
        let state = await store.originalState(named: name, of: item)
        if staging.has(key: key, fileName: name), !(state.exists && state.isStored) { return .waitingToUpload }
        if state.exists {
            if !seen, entries[key]?.originalSeen == false { entries.untracked(key) { $0.originalSeen = true } }
            return state.isDownloaded ? .onDevice : .inCloud
        }
        // Never seen here and the record is recent: still coming from the device that kept it.
        if !seen, now().timeIntervalSince(firstSeen) < arrivalGrace { return .notArrivedYet }
        return .missing
    }

    // MARK: Keeping

    /// Keeps a frame: stages the original, then writes it and its records to the store.
    /// Idempotent by key: a key already in the catalog, or already in the store (kept on
    /// another device), is adopted as it is, with no new variant.
    @discardableResult
    public func keep(_ request: KeepRequest) async throws -> LibraryPhotoItem {
        while keeping.contains(request.key) {
            await withCheckedContinuation { keepWaiters[request.key, default: []].append($0) }
        }
        if let existing = entries[request.key] { return existing.item }
        keeping.insert(request.key)
        defer {
            keeping.remove(request.key)
            keepWaiters.removeValue(forKey: request.key)?.forEach { $0.resume() }
        }

        let stamp = Stamp(date: now(), device: device)
        let ext = request.original.pathExtension
        // Deleted here and the store doesn't know yet: the store's copy is about to go, so
        // keep it afresh under the same name. The remove goes first; writing after it brings
        // the photo back.
        let doomed = pendingRemove(request.key).flatMap { try? decoder.decode(LibraryPhotoItem.self, from: $0) }
        let claim: StoreClaim
        if let doomed {
            claim = .new(name: doomed.name)
        } else {
            claim = try await store.claim(key: request.key, name: request.name,
                                          date: request.captureDate ?? stamp.date, fileExtension: ext)
        }
        let name: String
        switch claim {
        case .existing(let stored):
            // Kept on another device and synced: adopt it.
            ingest(stored)
            guard let adopted = entries[request.key] else { throw LibraryError.unreadableRecord(request.key) }
            return adopted.item
        case .new(let free):
            name = free
        }

        let originalName = ext.isEmpty ? name : "\(name).\(ext)"
        var rawName = request.keptRAF.map { "\(name).\($0.pathExtension)" }
        if rawName == originalName { rawName = "\(name)-raw.\(request.keptRAF!.pathExtension)" }
        let size = ((try? FileManager.default.attributesOfItem(atPath: request.original.path))?[.size] as? NSNumber)?.int64Value ?? 0

        // Staged first, so the frame is safe on this device whatever the store does.
        try staging.stage(request.original, key: request.key, as: originalName)
        if let raf = request.keptRAF, let rawName { try staging.stage(raf, key: request.key, as: rawName) }

        let variant = Variant(name: request.variantName, settings: request.settings, modified: stamp)
        // Camera details from the RAF (a merge's kept RAF), for Info without the original. Read
        // off the actor (`keeping` holds this key meanwhile).
        let cameraSource = request.keptRAF ?? request.original
        let camera = await Background.decode { CameraInfo.read(from: cameraSource) }
        let item = LibraryPhotoItem(key: request.key, name: name, captureDate: request.captureDate, moment: request.moment,
                              original: Original(fileName: originalName, kind: request.kind, size: size, keptRAF: rawName),
                              mainVariant: variant.id, modified: stamp, camera: camera)
        let itemData = try encoder.encode(item)
        staging.remember(itemData, key: request.key)
        entries[request.key] = Entry(item: item, itemData: itemData, variants: [:], variantData: [:],
                                     previewTag: nil, originalSeen: true, firstSeen: now())

        // Originals before records, so another device rarely sees a record without its file.
        enqueue(request.key, .putOriginal(fileName: originalName))
        if let rawName { enqueue(request.key, .putOriginal(fileName: rawName)) }
        try storeVariant(variant, key: request.key)
        try storeItem(item)
        if let preview = request.preview {
            enqueue(request.key, .putPreview(preview))
            sharedPreviewsDue.remove(request.key)
        }
        await flushOutbox()
        return entries[request.key]?.item ?? item
    }

    /// Camera details for a photo kept before they were recorded, read from its original (a
    /// merge's kept RAF if it's staged) now that it's on this device. Called wherever the
    /// original becomes local. Not an edit: the stamp stays, and other copies take the
    /// details on merging (`LibraryPhotoItem.filled`). Returns the photo's camera details,
    /// recorded now or before; nil if there are none to read.
    @discardableResult
    public func recordCamera(of key: String, from original: URL) async -> CameraInfo? {
        guard let item = entries[key]?.item else { return nil }
        if let camera = item.camera { return camera }
        guard !item.isReadOnly, !readingCamera.contains(key) else { return nil }
        let source = item.original.keptRAF.flatMap { name in
            staging.has(key: key, fileName: name) ? staging.url(key: key, fileName: name) : nil
        } ?? original
        readingCamera.insert(key)
        defer { readingCamera.remove(key) }
        guard let camera = await Background.decode({ CameraInfo.read(from: source) }),
              var current = entries[key]?.item, current.camera == nil else { return entries[key]?.item.camera }
        current.camera = camera
        try? storeItem(current)
        await flushOutbox()
        return camera
    }

    /// Find original: `file` is the photo's original, found again (renamed, or gone from the
    /// store). Checked by size, then staged and sent to the store as a new keep's would be.
    public func relinkOriginal(of key: String, from file: URL) async throws {
        guard let entry = entries[key] else { throw LibraryError.unknownItem(key) }
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value
        guard size == entry.item.original.size else { throw LibraryError.notTheSameFile }
        let name = entry.item.original.fileName
        try staging.stage(file, key: key, as: name)
        staging.remember(entry.itemData, key: key)
        entries[key]?.originalSeen = true
        enqueue(key, .putOriginal(fileName: name))
        await flushOutbox()
        await recordCamera(of: key, from: staging.url(key: key, fileName: name))
    }

    /// Removes the photo from the store (records, preview and originals), so it's gone on
    /// every device, and its local previews. Exports already made aren't touched.
    public func deletePhoto(_ key: String) async throws {
        guard let entry = entries[key] else { throw LibraryError.unknownItem(key) }
        // Pending writes for it would bring it back.
        for slot in outbox.keys where slot.hasPrefix("\(key)/") { dropOutbox(slot) }
        enqueue(key, .remove(itemData: entry.itemData))
        staging.remove(key: key)
        removePreviews(of: key)
        try? FileManager.default.removeItem(at: measurementFolder(key))
        entries[key] = nil
        previewsDue = previewsDue.filter { $0.key != key }
        sharedPreviewsDue.remove(key)
        await flushOutbox()
    }

    // MARK: Variants

    /// A new variant (Duplicate as variant). `flush` as in `updateVariant`.
    @discardableResult
    public func createVariant(of key: String, name: String, settings: EditSettings,
                              auto: EditSettings? = nil, flush: Bool = true) async throws -> Variant {
        guard entries[key] != nil else { throw LibraryError.unknownItem(key) }
        let variant = Variant(name: name, settings: settings, auto: auto, modified: Stamp(date: now(), device: device))
        try storeVariant(variant, key: key)
        if flush { await flushOutbox() }
        return variant
    }

    /// Duplicate as variant: a new variant with `id`'s recipe, named `name` or, by default,
    /// after its look (`defaultVariantName`). Its preview starts as a copy of `id`'s.
    @discardableResult
    public func duplicateVariant(_ id: UUID, of key: String, name: String? = nil) async throws -> Variant {
        guard let source = entries[key]?.variants[id], !source.deleted else { throw LibraryError.unknownVariant(id) }
        guard !source.isReadOnly else { throw LibraryError.readOnly }
        let copy = try await createVariant(of: key, name: name ?? defaultVariantName(for: source.settings, of: key),
                                           settings: source.settings, auto: source.auto)
        let from = VariantRef(key: key, id: id), to = VariantRef(key: key, id: copy.id)
        for (a, b) in [(previewURL(for: from), previewURL(for: to)), (fullPreviewURL(for: from), fullPreviewURL(for: to))]
        where FileManager.default.fileExists(atPath: a.path) {
            try? FileManager.default.copyItem(at: a, to: b)
        }
        // The mirror may have taken the new variant while the outbox flushed, before its preview.
        entries.touch(key)
        return copy
    }

    /// A new variant's name: its look ("Classic Chrome", a custom look's name), else
    /// "Edit 2", "Edit 3"…; never one a live variant of the photo already has.
    public func defaultVariantName(for settings: EditSettings, of key: String) -> String {
        let taken = Set(variants(of: key).map(\.name))
        let look = settings.stock == StockLibrary.standardID && settings.look == nil ? nil : StockChoice(settings).name
        if let look {
            if !taken.contains(look) { return look }
            var n = 2
            while taken.contains("\(look) \(n)") { n += 1 }
            return "\(look) \(n)"
        }
        var n = max(2, variants(of: key).count + 1)
        while taken.contains("Edit \(n)") { n += 1 }
        return "Edit \(n)"
    }

    /// Changes a variant's recipe, Auto baseline, Auto miss mark (`AutoMiss`) or name (autosave).
    /// nil leaves each as it is; `auto: .some(nil)` clears the baseline, `autoMiss: .some(nil)`
    /// the mark. Nothing is written if nothing changed.
    /// `flush` false: written here and queued for the store, but not waited for (call
    /// `flushOutbox` later), so a caller showing the change doesn't wait on the network.
    @discardableResult
    public func updateVariant(_ id: UUID, of key: String, name: String? = nil, settings: EditSettings? = nil,
                              auto: EditSettings?? = nil, autoMiss: AutoMiss?? = nil, flush: Bool = true) async throws -> Variant {
        guard var variant = entries[key]?.variants[id], !variant.deleted else { throw LibraryError.unknownVariant(id) }
        guard !variant.isReadOnly else { throw LibraryError.readOnly }
        let newName = name ?? variant.name, newSettings = settings ?? variant.settings
        let newAuto = auto ?? variant.auto, newMiss = autoMiss ?? variant.autoMiss
        guard newName != variant.name || newSettings != variant.settings || newAuto != variant.auto
                || newMiss != variant.autoMiss else { return variant }
        let edited = newSettings != variant.settings
        variant.name = newName
        variant.settings = newSettings
        variant.auto = newAuto
        variant.autoMiss = newMiss
        variant.modified = newStamp(replacing: variant.modified)
        try storeVariant(variant, key: key)
        if edited { shuffleEdited(variant, of: key) }
        if flush { await flushOutbox() }
        return variant
    }

    /// Every live variant marked an Auto miss, oldest mark first.
    public func autoMisses() -> [(item: LibraryPhotoItem, variant: Variant, miss: AutoMiss)] {
        scanned(.autoMissed).compactMap { entries[$0.key] }.flatMap { entry in
            entry.variants.values.compactMap { v in
                v.deleted ? nil : v.autoMiss.map { (item: entry.item, variant: v, miss: $0) }
            }
        }
        .sorted { ($0.miss.marked, $0.item.key) < ($1.miss.marked, $1.item.key) }
    }

    /// Deletes a variant, leaving a tombstone so a sync doesn't bring it back. The last live
    /// variant can't go (delete the photo instead); deleting the main makes the first
    /// remaining one main. `flush` as in `updateVariant`.
    public func deleteVariant(_ id: UUID, of key: String, flush: Bool = true) async throws {
        guard let entry = entries[key], let variant = entry.variants[id], !variant.deleted else {
            throw LibraryError.unknownVariant(id)
        }
        let rest = variants(of: key).filter { $0.id != id }
        guard let first = rest.first else { throw LibraryError.lastVariant }
        let stamp = newStamp(replacing: variant.modified, entry.item.modified)
        // A newer app's recipe can't be written back, so its tombstone carries a blank one.
        var tombstone = variant.isReadOnly
            ? Variant(id: id, name: variant.name, settings: EditSettings(), created: variant.created, modified: stamp)
            : variant
        tombstone.deleted = true
        tombstone.modified = stamp
        try storeVariant(tombstone, key: key)
        if entry.item.mainVariant == id, !entry.item.isReadOnly {
            var item = entry.item
            item.mainVariant = first.id
            item.modified = stamp
            try storeItem(item)
            sharedPreviewsDue.insert(key)
        }
        if flush { await flushOutbox() }
    }

    /// Make main: the variant the feeds show and whose preview is the shared one.
    public func setMainVariant(_ id: UUID, of key: String) async throws {
        guard var item = entries[key]?.item else { throw LibraryError.unknownItem(key) }
        guard let variant = entries[key]?.variants[id], !variant.deleted else { throw LibraryError.unknownVariant(id) }
        guard item.mainVariant != id else { return }
        guard !item.isReadOnly else { throw LibraryError.readOnly }
        item.mainVariant = id
        item.modified = newStamp(replacing: item.modified)
        try storeItem(item)
        sharedPreviewsDue.insert(key)
        await flushOutbox()
    }

    /// Records an export of the variant as it is now (✓ until it changes, then ●).
    ///
    /// The variant's stamp isn't moved: an export isn't an edit, so it mustn't beat an edit
    /// made meanwhile on another device. Export histories are merged instead (`LibraryMerge`).
    @discardableResult
    public func recordExport(of key: String, variant id: UUID, destination: Destination,
                             preset: ExportPreset) async throws -> ExportRecord {
        guard var variant = entries[key]?.variants[id], !variant.deleted else { throw LibraryError.unknownVariant(id) }
        guard !variant.isReadOnly else { throw LibraryError.readOnly }
        let record = ExportRecord(date: now(), device: device, destination: destination, preset: preset,
                                  settingsHash: variant.settingsHash)
        variant.exports.append(record)
        variant.exports.sort(by: LibraryMerge.exportOrder)
        try storeVariant(variant, key: key)
        await flushOutbox()
        return record
    }

    // MARK: Previews

    /// The variant's small preview (`PreviewTiers.smallPixels`), which every variant has here
    /// once its preview arrived or was made: what grids and tiles show, and what tells whether
    /// a photo's preview is here. Anything bigger: `picture(of:…)`, or `fullPreview(for:)`.
    public nonisolated func previewURL(for ref: VariantRef) -> URL {
        Self.previewURL(of: ref.id, full: false, in: previewFolder(ref.key))
    }

    /// A variant's small or full preview in its photo's preview folder (`previewFolder`).
    nonisolated static func previewURL(of variant: UUID, full: Bool, in folder: URL) -> URL {
        folder.appendingPathComponent(full ? "\(variant.uuidString).heic" : "\(variant.uuidString).small.heic")
    }

    /// Where the variant's full preview (~1920 px) is kept, when it's here (`tiers`): ask
    /// `fullPreview(for:)`, which fetches it when it isn't.
    nonisolated func fullPreviewURL(for ref: VariantRef) -> URL {
        Self.previewURL(of: ref.id, full: true, in: previewFolder(ref.key))
    }

    /// This device keeps every variant's full preview (the Mac), not only those looked at lately.
    public nonisolated var keepsEveryFullPreview: Bool { tiers.fullBytes == nil }

    /// The variant's full preview: here already, or fetched from the store, made for its recipe
    /// as it is (`fetchVariantPreview`) or, for the main variant, the photo's shared preview.
    /// Nil when there's none to be had (the small one stands in).
    public func fullPreview(for ref: VariantRef) async -> URL? {
        let url = fullPreviewURL(for: ref)
        if FileManager.default.fileExists(atPath: url.path) {
            touchFullPreview(url)
            return url
        }
        guard entries[ref.key]?.variants[ref.id] != nil else { return nil }
        if await fetchVariantPreview(ref, keepFull: true), FileManager.default.fileExists(atPath: url.path) { return url }
        // The photo's shared preview, as the full one only (the small one stays), when it's the
        // main variant as it is: none rendered here since that's still to go up or be made.
        func sharedIsCurrent(_ variant: Variant?) -> Bool {
            variant != nil && entries[ref.key]?.variants[ref.id] == variant && mainVariant(of: ref.key)?.id == ref.id
                && !previewsDue.contains(ref) && !sharedPreviewsDue.contains(ref.key) && !hasPending(ref.key, .putPreview(Data()))
        }
        let variant = entries[ref.key]?.variants[ref.id]
        guard sharedIsCurrent(variant), let item = entries[ref.key]?.item,
              let data = try? await store.readPreview(of: item), sharedIsCurrent(variant),
              !FileManager.default.fileExists(atPath: url.path),
              (try? FileManager.default.createDirectory(at: previewFolder(ref.key), withIntermediateDirectories: true)) != nil,
              (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        touchFullPreview(url, size: Int64(data.count))
        entries.touch(ref.key)
        return url
    }

    /// Writes `data` (a full preview) as the variant's preview here: the small one made from
    /// it, and the full one where this device keeps it (`keepFull`: made here, or just looked
    /// at); otherwise an older full one goes, so it never outlives the small one made from a
    /// newer. Nothing is written, and false returned, if another preview of the variant began
    /// since `ticket` (`previewTicket`) or it's no longer `isCurrent` once the small one is made.
    private func writePreview(_ data: Data, for ref: VariantRef, keepFull: Bool, ticket: Int,
                              isCurrent: () -> Bool = { true }) async throws -> Bool {
        guard let small = await Background.decode({ PreviewTiers.small(from: data) }) else { throw CocoaError(.fileReadCorruptFile) }
        guard previewTickets[ref] == ticket, isCurrent() else { return false }
        try writeSmallPreview(small, for: ref)
        let full = fullPreviewURL(for: ref)
        if keepFull || keepsEveryFullPreview {
            try data.write(to: full, options: .atomic)
            touchFullPreview(full, size: Int64(data.count))
        } else {
            removeFullPreview(full)
        }
        return true
    }

    /// The last preview of each variant begun (stored, fetched): one that began earlier and
    /// finishes later never replaces it (`writePreview`).
    private var previewTickets: [VariantRef: Int] = [:]
    private var lastPreviewTicket = 0

    private func previewTicket(_ ref: VariantRef) -> Int {
        lastPreviewTicket += 1
        previewTickets[ref] = lastPreviewTicket
        return lastPreviewTicket
    }

    private func writeSmallPreview(_ small: Data, for ref: VariantRef) throws {
        try FileManager.default.createDirectory(at: previewFolder(ref.key), withIntermediateDirectories: true)
        try small.write(to: previewURL(for: ref), options: .atomic)
        entries.touch(ref.key)
    }

    /// The full previews here under `PreviewTiers.fullBytes`, by file name (a variant's id):
    /// where each is, when it was last used, and its size. Read from the folder once, then kept
    /// up to date; the files' dates keep the use across launches.
    private var fullPreviews: [String: (url: URL, used: Date, size: Int64)]?

    private func fullPreviewIndex() -> [String: (url: URL, used: Date, size: Int64)] {
        if let fullPreviews { return fullPreviews }
        var found: [String: (url: URL, used: Date, size: Int64)] = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let root = catalogDirectory.appendingPathComponent("Previews")
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) ?? .init()
        where url.pathExtension == "heic" && !url.lastPathComponent.hasSuffix(".small.heic") {
            let values = try? url.resourceValues(forKeys: Set(keys))
            found[url.lastPathComponent] = (url, values?.contentModificationDate ?? .distantPast, Int64(values?.fileSize ?? 0))
        }
        fullPreviews = found
        return found
    }

    /// A full preview was shown (`size` nil) or written: it's the last to go (`trimFullPreviews`).
    private func touchFullPreview(_ url: URL, size: Int64? = nil) {
        guard !keepsEveryFullPreview else { return }
        var index = fullPreviewIndex()
        let date = now()
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        index[url.lastPathComponent] = (url, date, size ?? index[url.lastPathComponent]?.size ?? 0)
        fullPreviews = index
        trimFullPreviews()
    }

    /// Past `PreviewTiers.fullBytes`, the least recently used full previews go.
    private func trimFullPreviews() {
        guard let cap = tiers.fullBytes else { return }
        var index = fullPreviewIndex()
        var total = index.values.reduce(0) { $0 + $1.size }
        for (name, entry) in index.sorted(by: { $0.value.used < $1.value.used }) where total > cap {
            try? FileManager.default.removeItem(at: entry.url)
            index[name] = nil
            total -= entry.size
        }
        fullPreviews = index
    }

    private func removeFullPreview(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        fullPreviews?[url.lastPathComponent] = nil
    }

    /// A photo's previews, all of them (it's gone from the library).
    private func removePreviews(of key: String) {
        let folder = previewFolder(key)
        try? FileManager.default.removeItem(at: folder)
        fullPreviews = fullPreviews?.filter { $0.value.url.deletingLastPathComponent().lastPathComponent != folder.lastPathComponent }
    }

    /// Once per library: makes the small preview of every variant that has only its full one
    /// (a library from before small previews), then keeps the full ones under
    /// `PreviewTiers.fullBytes`. Returns how many were made.
    @discardableResult
    public func makeSmallPreviews() async -> Int {
        let done = catalogDirectory.appendingPathComponent("Previews/small-made")
        guard !FileManager.default.fileExists(atPath: done.path) else { return 0 }
        guard let photos = scan({ try entries.photos() }) else { return 0 }
        var made = 0
        for (key, photo) in photos {
            for variant in photo.variants {
                let ref = VariantRef(key: key, id: variant.id)
                let full = fullPreviewURL(for: ref), small = previewURL(for: ref)
                guard !FileManager.default.fileExists(atPath: small.path),
                      FileManager.default.fileExists(atPath: full.path) else { continue }
                let data = await Background.decode { PreviewTiers.small(of: full) }
                // One stored while this decoded is newer.
                guard let data, !FileManager.default.fileExists(atPath: small.path) else { continue }
                if (try? data.write(to: small, options: .atomic)) != nil { made += 1; entries.touch(key) }
            }
        }
        trimFullPreviews()
        try? FileManager.default.createDirectory(at: done.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: done.path, contents: nil)
        return made
    }

    /// Stores a rendered preview locally and sends it as the variant's own preview, so other
    /// devices can show the variant without its original (`share` false: it came from the
    /// store, or another device has sent it). If this device owes the store the photo's
    /// shared preview and this is the main variant, sends that too.
    /// `version`: the recipe hash the picture was rendered from, when it may be older than the
    /// variant now (an edit that didn't save, a render that took a while). Its preview is only
    /// shared for that recipe, so another device never gets a picture under the wrong one.
    /// `flush` false: queued for the store but not waited for, as for `updateVariant`.
    /// `onlyIfCurrent`: nothing is stored unless the variant is still at `version`, so a picture
    /// that took a while never replaces the preview of an edit made since. True if stored.
    /// A picture made here keeps its full preview here too (where only some are kept, under
    /// their cap: `tiers`).
    @discardableResult
    public func storePreview(_ data: Data, for ref: VariantRef, share: Bool = true,
                             version: String? = nil, flush: Bool = true, onlyIfCurrent: Bool = false) async throws -> Bool {
        try await keepPreview(data, for: ref, share: share, version: version, flush: flush, onlyIfCurrent: onlyIfCurrent,
                              keepFull: true, ticket: previewTicket(ref))
    }

    /// `storePreview`, for a picture made here or (`keepFull` false: fetched, the store has its
    /// full one) not. `ticket`: taken when the picture was begun (`previewTicket`).
    private func keepPreview(_ data: Data, for ref: VariantRef, share: Bool, version: String?, flush: Bool,
                             onlyIfCurrent: Bool, keepFull: Bool, ticket: Int) async throws -> Bool {
        func isCurrent() -> Bool {
            !(onlyIfCurrent && version != nil && entries[ref.key]?.variants[ref.id]?.settingsHash != version)
        }
        guard isCurrent() else { return false }
        guard try await writePreview(data, for: ref, keepFull: keepFull, ticket: ticket, isCurrent: isCurrent) else {
            return false
        }
        previewsDue.remove(ref)
        var queued = false
        if share, let variant = entries[ref.key]?.variants[ref.id], !variant.deleted, !variant.isReadOnly,
           version == nil || version == variant.settingsHash {
            enqueue(ref.key, .putVariantPreview(variant: ref.id, version: previewVersion(variant, of: ref.key), data: data))
            queued = true
        }
        if sharedPreviewsDue.contains(ref.key), mainVariant(of: ref.key)?.id == ref.id, entries[ref.key] != nil {
            sharedPreviewsDue.remove(ref.key)
            enqueue(ref.key, .putPreview(data))
            queued = true
        }
        if queued, flush { await flushOutbox() }
        return true
    }

    /// What a variant's own preview is shared under: its recipe, and for a recipe that uses masks
    /// the photo's saved masks too (`LibraryPhotoItem.measurements`), so a preview made with older
    /// masks (before Regenerate) is never fetched for the new ones.
    func previewVersion(_ variant: Variant, of key: String) -> String {
        guard !variant.isUnedited, variant.settings.needsMasks else { return variant.settingsHash }
        // With removals, the masks measured with them (`removalMasks`), once they are.
        if let removed = variant.settings.removalMasksKey, let file = entries[key]?.item.removalMeasurements?[removalSlot(removed, of: key)] {
            return "\(variant.settingsHash)+\(file.prefix(16))"
        }
        guard let ref = entries[key]?.item.measurements else { return variant.settingsHash }
        return "\(variant.settingsHash)+\(ref.file.prefix(16))"
    }

    /// Whether rendering `variant` from `original` lays the photo's masks (`masks(for:…)`).
    nonisolated func needsMasks(_ variant: Variant, original: URL?) -> Bool {
        original != nil && !variant.isUnedited && variant.settings.needsMasks
    }

    /// The photo's saved masks changed (Regenerate, here or on another device): previews of the
    /// variants that use them are made again.
    /// `removed`: only those with these removals (`EditSettings.removalMasksKey`) use the masks that changed.
    private func masksChanged(_ key: String, removed: String? = nil) {
        guard let entry = entries[key] else { return }
        let main = mainVariant(of: key)?.id
        for (id, variant) in entry.variants where !variant.deleted && !variant.isUnedited && variant.settings.needsMasks
            && (removed == nil || variant.settings.removalMasksKey == removed) {
            previewsDue.insert(VariantRef(key: key, id: id))
            if id == main { sharedPreviewsDue.insert(key) }
        }
    }

    /// The variant's own preview from the store, for its recipe as it is now. True if it
    /// arrived (it's then this device's preview, and no longer due).
    /// `keepFull`: as `storePreview`'s.
    @discardableResult
    public func fetchVariantPreview(_ ref: VariantRef, keepFull: Bool = false) async -> Bool {
        // Only when the store has one for this recipe (the feed says so): no request otherwise.
        guard let entry = entries[ref.key], let variant = entry.variants[ref.id], !variant.deleted,
              case let version = previewVersion(variant, of: ref.key), entry.variantPreviews[ref.id] == version,
              case let ticket = previewTicket(ref),
              let data = try? await store.readVariantPreview(variant: ref.id, version: version, of: entry.item),
              entries[ref.key]?.variants[ref.id] == variant else { return false }
        return (try? await keepPreview(data, for: ref, share: false, version: nil, flush: true, onlyIfCurrent: false,
                                       keepFull: keepFull, ticket: ticket)) ?? false
    }

    /// Photos whose main variant has no preview on this device but whose store has a shared
    /// one: a new device, a reinstall, or keeps from another device. Fetch them with
    /// `fetchSharedPreview`.
    public func missingPreviews() -> [String] {
        scanned(.previewShared).filter { photo in
            guard let main = photo.mainRef else { return false }
            return !FileManager.default.fileExists(atPath: previewURL(for: main).path)
        }
        .sorted { ($0.captureDate ?? -.infinity) > ($1.captureDate ?? -.infinity) }
        .map(\.key)
    }

    /// Variants other than the main one with no preview on this device. Only the main variant's
    /// preview is shared through the store; the others are rendered from the original (a new
    /// device, a reinstall, a variant made elsewhere whose original isn't here yet).
    public func variantsMissingPreviews() -> [VariantRef] {
        scanned(.every).sorted { $0.key < $1.key }.flatMap { photo -> [VariantRef] in
            guard let main = photo.liveMain else { return [] }
            return photo.variants.filter { $0.id != main.id }.map { VariantRef(key: photo.key, id: $0.id) }
                .filter { !FileManager.default.fileExists(atPath: previewURL(for: $0).path) }
        }
    }

    /// Whether a missing preview of `ref` is this device's to make from the original: the
    /// original has reached the store (or was kept here), and the variant wasn't just changed
    /// on another device, which sends its own preview with the change.
    public func shouldRenderFromOriginal(_ ref: VariantRef) -> Bool {
        guard !previewRendersHeld, let entry = entries[ref.key], entry.originalSeen,
              let variant = entry.variants[ref.id] else { return false }
        return variant.modified.device == device || now().timeIntervalSince(variant.modified.date) >= Self.previewWait
    }

    /// Those of `refs` this device should make from the original (`shouldRenderFromOriginal`),
    /// with their variants as they are.
    public func renderableFromOriginal(_ refs: [VariantRef]) -> [(ref: VariantRef, variant: Variant)] {
        refs.compactMap { ref in
            guard shouldRenderFromOriginal(ref), let variant = entries[ref.key]?.variants[ref.id] else { return nil }
            return (ref, variant)
        }
    }

    /// An editor opened: until the hold is released, no previews render from originals, of any
    /// photo. Each decodes a whole RAW, measures it and renders it on the same GPU as the
    /// editor, which must never wait for anything else. The editor stores its own photo's
    /// preview when it closes; everything still due renders then (`AppLibrary.catchUpPreviews`).
    /// Previews another device sent are still fetched.
    public nonisolated func holdPreviewRenders() -> PreviewRenderHold {
        holds.withLock { $0 += 1 }
        return PreviewRenderHold(library: self)
    }

    /// Previews held back while an editor is open (`holdPreviewRenders`), until this is released.
    public final class PreviewRenderHold: Sendable {
        let library: LightsmithLibrary
        init(library: LightsmithLibrary) { self.library = library }
        deinit { library.holds.withLock { $0 = max(0, $0 - 1) } }
    }

    public nonisolated var previewRendersHeld: Bool { holds.withLock { $0 > 0 } }

    /// How long another device's change waits for its preview before this device makes one.
    static let previewWait: TimeInterval = 10 * 60

    /// Photos with no preview anywhere (none here, none in the store: kept somewhere that never
    /// sent one). They're marked as owing the store its shared preview, so the first one
    /// rendered here (`storePreview`) goes up for other devices too.
    /// A device keeping only some full previews (`tiers`) whose send was lost has only the small
    /// one, not one to send again (`sendMissingSharedPreviews`): a device that keeps every full
    /// one (the Mac) has none of that photo, so it makes it.
    public func previewlessPhotos() -> [String] {
        let keys = scanned(.previewNotShared).compactMap { photo -> String? in
            guard let main = photo.mainRef else { return nil }
            return FileManager.default.fileExists(atPath: previewURL(for: main).path) ? nil : photo.key
        }
        sharedPreviewsDue.formUnion(keys)
        return keys.sorted()
    }

    /// Recovery: photos whose store has no shared preview but this device has one for the main
    /// variant (its send was lost: a failed keep, a lost catalog). Sends them. Returns how many.
    @discardableResult
    public func sendMissingSharedPreviews() async -> Int {
        var sent = 0
        for photo in scanned(.previewNotShared) {
            let key = photo.key
            guard let main = photo.mainRef, !hasPending(key, .putPreview(Data())),
                  let data = try? Data(contentsOf: fullPreviewURL(for: main)) else { continue }
            sharedPreviewsDue.remove(key)
            enqueue(key, .putPreview(data))
            sent += 1
        }
        if sent > 0 { await flushOutbox() }
        return sent
    }

    /// Downloads the photo's shared preview as its main variant's local one (until a preview
    /// is rendered here, if one is due): its small copy where this device keeps only some full
    /// previews and the store has one, else the full one. True if it arrived.
    @discardableResult
    public func fetchSharedPreview(of key: String) async -> Bool {
        guard let entry = entries[key], let main = mainVariant(of: key) else { return false }
        let ref = VariantRef(key: key, id: main.id)
        let ticket = previewTicket(ref)
        if !keepsEveryFullPreview, entry.smallPreviewTag != nil, let small = try? await store.readSmallPreview(of: entry.item) {
            guard previewTickets[ref] == ticket, (try? writeSmallPreview(small, for: ref)) != nil else { return false }
            removeFullPreview(fullPreviewURL(for: ref))
            return true
        }
        guard let data = try? await store.readPreview(of: entry.item) else { return false }
        return (try? await writePreview(data, for: ref, keepFull: false, ticket: ticket)) ?? false
    }

    /// Photos whose store has the shared preview but not its small copy (shared before small
    /// ones were): sends the main variant's small preview from here, at most `limit`, a few at
    /// once. Only a device that keeps every full preview (the Mac) does, so the phone never
    /// spends its data on it. Returns how many were sent.
    @discardableResult
    public func sendMissingSmallPreviews(limit: Int = 500) async -> Int {
        guard keepsEveryFullPreview else { return 0 }
        let due = Array(scanned(.smallPreviewNotShared).compactMap { photo -> (key: String, url: URL)? in
            let key = photo.key
            guard !sharedPreviewsDue.contains(key), !hasPending(key, .putPreview(Data())), let ref = photo.mainRef,
                  !previewsDue.contains(ref), FileManager.default.fileExists(atPath: previewURL(for: ref).path) else { return nil }
            return (key, previewURL(for: ref))
        }.prefix(limit))
        // Only these photos' records, not their entries.
        let items = scan { try entries.items(Set(due.map(\.key))) } ?? [:]
        let store = store
        var sent = 0
        await withTaskGroup(of: String?.self) { group in
            var next = due.makeIterator()
            func start() {
                guard let (key, url) = next.next() else { return }
                guard let item = items[key] else { return start() }
                group.addTask {
                    guard let data = try? Data(contentsOf: url), (try? await store.putSmallPreview(data, of: item)) != nil else { return nil }
                    return item.key
                }
            }
            for _ in 0..<4 { start() }
            for await key in group {
                if let key, entries[key] != nil {
                    entries.untracked(key) { $0.smallPreviewTag = "sent" }
                    sent += 1
                }
                start()
            }
        }
        return sent
    }

    /// Renders every due preview with `renderer`, one at a time.
    public func renderDuePreviews(with renderer: LibraryPreviewRendering) async {
        for ref in previewsDue {
            guard let item = entries[ref.key]?.item, let variant = entries[ref.key]?.variants[ref.id], !variant.deleted else {
                previewsDue.remove(ref)
                continue
            }
            // Sent by the device that made the change: no need for the original.
            if await fetchVariantPreview(ref) { continue }
            // Not from the original while an editor is open (checked for each: one may open
            // while an earlier one renders).
            if previewRendersHeld { continue }
            let original = await originalStatus(of: ref.key) == .missing ? nil : await originalURL(of: ref.key)
            // The original is here: fill in camera details if the record has none.
            if let original { await recordCamera(of: ref.key, from: original) }
            do {
                let masks = await masks(for: variant, of: ref.key, original: original, background: true)
                // An editor opened while the masks were measured, or they aren't to be had yet: later
                // (the renderer would measure its own).
                // So are its brushes' pixels.
                if previewRendersHeld || masks == nil && needsMasks(variant, original: original) || !hasDrawn(variant) { continue }
                // After the masks: measuring or baking them may have saved the photo's record.
                let version = previewVersion(variant, of: ref.key)
                let data = try await renderer.preview(of: variant, item: item, original: original, masks: masks)
                // The variant, or the masks it uses (Regenerate), may have changed while
                // rendering; then it's still due.
                if entries[ref.key]?.variants[ref.id] == variant, previewVersion(variant, of: ref.key) == version {
                    try await storePreview(data, for: ref, share: false)
                }
            } catch {
                Self.log.error("Preview for \(ref.key, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    nonisolated func previewFolder(_ key: String) -> URL {
        catalogDirectory.appendingPathComponent("Previews").appendingPathComponent(LibraryCoding.digest(key))
    }

    // MARK: Measurements

    /// This device's copies of the photo's measurement files (the record and its masks, by name).
    private func measurementFolder(_ key: String) -> URL {
        catalogDirectory.appendingPathComponent("Measurements").appendingPathComponent(LibraryCoding.digest(key))
    }

    /// A measurement file of the photo: this device's copy, else (`fetching`) the store's, then
    /// kept here.
    private func measurementFile(_ name: String, of item: LibraryPhotoItem, fetching: Bool) async -> Data? {
        let url = measurementFolder(item.key).appendingPathComponent(name)
        if let data = try? Data(contentsOf: url) { return data }
        guard fetching else { return nil }
        guard let data = try? await store.readMeasurementFile(named: name, of: item) else {
            Self.log.error("Measurement file \(name.prefix(12), privacy: .public) of \(item.key, privacy: .public) isn't in the store")
            return nil
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        return data
    }

    /// The photo's saved auto masks (docs/MASKS-PLAN.md M2), from this device's copies of
    /// their files or else (`fetching`) the store's, each group at the version `versions` names
    /// (an edit's, `EditSettings.maskVersions`) when the record keeps it, else the current. Nil
    /// when the photo has none yet, or a file isn't to be had.
    public func savedMasks(of key: String, fetching: Bool = true,
                           versions: [String: Int] = [:]) async -> (masks: EditMasks, measurements: PhotoMeasurements)? {
        guard let measurements = await savedMeasurements(of: key, fetching: fetching),
              let item = entries[key]?.item,
              let masks = await masks(of: measurements, item: item, versions: versions, fetching: fetching) else { return nil }
        return (masks, measurements)
    }

    /// `record`'s masks from their files (`measurementFile`), each group at the version
    /// `versions` names when kept. Nil if a file isn't to be had or doesn't read back.
    private func masks(of record: PhotoMeasurements, item: LibraryPhotoItem, versions: [String: Int] = [:],
                       fetching: Bool) async -> EditMasks? {
        var files: [String: Data] = [:]
        for name in record.files(for: versions) {
            guard let data = await measurementFile(name, of: item, fetching: fetching) else { return nil }
            files[name] = data
        }
        // A few small PNGs: milliseconds.
        guard let masks = record.masks(for: versions, files: { files[$0] }) else {
            Self.log.error("Saved masks of \(item.key, privacy: .public) didn't read back")
            return nil
        }
        return masks
    }

    /// The measurements record in the photo's file `name`, if here (or `fetching`) and readable.
    private func measurementRecord(_ name: String, of item: LibraryPhotoItem, fetching: Bool) async -> PhotoMeasurements? {
        guard let data = await measurementFile(name, of: item, fetching: fetching),
              let record = try? decoder.decode(PhotoMeasurements.self, from: data), record.isReadable else { return nil }
        return record
    }

    /// Saves a brush's or smart selection's pixels (docs/MASKS-PLAN.md M5 steps 3, 4) as a measurement file of the photo,
    /// named by content: kept here, and sent to the store ahead of the variant that refers to it
    /// (the outbox goes in order; the photo's writes wait while a file of it isn't there).
    public func saveDrawn(_ file: MaskFile, png: Data, of key: String) {
        saveNamedByContent(file.fileName, data: png, of: key)
    }

    /// Saves a removal's fill (docs/REMOVE-PLAN.md) as files of the photo, as `saveDrawn` does:
    /// its EXR and its hole, ahead of the variant that refers to them.
    public func saveRemoval(_ made: RemovalFill.Made, of key: String) {
        if let png = made.holePNG { saveDrawn(made.patch.hole, png: png, of: key) }
        saveNamedByContent(made.patch.fileName, data: made.exr, of: key)
    }

    /// A measurement file named by its content, put (`putMeasurementFile`) unless the photo is
    /// read-only or already has it.
    private func saveNamedByContent(_ name: String, data: Data, of key: String) {
        guard let item = entries[key]?.item, !item.isReadOnly,
              !FileManager.default.fileExists(atPath: measurementFolder(key).appendingPathComponent(name).path) else { return }
        putMeasurementFile(name, data: data, of: key)
    }

    /// A measurement file of the photo kept here and queued to the store.
    private func putMeasurementFile(_ name: String, data: Data, of key: String) {
        let folder = measurementFolder(key)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
        enqueue(key, .putMeasurementFile(name: name, data: data))
    }

    /// Puts the pixels of the brushes and smart selections `settings` renders (`drawnFiles`) in `DrawnMasks`, and its
    /// removals' fills in `RemovalPatches`, for
    /// renders to read: this device's copies, else the store's. Those not to be had stay out
    /// (`hasDrawn`); one the store hadn't isn't asked of it again for a while
    /// (`drawnRetryInterval`), so the previews that wait for it don't ask at every pass.
    public func loadDrawn(_ settings: EditSettings, of key: String) async {
        guard let item = entries[key]?.item else { return }
        for file in settings.drawnFiles where !DrawnMasks.shared.has(file) {
            await fetchDrawn(file.hash, file.fileName, of: item) { DrawnMasks.shared.add(file, png: $0); return true }
        }
        for patch in settings.removals.compactMap(\.patch) where !RemovalPatches.shared.has(patch.hash) {
            await fetchDrawn(patch.hash, patch.fileName, of: item) { RemovalPatches.shared.add(patch.hash, exr: $0) }
        }
    }

    /// One of `loadDrawn`'s files, put in by `add` (false: unreadable); asked of the store only
    /// now and then while it hasn't it.
    private func fetchDrawn(_ hash: String, _ name: String, of item: LibraryPhotoItem, add: (Data) -> Bool) async {
        let fetching = drawnMissing[hash].map { now().timeIntervalSince($0) > Self.drawnRetryInterval } ?? true
        if let data = await measurementFile(name, of: item, fetching: fetching), add(data) {
            drawnMissing[hash] = nil
        } else if fetching {
            drawnMissing[hash] = now()
        }
    }

    /// Brush and selection files the store hadn't (`loadDrawn`), and when it was asked.
    private var drawnMissing: [String: Date] = [:]
    static let drawnRetryInterval: TimeInterval = 10 * 60

    /// Whether the pixels of every brush and smart selection that changes `variant`'s picture are
    /// here (`loadDrawn`): what its previews and exports wait for.
    public nonisolated func hasDrawn(_ variant: Variant) -> Bool {
        variant.settings.activeFilesHere
    }

    /// An export's brushes' or smart selections' pixels aren't to be had (not on this device, nor
    /// in the store yet).
    public struct BrushesMissing: LocalizedError {
        public init() {}
        public var errorDescription: String? {
            "A brush or selection made on another device hasn't reached this one yet. Try again when it's online."
        }
    }

    /// The photo's measurements record, without its masks.
    public func savedMeasurements(of key: String, fetching: Bool = true) async -> PhotoMeasurements? {
        guard let item = entries[key]?.item, let ref = item.measurements else { return nil }
        return await measurementRecord(ref.file, of: item, fetching: fetching)
    }

    /// The masks to render `variant` with from `original`: none if its recipe doesn't use them
    /// (or there's no original), else the photo's saved masks, else measured now and saved, so
    /// every render and device after this one uses the same (docs/MASKS-PLAN.md M2).
    /// `background` (previews made while the app syncs): measured on the preview queue, and not
    /// at all while an editor holds preview renders (nil then: skip the render).
    /// Its brushes' pixels are put in `DrawnMasks` first (`loadDrawn`), whatever the masks.
    public func masks(for variant: Variant, of key: String, original: URL?, background: Bool = false) async -> EditMasks? {
        if !variant.isUnedited { await loadDrawn(variant.settings, of: key) }
        guard let original, !variant.isUnedited, variant.settings.needsMasks else { return nil }
        // With removals: the masks measured with them in, else (they can't be measured) the photo's.
        if variant.settings.removalMasksKey != nil, !(background && previewRendersHeld) {
            let removed = await removalMasks(of: key, settings: variant.settings, measuring: true,
                                             source: { try EditRenderer.Source(url: original) },
                                             on: { background ? await Background.preview($0) : await Background.raw($0) })
            if let removed { return removed }
        }
        return await masks(of: key, original: original, background: background, versions: variant.settings.maskVersions)
    }

    // MARK: Masks after removals

    /// The masks an editor renders `settings` with: with removals, those measured with them in
    /// (`removalMasks`), else the photo's saved ones at the edit's mask versions. `removals` says
    /// which: the removals they were measured with (`EditSettings.removalMasksKey`), nil for the
    /// photo's. Nil when neither is to be had.
    public func editMasks(of key: String, settings: EditSettings, measuring: Bool,
                          source: EditRenderer.Source) async -> (masks: EditMasks, removals: String?)? {
        if let removals = settings.removalMasksKey,
           let removed = await removalMasks(of: key, settings: settings, measuring: measuring,
                                            source: { source }, on: { await Background.editor($0) }) {
            return (removed, removals)
        }
        return await savedMasks(of: key, versions: settings.maskVersions).map { ($0.masks, nil) }
    }

    /// The photo's masks measured again with `settings`' removals in (docs/REMOVE-PLAN.md, "Masks
    /// after a removal"), so a removed person is out of People, the Subject and the faces, and the
    /// scene masks cover where it was: saved ones (`LibraryPhotoItem.removalMeasurements`, fetched when
    /// this device has no copies), else, `measuring`, measured now from the photo (`source`, by
    /// work run `on` a background queue) and saved, shared by every variant with the same removals.
    /// Nil without removals, when none are saved and not `measuring`, or when they can't be
    /// measured (the fills' files aren't here). Every group at its current version: an edit's mask
    /// versions (`maskVersions`) don't apply.
    public func removalMasks(of key: String, settings: EditSettings, measuring: Bool,
                             source: @escaping @Sendable () throws -> EditRenderer.Source,
                             on run: @escaping @Sendable (@escaping @Sendable () -> RemovalMeasured?) async -> RemovalMeasured?)
        async -> EditMasks? {
        guard let removals = settings.removalMasksKey, let item = entries[key]?.item else { return nil }
        let slot = removalSlot(removals, of: key)
        if let name = item.removalMeasurements?[slot], let record = await measurementRecord(name, of: item, fetching: true),
           let saved = await masks(of: record, item: item, fetching: true) {
            return saved
        }
        guard measuring else { return nil }
        // Cheap when they're in already (opening a photo may not have them yet).
        await loadDrawn(settings, of: key)
        guard settings.removalFilesHere else { return nil }
        let measuringSlot = "\(key) \(slot)"
        if let under = removalMeasuring[measuringSlot] { return await under.value }
        let task = Task { () -> EditMasks? in
            let removed = settings.renderedRemovals, device = self.device.id.uuidString
            let t0 = Date()
            guard let (masks, made) = await run({
                guard let source = try? source(), let masks = try? EditMasks.measure(source, removals: removed) else { return nil }
                return (masks, PhotoMeasurements.make(masks, of: source, device: device, removals: removed))
            }) else { return nil }
            Self.log.info("Masks with \(removed.count) removals of \(key, privacy: .public) measured in \(Date().timeIntervalSince(t0), format: .fixed(precision: 2)) s")
            guard let (record, files) = made else { return masks }
            recordRemovalMeasurements(record, files: files, slot: slot, removals: removals, of: key)
            // As saved: from the files just written.
            return record.masks(files: { files[$0] }) ?? masks
        }
        removalMeasuring[measuringSlot] = task
        defer { removalMeasuring[measuringSlot] = nil }
        return await task.value
    }

    /// What masks measured with `removals` (`EditSettings.removalMasksKey`) are kept under in the
    /// photo's `removalMeasurements`: "<generation> <removals>", with the generation of its own
    /// masks, so Regenerate measures them again too.
    private func removalSlot(_ removals: String, of key: String) -> String {
        "\(entries[key]?.item.measurements?.generation ?? 0) \(removals)"
    }

    /// The removals of a `removalSlot`.
    private static func removals(inSlot slot: String) -> String { String(slot.drop { $0 != " " }.dropFirst()) }

    /// Masks measured with removals, and their record and files to save.
    public typealias RemovalMeasured = (EditMasks, (PhotoMeasurements, [String: Data])?)

    /// Masks with removals being measured, by photo and slot: a second caller waits for them.
    private var removalMeasuring: [String: Task<EditMasks?, Never>] = [:]

    /// Saves masks measured with `removals`: the record and its files as measurement files of the
    /// photo, then the item's reference to them under `slot`. One saved already (another
    /// device's) is kept.
    private func recordRemovalMeasurements(_ record: PhotoMeasurements, files: [String: Data], slot: String,
                                           removals: String, of key: String) {
        guard var item = entries[key]?.item, !item.isReadOnly, item.removalMeasurements?[slot] == nil,
              let (ref, data) = record.stored() else { return }
        for (name, png) in files.filter({ record.allFiles.contains($0.key) }).sorted(by: { $0.key < $1.key }) {
            saveNamedByContent(name, data: png, of: key)
        }
        saveNamedByContent(ref.file, data: data, of: key)
        item.removalMeasurements = (item.removalMeasurements ?? [:]).merging([slot: ref.file]) { $1 }
        try? storeItem(item)
        masksChanged(key, removed: removals)
        Task { await self.flushOutbox() }
    }

    /// The photo's saved masks, else measured from `original` now and saved. The masks returned
    /// are always the saved ones (read back), as every device will render them.
    public func masks(of key: String, original: URL, background: Bool = false, versions: [String: Int] = [:]) async -> EditMasks? {
        let read = entries[key]?.item.measurements
        if let saved = await savedMasks(of: key, versions: versions) {
            // Baked (and saved, so once) unless an editor holds the preview renders: then rendered as saved.
            guard !(background && previewRendersHeld) else { return saved.masks }
            return await baking(saved, read: read, of: key, versions: versions, saving: true, retrying: !background,
                                reference: {
                                    let source = try EditRenderer.Source(url: original)
                                    return (try PhotoReading(reference: source).decoded, source)
                                },
                                on: { background ? await Background.preview($0) : await Background.raw($0) })
        }
        guard entries[key] != nil, !(background && previewRendersHeld) else { return nil }
        // The photo has saved masks this device can't read yet (not fetched, offline): a
        // background render waits for them rather than measuring its own, which would differ
        // and be shared under the saved masks' version. Export measures, for that render only.
        if background, read != nil { return nil }
        let measure = { @Sendable () -> (EditMasks, EditRenderer.Source)? in
            guard let source = try? EditRenderer.Source(url: original), let masks = try? EditMasks.measure(source) else { return nil }
            return (masks, source)
        }
        let measured = background ? await Background.preview(measure) : await Background.raw(measure)
        guard let (masks, source) = measured else { return nil }
        return await saveMeasured(masks, source: source, of: key)
    }

    /// For an editor opening the photo: gives `reading` the photo's saved masks, so it never
    /// measures them. `fetching` false (opening the photo): only this device's copies, so opening
    /// never waits on the network. False when there are none to be had (then `editorMasks`).
    /// `saving` (not a read-only edit): masks saved before the current bake are baked now and
    /// the record saved with them, so the editor's `editorMasks` reads them baked rather than
    /// matting again.
    @discardableResult
    public func useSavedMasks(of key: String, in reading: PhotoReading, fetching: Bool = false,
                              versions: [String: Int] = [:], saving: Bool = true) async -> Bool {
        let read = entries[key]?.item.measurements
        guard let saved = await savedMasks(of: key, fetching: fetching, versions: versions) else { return false }
        // Baked now if saved before the current bake, so everything the reading serves lays them.
        let masks = await baking(saved, read: read, of: key, versions: versions, saving: saving,
                                 reference: { (try reading.referenceDecoded, reading.source) }, on: { await Background.editor($0) })
        return reading.use(savedMasks: masks)
    }

    /// The masks for an editor's Masks tool and Auto: the photo's saved ones (fetched from the
    /// store if this device has no copies yet), else measured by `reading` and saved
    /// (`saveMeasured`). The work runs on the editor's queue, or `background` (a paste's, which
    /// mustn't hold up an open editor's renders) on `Background.decode`.
    public func editorMasks(of key: String, reading: PhotoReading, saving: Bool,
                            versions: [String: Int] = [:], background: Bool = false) async throws -> EditMasks {
        let read = entries[key]?.item.measurements
        let run: (@escaping @Sendable () -> EditMasks?) async -> EditMasks? = background
            ? { await Background.decode($0) } : { await Background.editor($0) }
        if let saved = await savedMasks(of: key, fetching: true, versions: versions) {
            let masks = await baking(saved, read: read, of: key, versions: versions, saving: saving,
                                     reference: { (try reading.referenceDecoded, reading.source) }, on: run)
            reading.use(savedMasks: masks)
            return masks
        }
        let measured = try await background
            ? Background.decode { Result { try reading.masks } }.get()
            : Background.editor { Result { try reading.masks } }.get()
        return saving ? await saveMeasured(measured, source: reading.source, of: key) : measured
    }

    /// Saved masks from before the current bake baked now over the reference decode and matted
    /// over its half-size one (`reference`: the decode and its photo, made by work run `on` a
    /// background queue; docs/MASKS-PLAN.md M4), so renders lay them as they are. When `saving`
    /// and they're the current versions, the photo's record is saved again with the baked masks
    /// in it, so later renders, here and on every device, don't bake them. As saved when there's
    /// nothing to bake or the decode fails. `read`: the photo's reference before `saved` was
    /// read; the record is saved only over that one.
    /// Photos whose matting failed this session (`baking`): background renders don't try again.
    private var unmattable: Set<String> = []

    private func baking(_ saved: (masks: EditMasks, measurements: PhotoMeasurements), read: PhotoMeasurements.Ref?,
                        of key: String, versions: [String: Int],
                        saving: Bool, retrying: Bool = true, reference: @escaping @Sendable () throws -> (CIImage, EditRenderer.Source),
                        on run: (@escaping @Sendable () -> EditMasks?) async -> EditMasks?) async -> EditMasks {
        let masks = saved.masks, record = saved.measurements
        // An earlier version's masks (an edit kept from before a Regenerate) are never saved, so
        // aren't matted (the half-size decode at every render): they render from their baked masks.
        // Nor, in background renders, is a photo whose matting failed this session: it's tried
        // again when it's opened or exported, not at every render (each attempt is the bake's
        // largest use of memory).
        let earlier = !record.earlierGroups(for: versions).isEmpty
        let fitOnly = earlier || (!retrying && unmattable.contains(key))
        guard fitOnly ? masks.needsFitting : masks.needsBaking else { return masks }
        guard let baked = await run({
            (try? reference()).map { decoded, source in
                fitOnly ? masks.baking(reference: decoded, half: { nil }) : masks.baking(reference: decoded, source: source)
            }
        }) else { return masks }
        if !fitOnly {
            if baked.needsBaking { unmattable.insert(key) } else { unmattable.remove(key) }
        }
        // Only over the record read, and never an earlier version's masks as the current ones.
        // What was made is saved even when some matting failed (the record stays not baked).
        guard saving, !earlier, let item = entries[key]?.item, !item.isReadOnly,
              let old = item.measurements, old == read, !record.isBaked,
              let (upgraded, files) = await Background.decode({ record.baking(baked) }) else { return baked }
        await recordMeasurements(upgraded, files: files, of: key, replacing: old)
        return baked
    }

    /// Masks measured from `source`'s reference decode, saved as the photo's if it has none
    /// yet. Returns the photo's saved masks (read back, as every device renders them: these, or
    /// ones another device saved meanwhile), or `masks` when there are none to be had (measured
    /// already, but a file isn't here yet: then they're for this render only).
    public func saveMeasured(_ masks: EditMasks, source: EditRenderer.Source, of key: String) async -> EditMasks {
        guard let item = entries[key]?.item else { return masks }
        guard item.measurements == nil, !item.isReadOnly else { return await savedMasks(of: key)?.masks ?? masks }
        let device = self.device.id.uuidString
        guard let (measurements, files) = await Background.decode({ PhotoMeasurements.make(masks, of: source, device: device) })
        else { return masks }
        await recordMeasurements(measurements, files: files, of: key)
        return await savedMasks(of: key)?.masks ?? masks
    }

    /// Regenerate (docs/MASKS-PLAN.md M3, R6): measures `groups` of the photo's masks again
    /// from `source` (nil: all of them), each a version on, for every variant: layers on the
    /// current version move with it, and variants that name an earlier version (kept from an
    /// undo) are moved back to the current, all but `editing`'s (its editor does that, as an
    /// undo step). The versions before are kept (`PhotoMeasurements.earlier`) for the editor's
    /// undo. Returns the masks, read back, and the versions before (`EditSettings.pinningMasks`).
    /// Throws `MasksNotSaved` when they were measured but couldn't be saved, and
    /// `MasksNotMeasured` when the scene model failed on a scene mask asked for.
    public func regenerateMasks(of key: String, groups: Set<String>? = nil, source: EditRenderer.Source,
                                editing: UUID? = nil) async throws -> (masks: EditMasks, before: [String: Int]) {
        guard let item = entries[key]?.item else { throw LibraryError.unknownItem(key) }
        guard !item.isReadOnly else { throw LibraryError.readOnly }
        async let reading = savedMeasurements(of: key)
        let generation = (item.measurements?.generation ?? 0) + 1
        let device = self.device.id.uuidString
        let wantsScene = groups?.contains { EditMasks.Snapshot.sceneGroup(ofKind: $0) != nil } ?? true
        let wantsSubject = groups?.contains(EditMasks.Snapshot.subject) ?? true
        let wantsFaces = groups?.contains(EditMasks.Snapshot.people) ?? true
        let made = try await Background.raw { () -> Result<(EditMasks, (PhotoMeasurements, [String: Data])?), Error> in
            Result {
                let masks = try EditMasks.measure(source, scene: wantsScene, faces: wantsFaces, subject: wantsSubject)
                return (masks, PhotoMeasurements.make(masks, of: source, groups: groups, generation: generation, device: device))
            }
        }.get()
        guard let (fresh, files) = made.1 else { throw MasksNotSaved() }
        if wantsScene, let error = made.0.sceneError { throw MasksNotMeasured(reason: error) }
        var measurements = fresh, before: [String: Int] = [:]
        let current = await reading
        // Some groups again over a saved record this device can't read: saving the new groups
        // alone would drop the others for every variant and device.
        if groups != nil, item.measurements != nil, current == nil { throw SavedMasksUnreadable() }
        if let current {
            let regenerated = groups ?? current.groups.union(fresh.groups)
            measurements = current.regenerating(regenerated, from: fresh)
            before = Dictionary(uniqueKeysWithValues: regenerated.map { ($0, current.version(of: $0)) })
        }
        guard await recordMeasurements(measurements, files: files, of: key, regenerated: true)?.generation == generation,
              let saved = await savedMasks(of: key, fetching: false) else { throw MasksNotSaved() }
        let moved = groups ?? measurements.groups
        for variant in variants(of: key) where variant.id != editing && !variant.isReadOnly {
            let settings = variant.settings.unpinningMasks(moved)
            if settings != variant.settings { _ = try? await updateVariant(variant.id, of: key, settings: settings, flush: false) }
        }
        return (saved.masks, before)
    }

    /// Regenerate measured the masks but couldn't save them.
    public struct MasksNotSaved: LocalizedError {
        public var errorDescription: String? { "The new masks couldn't be saved." }
    }

    /// Regenerate of some masks couldn't read the photo's saved ones (not on this device yet).
    public struct SavedMasksUnreadable: LocalizedError {
        public var errorDescription: String? { "The photo's saved masks aren't on this device yet. Try again when it's online." }
    }

    /// Regenerate couldn't measure a mask asked for (the scene model failed): nothing changed.
    public struct MasksNotMeasured: LocalizedError {
        public var reason: String
        public var errorDescription: String? { "The masks couldn't be measured again: \(reason)" }
    }

    /// Saves measurements of the photo: the record and its mask files as measurement files
    /// (named by their content, kept here and sent to the store first: the item's write waits
    /// until they're there, `flushOutbox`), then the item's reference to them. They stay until Regenerate: `regenerated` false keeps measurements the
    /// photo already has (another device's, say); true replaces them if `measurements` is a
    /// later generation. `replacing`: the photo's reference that `measurements` replaces whatever
    /// its generation (the same masks baked, `baking`). Returns the photo's reference after; nil for an unknown or read-only
    /// photo, or a record that won't encode.
    @discardableResult
    public func recordMeasurements(_ measurements: PhotoMeasurements, files: [String: Data], of key: String,
                                   regenerated: Bool = false, replacing: PhotoMeasurements.Ref? = nil) async -> PhotoMeasurements.Ref? {
        guard var item = entries[key]?.item, !item.isReadOnly else { return nil }
        if let kept = item.measurements, kept != replacing, !regenerated || kept.generation >= measurements.generation { return kept }
        guard let (ref, record) = measurements.stored() else { return nil }
        let needed = files.filter { measurements.allFiles.contains($0.key) }
        for (name, data) in needed.sorted(by: { $0.key < $1.key }) + [(ref.file, record)] {
            putMeasurementFile(name, data: data, of: key)
        }
        item.measurements = ref
        try? storeItem(item)
        // Replaced, or the first: either way the variants' previews are shared under the new
        // masks (`previewVersion`), so they're made again with them.
        masksChanged(key)
        // Sent in the background: the editor and export go on with this device's copies, and
        // never wait on the rest of the outbox (originals uploading, say).
        Task { await self.flushOutbox() }
        return ref
    }

    // MARK: Saving the catalog

    /// Writes the catalog's photos that changed since the last save, its lists, and the
    /// store's sync state. Losing them costs only a full sync (the store and the outbox hold
    /// everything), so they're saved after reconcile and when the app asks (going to the
    /// background), not after every change.
    public func save() async throws {
        let rewriting = rewriteCatalog
        let keys = entries.takeUnsaved().union(rewriting ? entries.keys : [])
        let lists = Self.catalogLists(presets: presetRecords, refinedStocks: refinedStockRecords, stockVersions: stockVersionRecords,
                                      shuffleDays: shuffleDays, sharedPreviewsDue: sharedPreviewsDue, mirrorDue: entries.due)
        do {
            let encoder = Self.entryEncoder()
            var rows: [String: LibraryDatabase.CatalogRow?] = [:]
            // nil (gone) stored as a value, not as removing the key.
            for key in keys {
                rows.updateValue(try entries[key].map { try LibraryDatabase.CatalogRow(key: key, entry: $0, encoder: encoder) }, forKey: key)
            }
            try database.saveCatalog(rows, lists: rewriting ? lists : lists.filter { savedLists[$0.key] != $0.value },
                                     replacing: rewriting)
        } catch {
            entries.markUnsaved(keys)
            throw error
        }
        entries.saved(keys)
        savedLists = lists
        if rewriting {
            rewriteCatalog = false
            try? FileManager.default.removeItem(at: catalogDirectory.appendingPathComponent("catalog.plist"))
        }
        try await store.saveState()
    }

    private static func catalogLists(presets: [UUID: (preset: Preset, data: Data)],
                                     refinedStocks: [UUID: (stock: RefinedStock, data: Data)],
                                     stockVersions: [String: (version: StockVersion, data: Data)],
                                     shuffleDays: [String: (day: ShuffleDay, data: Data)],
                                     sharedPreviewsDue: Set<String>, mirrorDue: Set<String>)
        -> [LibraryDatabase.CatalogList: LibraryDatabase.CatalogListRows] {
        func keys(_ set: Set<String>) -> LibraryDatabase.CatalogListRows {
            Dictionary(uniqueKeysWithValues: set.map { ($0, nil) })
        }
        return [.preset: Dictionary(uniqueKeysWithValues: presets.map { ($0.key.uuidString, $0.value.data) }),
                .refinedStock: Dictionary(uniqueKeysWithValues: refinedStocks.map { ($0.key.uuidString, $0.value.data) }),
                .stockVersion: stockVersions.mapValues { $0.data },
                .shuffleDay: shuffleDays.mapValues { $0.data },
                .sharedPreviewDue: keys(sharedPreviewsDue),
                .mirrorDue: keys(mirrorDue)]
    }

    /// The catalog from the database (its keys and lists: the entries are read as they're
    /// needed), or (once, from before it moved there) `catalog.plist`, read whole.
    private static func loadCatalog(from database: LibraryDatabase, plist: URL) -> LoadedCatalog {
        let stored: (keys: Set<String>, lists: LibraryDatabase.CatalogLists)?
        do {
            stored = try database.catalog()
        } catch {
            // Still `catalog.plist` if it hasn't moved yet (the database busy, say), not nothing.
            log.error("Catalog unreadable: \(error.localizedDescription, privacy: .public)")
            stored = nil
        }
        if let stored {
            let list = { (kind: LibraryDatabase.CatalogList) in stored.lists[kind] ?? [:] }
            var catalog = readLists(presets: list(.preset).values.compactMap { $0 },
                                    refinedStocks: list(.refinedStock).values.compactMap { $0 },
                                    stockVersions: list(.stockVersion).values.compactMap { $0 },
                                    shuffleDays: list(.shuffleDay).values.compactMap { $0 },
                                    sharedPreviewsDue: Array(list(.sharedPreviewDue).keys),
                                    mirrorDue: Array(list(.mirrorDue).keys))
            catalog.fromDatabase = true
            catalog.keys = stored.keys
            catalog.sharedPreviewsDue.formIntersection(stored.keys)
            return catalog
        }
        guard let data = try? Data(contentsOf: plist),
              let old = try? PropertyListDecoder().decode(StoredCatalog.self, from: data),
              old.version == StoredCatalog.currentVersion else { return LoadedCatalog() }
        var catalog = readLists(presets: old.presets ?? [], refinedStocks: old.refinedStocks ?? [],
                                stockVersions: old.stockVersions ?? [], shuffleDays: [], sharedPreviewsDue: old.sharedPreviewsDue ?? [],
                                mirrorDue: old.mirrorDue ?? [])
        // After the stocks, which decoding a variant asks about.
        let entries = parallelChunks(old.entries.count) { indices in
            let decoder = LibraryCoding.decoder()
            var found: [String: Entry] = [:]
            for index in indices {
                if let entry = Entry(old.entries[index], decoder: decoder) { found[entry.item.key] = entry }
            }
            return found
        }
        catalog.keys = Set(entries.keys)
        catalog.sharedPreviewsDue.formIntersection(catalog.keys)
        catalog.plistEntries = entries
        return catalog
    }

    /// The catalog's lists, its refined stocks registered for the renderer.
    private static func readLists(presets: [Data], refinedStocks storedStocks: [Data], stockVersions storedVersions: [Data],
                                  shuffleDays storedDays: [Data], sharedPreviewsDue: [String], mirrorDue: [String]) -> LoadedCatalog {
        let decoder = LibraryCoding.decoder()
        // Refined stocks first: whether a variant on one opens read-only depends on its version
        // (`EditSettings.isFromNewerApp`).
        var stockVersions: [String: (version: StockVersion, data: Data)] = [:]
        for data in storedVersions {
            guard let version = try? decoder.decode(StockVersion.self, from: data) else { continue }
            stockVersions[version.id] = (version, data)
            RefinedStocks.shared.register(version)
        }
        var refinedStocks: [UUID: (stock: RefinedStock, data: Data)] = [:]
        for data in storedStocks {
            guard let stock = try? decoder.decode(RefinedStock.self, from: data) else { continue }
            refinedStocks[stock.id] = (stock, data)
            RefinedStocks.shared.register(stock)
        }
        var presetRecords: [UUID: (preset: Preset, data: Data)] = [:]
        for data in presets {
            if let preset = try? decoder.decode(Preset.self, from: data) { presetRecords[preset.id] = (preset, data) }
        }
        var shuffleDays: [String: (day: ShuffleDay, data: Data)] = [:]
        for data in storedDays {
            if let day = try? decoder.decode(ShuffleDay.self, from: data) { shuffleDays[day.day] = (day, data) }
        }
        return LoadedCatalog(read: true, sharedPreviewsDue: Set(sharedPreviewsDue),
                             presets: presetRecords, refinedStocks: refinedStocks, stockVersions: stockVersions,
                             shuffleDays: shuffleDays, mirrorDue: Set(mirrorDue))
    }

    private struct LoadedCatalog {
        var read = false
        /// Read from the database (not from `catalog.plist`, and not empty for want of either).
        var fromDatabase = false
        /// Read from `catalog.plist`: its entries, to move into the database (`rewriteCatalog`).
        var plistEntries: [String: Entry]?
        var keys: Set<String> = []
        var sharedPreviewsDue: Set<String> = []
        var presets: [UUID: (preset: Preset, data: Data)] = [:]
        var refinedStocks: [UUID: (stock: RefinedStock, data: Data)] = [:]
        var stockVersions: [String: (version: StockVersion, data: Data)] = [:]
        var shuffleDays: [String: (day: ShuffleDay, data: Data)] = [:]
        var mirrorDue: Set<String> = []
    }

    // MARK: Outbox

    /// Tries every pending write, oldest first; what fails stays for next time. Returns how
    /// many are left.
    @discardableResult
    public func flushOutbox() async -> Int {
        guard !flushing else { return outbox.count }
        flushing = true
        defer { flushing = false }
        // Writes queued while flushing are taken in the next round; a failed one waits for the
        // next flush.
        var done = 0
        // Photos whose measurement files didn't go: their item (which refers to them) waits,
        // so no device sees measurements whose files aren't in the store.
        var filesMissing = Set<String>()
        // A refined stock's version that didn't go: photos' records wait, so no device sees an
        // edit before the version it's on (docs/STOCK-REFINERY-PLAN.md, "Stock versions").
        var versionMissing = false
        while true {
            let round = outbox.values.filter { $0.sequence > done }.sorted { $0.sequence < $1.sequence }
            guard let last = round.last else { break }
            done = last.sequence
            for pending in round {
                // Replaced by a newer write to the same record, or dropped (photo deleted).
                guard isCurrent(pending) else { continue }
                // The photo's record and variants refer to its measurement files (masks, brushes):
                // not sent while one of them isn't there.
                if filesMissing.contains(pending.key), case .write = pending.operation { continue }
                if versionMissing, case .write = pending.operation { continue }
                do {
                    try await perform(pending)
                    if isCurrent(pending) { dropOutbox(pending.slot) }
                } catch {
                    if case .putMeasurementFile = pending.operation { filesMissing.insert(pending.key) }
                    if case .writeShared(.stockVersion, _) = pending.operation { versionMissing = true }
                    lastWriteError = error
                    Self.log.error("Write of \(pending.slot, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        if outbox.isEmpty { lastWriteError = nil }
        return outbox.count
    }

    private func enqueue(_ key: String, _ operation: OutboxEntry.Operation) {
        let entry = OutboxEntry(sequence: nextSequence, key: key, item: entries[key]?.itemData, operation: operation)
        nextSequence += 1
        outbox[entry.slot] = entry
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(entry).write(to: outboxURL(entry.slot), options: .atomic)
        } catch {
            Self.log.error("Outbox entry for \(entry.slot, privacy: .public) not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func dropOutbox(_ slot: String) {
        outbox[slot] = nil
        try? FileManager.default.removeItem(at: outboxURL(slot))
    }

    private func outboxURL(_ slot: String) -> URL {
        catalogDirectory.appendingPathComponent("Outbox").appendingPathComponent("\(LibraryCoding.digest(slot)).plist")
    }

    /// Tests: forget every pending write, as a lost catalog would.
    func dropAllOutboxForTests() {
        for slot in Array(outbox.keys) { dropOutbox(slot) }
    }

    private func hasPending(_ key: String, _ operation: OutboxEntry.Operation) -> Bool {
        outbox[OutboxEntry.slot(key: key, operation: operation)] != nil
    }

    /// The photo's item, when a remove of it is waiting for the store.
    private func pendingRemove(_ key: String) -> Data? {
        guard case .remove(let itemData)? = outbox[OutboxEntry.slot(key: key, operation: .remove(itemData: Data()))]?.operation
        else { return nil }
        return itemData
    }

    private func isCurrent(_ pending: OutboxEntry) -> Bool {
        outbox[pending.slot]?.sequence == pending.sequence
    }

    /// Writes for `key` queued after `sequence` (kept again after a delete).
    private func hasLater(_ key: String, than sequence: Int) -> Bool {
        outbox.values.contains { $0.key == key && $0.sequence > sequence }
    }

    /// A stamp for a change replacing records stamped `previous`: now, but always later than
    /// what it replaces, so an edit of a record from a device whose clock runs ahead still wins.
    func newStamp(replacing previous: Stamp...) -> Stamp {
        var date = now()
        if let latest = previous.map(\.date).max(), date <= latest { date = latest.addingTimeInterval(0.001) }
        return Stamp(date: date, device: device)
    }

    private static func loadOutbox(_ directory: URL) -> [String: OutboxEntry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var outbox: [String: OutboxEntry] = [:]
        for file in files where file.pathExtension == "plist" {
            guard let data = try? Data(contentsOf: file),
                  let entry = try? PropertyListDecoder().decode(OutboxEntry.self, from: data) else { continue }
            if let other = outbox[entry.slot], other.sequence > entry.sequence { continue }
            outbox[entry.slot] = entry
        }
        return outbox
    }

    private func perform(_ pending: OutboxEntry) async throws {
        let key = pending.key
        let queuedItem = pending.item.flatMap { try? decoder.decode(LibraryPhotoItem.self, from: $0) }
        // The catalog wasn't saved before the app quit: the outbox brings the photo back, as
        // the store will report its writes as already known.
        if entries[key] == nil, let queuedItem, let data = pending.item, pendingRemove(key) == nil {
            if case .remove = pending.operation {} else {
                entries[key] = Entry(item: queuedItem, itemData: data, variants: [:], variantData: [:],
                                     previewTag: nil, originalSeen: true, firstSeen: now())
            }
        }
        switch pending.operation {
        case .writeShared(let record, let ours):
            // As a photo's record: read, settle, write, so it never undoes a newer change.
            let theirs = try await store.readShared(record)
            let settled = theirs.map { LibraryMerge.settle(ours: ours, theirs: $0, shared: record) } ?? ours
            if settled != theirs { try await store.writeShared(settled, as: record) }
            if isCurrent(pending) { _ = adoptShared(settled, record: record) }
        case .write(let record, let ours):
            // The item the store files it under; a deleted photo's leftovers just go.
            guard let item = entries[key]?.item
                    ?? (record == .item ? try? decoder.decode(LibraryPhotoItem.self, from: ours) : nil) ?? queuedItem
            else { return }
            // Something may be there already: another device may have written since. Settle
            // it as reconcile would, so this write never undoes a newer one.
            let theirs = try await store.read(record, of: item)
            let settled = theirs.map { LibraryMerge.settle(ours: ours, theirs: $0, record: record) } ?? ours
            if settled != theirs {
                let filedAs = record == .item ? ((try? decoder.decode(LibraryPhotoItem.self, from: settled)) ?? item) : item
                try await store.write(settled, as: record, of: filedAs)
            }
            // Written meanwhile (or deleted): the newer write in the outbox settles it next.
            if isCurrent(pending) { adopt(settled, record: record, key: key) }
        case .putOriginal(let fileName):
            guard let item = entries[key]?.item ?? queuedItem else { return }
            let source = staging.url(key: key, fileName: fileName)
            guard FileManager.default.fileExists(atPath: source.path) else { return }
            try await store.putOriginal(source, named: fileName, of: item)
            // The staged copy goes once the store has this very file (an original already
            // there at another size isn't replaced, so the staged one is kept).
            let size = ((try? FileManager.default.attributesOfItem(atPath: source.path))?[.size] as? NSNumber)?.int64Value
            let state = await store.originalState(named: fileName, of: item)
            if state.isStored, state.size == size {
                staging.remove(key: key, fileName: fileName)
                entries.touch(key)
            }
        case .putPreview(let data):
            guard let item = entries[key]?.item ?? queuedItem else { return }
            // Its small copy first, so a device that sees the shared one change finds a small
            // one at least as new.
            if let small = await Background.decode({ PreviewTiers.small(from: data) }) {
                try await store.putSmallPreview(small, of: item)
                entries.untracked(key) { $0.smallPreviewTag = "sent" }
            }
            try await store.putPreview(data, of: item)
            // The store has one now (its own tag arrives with a later sync, if the store
            // reports its own writes): don't count it as missing meanwhile.
            if entries[key]?.previewTag == nil { entries.untracked(key) { $0.previewTag = "sent" } }
        case .putVariantPreview(let variant, let version, let data):
            guard let item = entries[key]?.item ?? queuedItem,
                  entries[key]?.variants[variant].map({ !$0.deleted }) ?? false else { return }
            try await store.putVariantPreview(data, variant: variant, version: version, of: item)
            entries.untracked(key) { $0.variantPreviews[variant] = version }
        case .putMeasurementFile(let name, let data):
            guard let item = entries[key]?.item ?? queuedItem else { return }
            try await store.putMeasurementFile(data, named: name, of: item)
        case .remove(let itemData):
            guard let item = try? decoder.decode(LibraryPhotoItem.self, from: itemData) else { return }
            try await store.remove(item)
            // Gone from the catalog too (a reconcile may have brought it in meanwhile), unless
            // it was kept again since.
            if isCurrent(pending), !hasLater(key, than: pending.sequence), entries[key] != nil {
                entries[key] = nil
                previewsDue = previewsDue.filter { $0.key != key }
                sharedPreviewsDue.remove(key)
                removePreviews(of: key)
                try? FileManager.default.removeItem(at: measurementFolder(key))
            }
        }
    }

    /// Takes a record that's now in the store into the catalog.
    private func adopt(_ data: Data, record: RecordName, key: String) {
        guard var entry = entries[key] else { return }
        switch record {
        case .item:
            guard let item = try? decoder.decode(LibraryPhotoItem.self, from: data), item.key == key else { return }
            entry.item = item
            entry.itemData = data
        case .variant(let id):
            guard let variant = try? decoder.decode(Variant.self, from: data) else { return }
            if entry.variants[id] != variant, !variant.deleted { previewsDue.insert(VariantRef(key: key, id: id)) }
            entry.variants[id] = variant
            entry.variantData[id] = data
        }
        entries[key] = entry
    }

    // MARK: Presets

    /// The key library-wide records are queued under in the outbox: never a photo's (keys
    /// are "<file name>-<size>").
    static let sharedKey = "~library"

    /// Every preset, by name; `includingDeleted` adds the markers of deleted ones.
    public func presets(includingDeleted: Bool = false) -> [Preset] {
        LibraryMerge.byName(presetRecords.values.map(\.preset), includingDeleted: includingDeleted)
    }

    public func preset(_ id: UUID) -> Preset? { presetRecords[id].map(\.preset) }

    /// Makes a preset (synced to every device). Its choices are kept as it applies them
    /// (`Preset.stored`).
    @discardableResult
    public func createPreset(name: String, choices: PasteChoices, edit: CopiedEdit) async throws -> Preset {
        let preset = Preset(name: name, choices: Preset.stored(choices, for: edit), edit: edit, modified: newStamp())
        try storePreset(preset)
        await flushOutbox()
        return preset
    }

    /// Changes a preset's name, choices or edit; nil leaves each as it is. Nothing is written
    /// if nothing changed.
    @discardableResult
    public func updatePreset(_ id: UUID, name: String? = nil, choices: PasteChoices? = nil,
                             edit: CopiedEdit? = nil) async throws -> Preset {
        guard let preset = presetRecords[id]?.preset, !preset.deleted else { throw LibraryError.unknownPreset(id) }
        guard !preset.isReadOnly else { throw LibraryError.readOnly }
        var updated = preset
        updated.name = name ?? preset.name
        updated.edit = edit ?? preset.edit
        updated.choices = Preset.stored(choices ?? preset.choices, for: updated.edit)
        guard updated != preset else { return preset }
        updated.modified = newStamp(replacing: preset.modified)
        try storePreset(updated)
        await flushOutbox()
        return updated
    }

    /// Deletes a preset on every device, leaving a marker so a sync doesn't bring it back.
    public func deletePreset(_ id: UUID) async throws {
        guard let preset = presetRecords[id]?.preset, !preset.deleted else { throw LibraryError.unknownPreset(id) }
        // A newer app's preset can't be written back, so its marker carries a blank edit.
        var marker = preset.isReadOnly
            ? Preset(id: id, name: preset.name, choices: .defaults, edit: CopiedEdit(settings: EditSettings()),
                     created: preset.created, modified: preset.modified)
            : preset
        marker.deleted = true
        marker.modified = newStamp(replacing: preset.modified)
        try storePreset(marker)
        await flushOutbox()
    }

    /// Keeps a Shuffle day and queues it for the store. Internal for `Shuffle.swift`.
    func storeShuffleDay(_ day: ShuffleDay) throws {
        let data = try encoder.encode(day)
        shuffleDays[day.day] = (day, data)
        enqueue(Self.sharedKey, .writeShared(day.record, data))
    }

    private func storePreset(_ preset: Preset) throws {
        let data = try encoder.encode(preset)
        presetRecords[preset.id] = (preset, data)
        enqueue(Self.sharedKey, .writeShared(preset.record, data))
    }

    // MARK: Refined stocks

    /// Every refined stock, by name; `includingDeleted` adds the markers of deleted ones.
    public func refinedStocks(includingDeleted: Bool = false) -> [RefinedStock] {
        LibraryMerge.byName(refinedStockRecords.values.map(\.stock), includingDeleted: includingDeleted)
    }

    public func refinedStock(_ id: UUID) -> RefinedStock? { refinedStockRecords[id].map(\.stock) }

    /// A refined stock's version, if this library has it (deleted stocks' versions stay).
    public func stockVersion(_ id: String) -> StockVersion? { stockVersionRecords[id].map(\.version) }

    /// Makes a refined stock from `base` (a built-in stock) at `baseAmount`, refined by `studio`
    /// and `grading`: its first version, then its name, synced to every device in that order.
    /// `id`: the stock's, when a draft's versions already name it (the Refinery's).
    @discardableResult
    public func createRefinedStock(id: UUID = UUID(), name: String, base: String, baseAmount: Double, studio: ColorStudio,
                                   grading: ColorGrading = ColorGrading(),
                                   tones: ToneCurves = ToneCurves(),
                                   film: FilmTone = FilmTone(),
                                   effects: FilmEffects? = nil) async throws -> (stock: RefinedStock, version: StockVersion) {
        guard StockLibrary.stock(base) != nil else { throw LibraryError.unknownStock(base) }
        let version = StockVersion(stock: id, base: base, baseAmount: baseAmount, studio: studio, grading: grading, tones: tones, film: film, effects: effects)
        try storeStockVersion(version)
        let stock = RefinedStock(id: id, name: name, version: version.id, modified: newStamp())
        try storeRefinedStock(stock)
        await flushOutbox()
        return (stock, version)
    }

    /// Saves a refined stock's settings: a new version (unless they're its latest's), which its
    /// name then points at. Photos and presets stay on the version they have until updated.
    @discardableResult
    public func saveRefinedStock(_ id: UUID, base: String, baseAmount: Double, studio: ColorStudio,
                                 grading: ColorGrading = ColorGrading(),
                                 tones: ToneCurves = ToneCurves(),
                                 film: FilmTone = FilmTone(),
                                 effects: FilmEffects? = nil) async throws -> (stock: RefinedStock, version: StockVersion) {
        guard let stock = refinedStockRecords[id]?.stock, !stock.deleted else { throw LibraryError.unknownRefinedStock(id) }
        guard !stock.isReadOnly else { throw LibraryError.readOnly }
        guard StockLibrary.stock(base) != nil else { throw LibraryError.unknownStock(base) }
        let version = StockVersion(stock: id, base: base, baseAmount: baseAmount, studio: studio, grading: grading, tones: tones, film: film, effects: effects)
        guard version.id != stock.version else { return (stock, stockVersionRecords[version.id]?.version ?? version) }
        try storeStockVersion(version)
        var updated = stock
        updated.version = version.id
        updated.modified = newStamp(replacing: stock.modified)
        try storeRefinedStock(updated)
        await flushOutbox()
        return (updated, version)
    }

    /// Renames a refined stock (its versions are untouched).
    @discardableResult
    public func renameRefinedStock(_ id: UUID, to name: String) async throws -> RefinedStock {
        guard let stock = refinedStockRecords[id]?.stock, !stock.deleted else { throw LibraryError.unknownRefinedStock(id) }
        guard !stock.isReadOnly else { throw LibraryError.readOnly }
        guard stock.name != name else { return stock }
        var updated = stock
        updated.name = name
        updated.modified = newStamp(replacing: stock.modified)
        try storeRefinedStock(updated)
        await flushOutbox()
        return updated
    }

    /// Deletes a refined stock's name on every device, leaving a marker. Its versions stay, so
    /// the photos and presets on them render as before.
    public func deleteRefinedStock(_ id: UUID) async throws {
        guard let stock = refinedStockRecords[id]?.stock, !stock.deleted else { throw LibraryError.unknownRefinedStock(id) }
        // A newer app's name can't be written back: its marker is written as this app's.
        var marker = stock.isReadOnly
            ? RefinedStock(id: id, name: stock.name, version: stock.version, created: stock.created, modified: stock.modified)
            : stock
        marker.deleted = true
        marker.modified = newStamp(replacing: stock.modified)
        try storeRefinedStock(marker)
        await flushOutbox()
    }

    /// What saving `stock` asks to update: the live variants and presets on one of its versions
    /// other than its latest (the prompt's "200 photos and 2 presets").
    public func onOlderVersions(of stock: UUID) -> (variants: [VariantRef], presets: [UUID]) {
        guard let latest = refinedStockRecords[stock]?.stock.version else { return ([], []) }
        let older = { (s: EditSettings) in self.isOlderVersion(s, of: stock, latest: latest) }
        // The stock's other versions, as the columns name them.
        let versions = Set(stockVersionRecords.keys.filter { isOlderVersion($0, of: stock, latest: latest) })
        var variants: [VariantRef] = []
        for photo in versions.isEmpty ? [] : scanned(.onVersions(versions)) {
            for row in photo.variants where isOlderVersion(row.refinedVersion, of: stock, latest: latest) {
                variants.append(VariantRef(key: photo.key, id: row.id))
            }
        }
        let presets = presetRecords.values.map(\.preset).filter { !$0.deleted && older($0.edit.settings) }.map(\.id)
        return (variants, presets)
    }

    /// The update prompt's yes: every variant and preset on an older version of `stock` moved
    /// to its latest (their Auto baselines too), other settings untouched, in one `BatchEdit`
    /// that `undo` takes back. A read-only one (a newer app's) is skipped.
    public func updateToLatestVersion(of stock: UUID) async -> BatchEdit {
        guard let latest = refinedStockRecords[stock]?.stock.version else { return BatchEdit() }
        let move = { (s: EditSettings) -> EditSettings in
            guard self.isOlderVersion(s, of: stock, latest: latest) else { return s }
            var s = s
            s.stock = RefinedStocks.stockID(forVersion: latest)
            return s
        }
        let (refs, presets) = onOlderVersions(of: stock)
        let changes = refs.compactMap { ref -> VariantChange? in
            guard let v = variant(ref.id, of: ref.key) else { return nil }
            return VariantChange(key: ref.key, variant: ref.id, settings: move(v.settings), auto: .some(v.auto.map(move)),
                                 expected: BatchEdit.Recipe(v))
        }
        var edit = await apply(changes)
        for id in presets {
            guard let preset = presetRecords[id]?.preset else { continue }
            var moved = preset.edit
            moved.settings = move(moved.settings)
            moved.auto = moved.auto.map(move)
            do {
                let written = try await updatePreset(id, edit: moved)
                edit.presetWrites.append(.init(id: id, before: preset.edit, after: written.edit))
            } catch {
                edit.skipped.append((preset.name, error.localizedDescription))
            }
        }
        return edit
    }

    private func isOlderVersion(_ s: EditSettings, of stock: UUID, latest: String) -> Bool {
        isOlderVersion(s.refinedVersion, of: stock, latest: latest)
    }

    private func isOlderVersion(_ version: String?, of stock: UUID, latest: String) -> Bool {
        guard let version, version != latest else { return false }
        return stockVersionRecords[version]?.version.stock == stock
    }

    private func storeStockVersion(_ version: StockVersion) throws {
        guard stockVersionRecords[version.id] == nil else { return }
        let data = try encoder.encode(version)
        stockVersionRecords[version.id] = (version, data)
        RefinedStocks.shared.register(version)
        enqueue(Self.sharedKey, .writeShared(.stockVersion(version.id), data))
    }

    private func storeRefinedStock(_ stock: RefinedStock) throws {
        let data = try encoder.encode(stock)
        refinedStockRecords[stock.id] = (stock, data)
        RefinedStocks.shared.register(stock)
        enqueue(Self.sharedKey, .writeShared(stock.record, data))
    }

    /// Sends this device's index files of the months whose rows differ from what was last sent
    /// (`LibraryDatabase.indexMonthsToSend`), each built from the database as it goes. One
    /// that fails is still due at the next reconcile. Not in the outbox: the database already
    /// says what's due.
    private func sendIndexMonths() async {
        let database = database, device = device.id
        // The mirror cleared to be rebuilt (a migration) and not filled yet: every month would
        // go out empty, and other devices would drop this device's rows. Sent once it's filled.
        guard entries.isEmpty || (try? database.hasMirroredPhotos()) == true else { return }
        guard let due = try? await Task.detached(operation: { try database.indexMonthsToSend() }).value else { return }
        for (month, digest) in due {
            do {
                let data = try await Task.detached { try database.indexMonthFile(month) }.value
                try await store.writeShared(data, as: .indexMonth(device: device, month: month))
                try database.indexMonthSent(month, digest: digest)
            } catch {
                lastWriteError = error
                Self.log.error("Index file of \(month, privacy: .public) not sent: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Takes the index files the store reported into the database (not the catalog), off the
    /// library: they're big.
    private func adoptIndexFiles(_ shared: [SharedRecord: Data]) async {
        let files = shared.compactMap { record, data -> (SharedRecord, UUID, String, Data)? in
            guard case .indexMonth(let device, let month) = record else { return nil }
            return (record, device, month, data)
        }
        guard !files.isEmpty else { return }
        let database = database
        tally.indexRowsRead += await Task.detached {
            var changed = 0
            for (record, device, month, data) in files {
                do {
                    if let rows = try database.adoptIndexMonth(data, device: device, month: month) {
                        changed += rows
                    } else {
                        Self.log.error("Unreadable \(record, privacy: .public)")
                    }
                } catch {
                    Self.log.error("\(record, privacy: .public) not taken in: \(error.localizedDescription, privacy: .public)")
                }
            }
            return changed
        }.value
    }

    /// Takes a library-wide record as the store has it into the catalog, settled with the
    /// catalog's copy by `Stamp`. True when the catalog's copy changed.
    private func adoptShared(_ data: Data, record: SharedRecord) -> Bool {
        switch record {
        case .indexMonth:
            return false
        case .preset(let id):
            guard let theirs = try? decoder.decode(Preset.self, from: data), theirs.id == id else {
                Self.log.error("Unreadable \(record, privacy: .public)")
                return false
            }
            guard let winner = LibraryMerge.newer(theirs, data, than: presetRecords[id]) else { return false }
            presetRecords[id] = winner
            return true
        case .refinedStock(let id):
            guard let theirs = try? decoder.decode(RefinedStock.self, from: data), theirs.id == id else {
                Self.log.error("Unreadable \(record, privacy: .public)")
                return false
            }
            guard let winner = LibraryMerge.newer(theirs, data, than: refinedStockRecords[id]) else { return false }
            refinedStockRecords[id] = winner
            RefinedStocks.shared.register(winner.0)
            return true
        case .stockVersion(let id):
            // Never changes: the first readable copy is kept.
            guard stockVersionRecords[id] == nil else { return false }
            guard let version = try? decoder.decode(StockVersion.self, from: data), version.id == id else {
                Self.log.error("Unreadable \(record, privacy: .public)")
                return false
            }
            stockVersionRecords[id] = (version, data)
            RefinedStocks.shared.register(version)
            return true
        case .shuffleDay(let day):
            guard let theirs = try? decoder.decode(ShuffleDay.self, from: data), theirs.day == day else {
                Self.log.error("Unreadable \(record, privacy: .public)")
                return false
            }
            guard let winner = LibraryMerge.newer(theirs, data, than: shuffleDays[day]) else { return false }
            shuffleDays[day] = winner
            return true
        }
    }

    /// Refined stocks' versions came: the variants on them were shown on Standard until now, so
    /// their previews are made again.
    private func stockVersionsArrived(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for photo in scanned(.onVersions(ids)) {
            for row in photo.variants where row.refinedVersion.map(ids.contains) == true {
                let ref = VariantRef(key: photo.key, id: row.id)
                previewsDue.insert(ref)
                tally.changedVariants.append(ref)
            }
        }
    }

    // MARK: Storing records

    private func storeVariant(_ variant: Variant, key: String) throws {
        guard var entry = entries[key] else { throw LibraryError.unknownItem(key) }
        let data = try encoder.encode(variant)
        entry.variants[variant.id] = variant
        entry.variantData[variant.id] = data
        entries[key] = entry
        let ref = VariantRef(key: key, id: variant.id)
        if variant.deleted {
            previewsDue.remove(ref)
            removeFullPreview(fullPreviewURL(for: ref))
            try? FileManager.default.removeItem(at: previewURL(for: ref))
        } else {
            previewsDue.insert(ref)
            if mainVariant(of: key)?.id == variant.id { sharedPreviewsDue.insert(key) }
        }
        enqueue(key, .write(.variant(variant.id), data))
    }

    private func storeItem(_ item: LibraryPhotoItem) throws {
        guard var entry = entries[item.key] else { throw LibraryError.unknownItem(item.key) }
        guard !item.isReadOnly else { throw LibraryError.readOnly }
        let data = try encoder.encode(item)
        entry.item = item
        entry.itemData = data
        entries[item.key] = entry
        enqueue(item.key, .write(.item, data))
    }

    // MARK: Reconcile

    /// Brings in what changed in the store: settles each changed photo with the catalog's copy
    /// by `Stamp` (a store may report an older copy, its own echo of a write, say), removes
    /// photos deleted elsewhere, and tidies the staging folder. Throws
    /// `folderUnavailable` (catalog untouched) when the store can't be reached.
    /// `arrived`: told after each batch of photos a long catch-up takes in before it ends (the
    /// store hands them on as it reads them), with how many, so the Library can show them.
    @discardableResult
    public func reconcile(arrived: (@Sendable (Int) async -> Void)? = nil) async throws -> ReconcileReport {
        let started = Date()
        tally = ReconcileReport()
        await flushOutbox()
        // No catalog to start from (missing, or another version): the store reports everything
        // again, whatever it read before.
        if !catalogRead {
            try await store.forgetReads()
            catalogRead = true
            indexFilesRead = true
        }
        if !indexFilesRead {
            try await store.forgetSharedReads()
            indexFilesRead = true
        }
        let changes = try await store.changes(arriving: { [weak self] photos in
            await self?.ingestArrived(photos)
            await arrived?(photos.count)
        })
        tally.folders = changes.looked
        tally.filesRead = changes.recordsRead
        tally.conflictsResolved = changes.conflictsResolved
        tally.duplicateOriginalsRemoved = changes.duplicateOriginalsRemoved

        // Library-wide records first: a refined stock's version decides whether the variants on
        // it open read-only (`EditSettings.isFromNewerApp`). Versions before names.
        let shared = changes.shared.sorted { $0.key.isStockVersion && !$1.key.isStockVersion }
        for (record, data) in shared where adoptShared(data, record: record) {
            switch record {
            case .preset(let id): tally.changedPresets.append(id)
            case .refinedStock(let id): tally.changedRefinedStocks.append(id)
            case .stockVersion(let id): tally.arrivedStockVersions.append(id)
            case .shuffleDay(let day): tally.changedShuffleDays.append(day)
            case .indexMonth: break
            }
        }
        stockVersionsArrived(Set(tally.arrivedStockVersions))
        for stored in changes.changed { ingest(stored) }
        await adoptIndexFiles(changes.shared)
        // Only after this device's own files are taken in (a new database reads them again):
        // a month sent from a database still missing its rows would replace the store's file
        // with the few rows written since.
        await sendIndexMonths()
        for key in changes.removed {
            guard entries[key] != nil else { continue }
            // Kept again here, or edited, since: the outbox will put it back.
            if outbox.keys.contains(where: { $0.hasPrefix("\(key)/") }) { continue }
            entries[key] = nil
            previewsDue = previewsDue.filter { $0.key != key }
            sharedPreviewsDue.remove(key)
            removePreviews(of: key)
            try? FileManager.default.removeItem(at: measurementFolder(key))
            tally.removed.append(key)
        }

        // Originals this device hasn't seen yet: have they arrived?
        let unseen = Set(scanned(.originalNotSeen).map(\.key))
        for (key, item) in unseen.isEmpty ? [:] : scan({ try entries.items(unseen) }) ?? [:] {
            if await store.originalState(named: item.original.fileName, of: item).exists {
                entries[key]?.originalSeen = true
            }
        }
        await cleanStaging()
        do { try await save() } catch { Self.log.error("Catalog not saved: \(error.localizedDescription, privacy: .public)") }
        tally.duration = Date().timeIntervalSince(started)
        return tally
    }

    /// Removes staged originals the store has (stored, or staged longer than `stagingLimit`
    /// and in the store).
    public func cleanStaging() async {
        for staged in staging.all() {
            let waiting = outbox.values.contains {
                if case .putOriginal = $0.operation { return $0.key == staged.key }
                return false
            }
            guard let entry = entries[staged.key] else {
                if waiting { continue }
                // Kept, then deleted: nothing to upload.
                if pendingRemove(staged.key) != nil {
                    staging.remove(key: staged.key)
                    continue
                }
                // Not in the catalog (it wasn't saved before the app quit, say): the files go
                // only once the store says it has them.
                guard let data = staged.itemData, let item = try? decoder.decode(LibraryPhotoItem.self, from: data) else { continue }
                for file in staged.files where await store.originalState(named: file.lastPathComponent, of: item).isStored {
                    staging.remove(key: staged.key, fileName: file.lastPathComponent)
                }
                continue
            }
            let old = now().timeIntervalSince(staged.date) > stagingLimit
            for file in staged.files {
                let name = file.lastPathComponent
                guard !hasPending(staged.key, .putOriginal(fileName: name)) else { continue }
                let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? -1
                let state = await store.originalState(named: name, of: entry.item)
                guard state.exists, state.size == size else { continue }
                if state.isStored || old { staging.remove(key: staged.key, fileName: name); entries.touch(staged.key) }
            }
        }
    }

    /// Takes a photo as the store has it into the catalog, settling each record with the
    /// catalog's copy by `Stamp` (the outbox sends this device's pending writes). A photo
    /// deleted here and not yet removed from the store is left out.
    /// Photos handed on before the store's pass ends; they come again in its result, and
    /// taking the same one twice changes nothing.
    private func ingestArrived(_ photos: [StoredPhoto]) {
        for stored in photos { ingest(stored) }
    }

    private func ingest(_ stored: StoredPhoto) {
        let key = stored.item.key
        guard pendingRemove(key) == nil else { return }
        let old = entries[key]

        var item = stored.item, itemData = stored.itemData
        if let old, old.itemData != itemData {
            let picked = LibraryMerge.pickItem([(old.item, old.itemData), (item, itemData)])
            item = picked.item
            itemData = picked.data
        }

        var variants: [UUID: Variant] = [:]
        var variantData: [UUID: Data] = [:]
        for (id, data) in stored.variants {
            guard let variant = try? decoder.decode(Variant.self, from: data) else {
                Self.log.error("Unreadable variant \(id, privacy: .public) of \(key, privacy: .public)")
                continue
            }
            var candidate = LibraryMerge.Candidate(variant: variant, data: data)
            if let old, let ours = old.variants[id], let oursData = old.variantData[id], oursData != data {
                candidate = LibraryMerge.merge([candidate, LibraryMerge.Candidate(variant: ours, data: oursData)])
            }
            variants[id] = candidate.variant
            variantData[id] = candidate.data
        }
        if let old {
            // Made here and not sent yet.
            for (id, variant) in old.variants where variants[id] == nil && hasPending(key, .write(.variant(id), Data())) {
                variants[id] = variant
                variantData[id] = old.variantData[id]
            }
        }

        let entry = Entry(item: item, itemData: itemData, variants: variants, variantData: variantData,
                          previewTag: stored.previewTag, smallPreviewTag: stored.smallPreviewTag, originalSeen: old?.originalSeen ?? false,
                          firstSeen: old?.firstSeen ?? now(), variantPreviews: stored.variantPreviews)
        entries[key] = entry
        if let old, old.item.measurements != entry.item.measurements { masksChanged(key) }
        if let old {
            // Only the variants with the removals whose masks came.
            let was = old.item.removalMeasurements ?? [:]
            for (slot, file) in entry.item.removalMeasurements ?? [:] where was[slot] != file {
                masksChanged(key, removed: Self.removals(inSlot: slot))
            }
        }

        var changed = false
        for (id, variant) in entry.variants where old?.variants[id] != variant {
            changed = true
            let ref = VariantRef(key: key, id: id)
            if variant.deleted {
                previewsDue.remove(ref)
            } else {
                previewsDue.insert(ref)
                tally.changedVariants.append(ref)
            }
        }
        if let old {
            if changed || old.item != entry.item || old.variants.count != entry.variants.count {
                tally.updated.append(key)
            }
            if let tag = entry.previewTag, old.previewTag != tag { tally.previewsChanged.append(key) }
        } else {
            tally.added.append(key)
            if entry.previewTag != nil { tally.previewsChanged.append(key) }
        }
    }

    // MARK: Catalog types

    struct Entry {
        var item: LibraryPhotoItem
        /// The records' bytes as in the store, so a newer app's record is kept exactly.
        var itemData: Data
        var variants: [UUID: Variant]
        var variantData: [UUID: Data]
        var previewTag: String?
        /// The store's small copy of the shared preview (`StoredPhoto.smallPreviewTag`).
        var smallPreviewTag: String? = nil
        /// This device has seen the original in the store (or kept it).
        var originalSeen: Bool
        /// When this device first had the record.
        var firstSeen: Date
        /// Variants whose own preview the store has, and the recipe each was made from.
        var variantPreviews: [UUID: String] = [:]
    }

    struct StoredEntry: Codable {

        var itemData: Data
        var variantData: [String: Data]
        var previewTag: String?
        var originalSeen: Bool
        var firstSeen: Date
        /// Added later, so optional.
        var variantPreviews: [String: String]?
        var smallPreviewTag: String?
    }

    /// `catalog.plist`, before the catalog moved into the database; still the shape it's read in.
    struct StoredCatalog: Codable {
        static let currentVersion = 2
        var version = currentVersion
        var entries: [StoredEntry]
        /// Added after version 2 shipped, so optional.
        var sharedPreviewsDue: [String]?
        /// The presets' records, as in the store. Added later, so optional.
        var presets: [Data]?
        /// Refined stocks' names and versions, as in the store. Added later, so optional.
        var refinedStocks: [Data]?
        var stockVersions: [Data]?
        /// Photos the database hadn't caught up with (`EntryTable.due`). Added later, so optional.
        var mirrorDue: [String]?
    }

    struct OutboxEntry: Codable {
        enum Operation: Codable {
            case write(RecordName, Data)
            case putOriginal(fileName: String)
            case putPreview(Data)
            /// A variant's own preview, for its recipe as `version`.
            case putVariantPreview(variant: UUID, version: String, data: Data)
            /// A measurement file of the photo (`PhotoMeasurements`' record, a mask), by name.
            case putMeasurementFile(name: String, data: Data)
            case remove(itemData: Data)
            /// A library-wide record (a preset), queued under `LightsmithLibrary.sharedKey`.
            case writeShared(SharedRecord, Data)
        }
        var sequence: Int
        var key: String
        /// The photo's item when it was queued, so the store can file the write even if the
        /// catalog wasn't saved before the app quit.
        var item: Data?
        var operation: Operation

        /// One pending write per slot: a newer write to the same record replaces the older.
        var slot: String { Self.slot(key: key, operation: operation) }

        static func slot(key: String, operation: Operation) -> String {
            switch operation {
            case .write(let record, _): return "\(key)/\(record)"
            case .putOriginal(let fileName): return "\(key)/original/\(fileName)"
            case .putPreview: return "\(key)/preview"
            case .putVariantPreview(let variant, _, _): return "\(key)/preview/\(variant)"
            case .putMeasurementFile(let name, _): return "\(key)/measurement/\(name)"
            case .remove: return "\(key)/remove"
            case .writeShared(let record, _): return "\(key)/\(record)"
            }
        }
    }
}

extension LightsmithLibrary {
    /// How the catalog encodes entries (`StoredEntry`): a binary plist.
    static func entryEncoder() -> PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }
}

extension LightsmithLibrary.Entry {
    /// The variants in the order they were made; tombstones only if asked.
    func sortedVariants(includingDeleted: Bool = false) -> [Variant] {
        variants.values.filter { includingDeleted || !$0.deleted }
            .sorted { $0.created != $1.created ? $0.created < $1.created : $0.id.uuidString < $1.id.uuidString }
    }

    var liveVariants: [Variant] { sortedVariants() }

    /// The main variant, or the first live one if the main was deleted elsewhere or hasn't
    /// arrived yet.
    var liveMain: Variant? {
        if let main = variants[item.mainVariant], !main.deleted { return main }
        return liveVariants.first
    }

    /// An entry as the catalog stored it; nil if its photo's record doesn't read (a variant
    /// that doesn't is left out).
    init?(_ stored: LightsmithLibrary.StoredEntry, decoder: JSONDecoder) {
        guard let item = try? decoder.decode(LibraryPhotoItem.self, from: stored.itemData) else { return nil }
        var variants: [UUID: Variant] = [:]
        var variantData: [UUID: Data] = [:]
        for (id, data) in stored.variantData {
            if let uuid = UUID(uuidString: id), let variant = try? decoder.decode(Variant.self, from: data) {
                variants[uuid] = variant
                variantData[uuid] = data
            }
        }
        var previews: [UUID: String] = [:]
        for (id, version) in stored.variantPreviews ?? [:] { if let uuid = UUID(uuidString: id) { previews[uuid] = version } }
        self.init(item: item, itemData: stored.itemData, variants: variants, variantData: variantData,
                  previewTag: stored.previewTag, smallPreviewTag: stored.smallPreviewTag, originalSeen: stored.originalSeen,
                  firstSeen: stored.firstSeen, variantPreviews: previews)
    }
}

extension LightsmithLibrary.StoredEntry {
    /// An entry as the catalog stores it.
    init(_ entry: LightsmithLibrary.Entry) {
        self.init(itemData: entry.itemData,
                  variantData: Dictionary(uniqueKeysWithValues: entry.variantData.map { ($0.key.uuidString, $0.value) }),
                  previewTag: entry.previewTag, originalSeen: entry.originalSeen, firstSeen: entry.firstSeen,
                  variantPreviews: Dictionary(uniqueKeysWithValues: entry.variantPreviews.map { ($0.key.uuidString, $0.value) }),
                  smallPreviewTag: entry.smallPreviewTag)
    }
}
