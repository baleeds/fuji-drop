import Foundation
import os

/// One variant of one keeper.
public struct VariantRef: Hashable, Sendable {
    public var key: String
    public var id: UUID

    public init(key: String, id: UUID) {
        self.key = key
        self.id = id
    }
}

/// Where a keeper's original is, as the viewer's info line shows it (plan: "Original status").
/// The Library-wide "folder unavailable" state is `LibraryError.folderUnavailable` from
/// `reconcile()`.
public enum OriginalStatus: Sendable, Equatable {
    /// On this device: everything works.
    case onDevice
    /// In the provider's cloud, not downloaded: editing and full-size export download it first.
    case inCloud
    /// Kept here and copied into the folder, but the provider hasn't uploaded it yet; the
    /// staged copy is used meanwhile.
    case waitingToUpload
    /// The record synced before the original, which is still on its way from another device.
    case notArrivedYet
    /// Gone or renamed: view, preview-size export, edit on the preview, Find original….
    case missing
}

/// What `keep` stores for a new keeper.
public struct KeepRequest: Sendable {
    /// `Shot.key`: name + size, the same on every device.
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
    /// The main variant's preview for the folder (`preview.heic`), if already rendered.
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
    /// `.keepers` folders listed, and record files read from the folder (the rest came from
    /// the catalog, unchanged).
    public var folders = 0
    public var filesRead = 0
    public var added: [String] = []
    public var updated: [String] = []
    public var removed: [String] = []
    /// Variants that changed elsewhere (their local previews are due again).
    public var changedVariants: [VariantRef] = []
    /// Keepers whose shared `preview.heic` changed.
    public var previewsChanged: [String] = []
    /// Provider conflict copies and iCloud conflict versions merged and removed.
    public var conflictsResolved = 0
    /// Second copies of originals ("DSCF1234 (1).RAF") removed.
    public var duplicateOriginalsRemoved = 0
    public var duration: TimeInterval = 0
}

/// Renders a variant's preview (~1920 px HEIC). The app supplies it, since the edit render
/// lives with the editor; the library only tracks which previews are due.
public protocol LibraryPreviewRendering: Sendable {
    /// `original` is nil when it isn't on this device; render from the base preview then.
    func preview(of variant: Variant, item: LibraryItem, original: URL?) async throws -> Data
}

/// The library on this device (docs/KEEPERS-LIBRARY-PLAN.md): a catalog that caches the
/// folder, the outbox of writes not yet in it, and reconcile, which brings in what other
/// devices wrote.
///
/// The folder is the truth. Every change lands in the catalog and the outbox first, then
/// goes to the folder; offline, the outbox drains later (`flushOutbox`). `reconcile()` lists
/// the folder, reads only the records whose files changed, and settles disagreements the same
/// way on every device: the newest `Stamp` wins, export histories are merged, and provider
/// conflict copies are folded in and deleted.
///
/// Local layout (`catalogDirectory`, normally `Application Support/Library/`):
/// `catalog.plist` (index and copies of the records), `Outbox/`, `Staging/` (excluded from
/// backup), `Previews/`.
public actor KeepersLibrary {
    public nonisolated let folder: LibraryFolder
    public nonisolated let device: DeviceID
    public nonisolated let catalogDirectory: URL

    /// How long a record's original may take to arrive from another device before it counts
    /// as missing.
    public var arrivalGrace: TimeInterval = 14 * 24 * 3600
    /// How long a staged original is kept when the provider never says it's uploaded.
    public var stagingLimit: TimeInterval = 7 * 24 * 3600

    /// Variants whose local preview needs rendering: changed here, or arrived from elsewhere.
    public private(set) var previewsDue: Set<VariantRef> = []
    /// Keepers whose shared `preview.heic` this device should write: only the device that
    /// changed the main variant writes it.
    public private(set) var folderPreviewsDue: Set<String> = []
    /// The last error writing to the folder (the outbox keeps the write).
    public private(set) var lastWriteError: Error?

    private let now: @Sendable () -> Date
    private let staging: LibraryStaging
    private let encoder = LibraryCoding.encoder()
    private let decoder = LibraryCoding.decoder()

    private var entries: [String: Entry] = [:]
    private var keyByLocation: [String: String] = [:]
    private var outbox: [String: OutboxEntry] = [:]
    private var nextSequence = 1
    /// What the reconcile under way has found (`reconcile()` returns it).
    private var tally = ReconcileReport()

    static let log = Logger(subsystem: "FujiDropKit", category: "Library")

    /// Opens the catalog in `catalogDirectory` (made if needed) for `folder`. Reads only the
    /// local catalog; call `reconcile()` to bring in the folder.
    public init(folder: LibraryFolder, catalogDirectory: URL, device: DeviceID,
                now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.folder = folder
        self.catalogDirectory = catalogDirectory
        self.device = device
        self.now = now
        let fm = FileManager.default
        try fm.createDirectory(at: catalogDirectory.appendingPathComponent("Outbox"), withIntermediateDirectories: true)
        staging = LibraryStaging(directory: catalogDirectory.appendingPathComponent("Staging"))
        let loaded = Self.loadCatalog(catalogDirectory.appendingPathComponent("catalog.plist"))
        entries = loaded
        keyByLocation = Dictionary(loaded.map { ($0.value.location, $0.key) }, uniquingKeysWith: { a, _ in a })
        let pending = Self.loadOutbox(catalogDirectory.appendingPathComponent("Outbox"))
        outbox = pending
        nextSequence = (pending.values.map(\.sequence).max() ?? 0) + 1
    }

    // MARK: Reading

    /// Every kept key: "kept anywhere counts" for culling.
    public var keys: Set<String> { Set(entries.keys) }

    public var count: Int { entries.count }

    /// Keepers by capture date.
    public var items: [LibraryItem] {
        entries.values.map(\.item).sorted { ($0.captureDate ?? .distantPast, $0.key) < ($1.captureDate ?? .distantPast, $1.key) }
    }

    public func item(_ key: String) -> LibraryItem? { entries[key]?.item }

    /// The keeper's variants in the order they were made; tombstones only if asked.
    public func variants(of key: String, includingDeleted: Bool = false) -> [Variant] {
        guard let entry = entries[key] else { return [] }
        return entry.variants.values.filter { includingDeleted || !$0.deleted }
            .sorted { ($0.created, $0.id.uuidString) < ($1.created, $1.id.uuidString) }
    }

    public func variant(_ id: UUID, of key: String) -> Variant? { entries[key]?.variants[id] }

    /// The main variant, or the first live one if the main was deleted elsewhere or hasn't
    /// arrived yet.
    public func mainVariant(of key: String) -> Variant? {
        guard let entry = entries[key] else { return nil }
        if let main = entry.variants[entry.item.mainVariant], !main.deleted { return main }
        return variants(of: key).first
    }

    /// None, ✓ or ● for the variant's status dot.
    public func exportState(of key: String, variant id: UUID) -> ExportState {
        entries[key]?.variants[id]?.exportState ?? .never
    }

    /// Writes not yet in the folder.
    public var pendingWriteCount: Int { outbox.count }

    /// Originals kept here that the provider hasn't confirmed uploading
    /// ("3 originals waiting to upload").
    public var originalsWaitingToUpload: Int {
        staging.all().reduce(0) { $0 + $1.files.count }
    }

    /// The original to read: the staged copy while it's uploading, else the folder's (which a
    /// coordinated read downloads if needed).
    public func originalURL(of key: String) -> URL? {
        guard let entry = entries[key] else { return nil }
        let name = entry.item.original.fileName
        if staging.has(key: key, fileName: name) { return staging.url(key: key, fileName: name) }
        return folder.url("\(entry.day)/\(name)")
    }

    public func originalStatus(of key: String) -> OriginalStatus {
        guard var entry = entries[key] else { return .missing }
        let name = entry.item.original.fileName
        let state = folder.fileSystem.state(of: folder.url("\(entry.day)/\(name)"))
        if staging.has(key: key, fileName: name), !(state.exists && state.isUploaded) { return .waitingToUpload }
        if state.exists {
            if !entry.originalSeen {
                entry.originalSeen = true
                entries[key] = entry
            }
            return state.isDownloaded ? .onDevice : .inCloud
        }
        // Never seen here and the record is recent: still coming from the device that kept it.
        if !entry.originalSeen, now().timeIntervalSince(entry.firstSeen) < arrivalGrace { return .notArrivedYet }
        return .missing
    }

    // MARK: Keeping

    /// Keeps a frame: stages the original, then writes it and its records into the folder.
    /// Idempotent by key: a key already in the catalog, or with an `item.json` already in the
    /// folder (kept on another device), is adopted as it is, with no new variant.
    @discardableResult
    public func keep(_ request: KeepRequest) throws -> LibraryItem {
        if let existing = entries[request.key] { return existing.item }
        let fs = folder.fileSystem
        let day = LibraryFolder.dayFolder(for: request.captureDate ?? now())
        let ext = request.original.pathExtension
        // A free name: "DSCF1234", else "DSCF1234-2"… when another frame has it (a second
        // camera, or the counter wrapped).
        var name = request.name
        var attempt = 1
        while true {
            let location = "\(day)/\(name).\(LibraryFolder.keepersExtension)"
            let itemURL = folder.url("\(location)/\(LibraryFolder.itemFileName)")
            if keyByLocation[location] == nil, fs.exists(itemURL) {
                if let data = try? fs.read(itemURL), let item = try? decoder.decode(LibraryItem.self, from: data),
                   item.key == request.key {
                    // Kept on another device and synced: adopt it.
                    if let result = readFolder(location, files: (try? fs.list(folder.url(location))) ?? []) {
                        apply(result)
                    }
                    if let adopted = entries[request.key] { return adopted.item }
                }
            } else if keyByLocation[location] == nil, !fs.exists(folder.url("\(day)/\(name).\(ext)")) {
                break
            }
            attempt += 1
            name = "\(request.name)-\(attempt)"
        }

        let location = "\(day)/\(name).\(LibraryFolder.keepersExtension)"
        let stamp = Stamp(date: now(), device: device)
        let originalName = ext.isEmpty ? name : "\(name).\(ext)"
        var rawName = request.keptRAF.map { "\(name).\($0.pathExtension)" }
        if rawName == originalName { rawName = "\(name)-raw.\(request.keptRAF!.pathExtension)" }
        let size = ((try? FileManager.default.attributesOfItem(atPath: request.original.path))?[.size] as? NSNumber)?.int64Value ?? 0

        // Staged first, so the frame is safe on this device whatever the folder does.
        try staging.stage(request.original, key: request.key, as: originalName)
        if let raf = request.keptRAF, let rawName { try staging.stage(raf, key: request.key, as: rawName) }

        let variant = Variant(name: request.variantName, settings: request.settings, modified: stamp)
        let item = LibraryItem(key: request.key, name: name, captureDate: request.captureDate, moment: request.moment,
                               original: Original(fileName: originalName, kind: request.kind, size: size, keptRAF: rawName),
                               mainVariant: variant.id, modified: stamp)
        entries[request.key] = Entry(location: location, item: item, variants: [:], records: [:],
                                     originalSeen: true, firstSeen: now())
        keyByLocation[location] = request.key

        // Originals before records, so another device rarely sees a record without its file.
        enqueue("\(day)/\(originalName)", .copyStaged(key: request.key, fileName: originalName))
        if let rawName { enqueue("\(day)/\(rawName)", .copyStaged(key: request.key, fileName: rawName)) }
        try storeVariant(variant, key: request.key)
        try storeItem(item)
        if let preview = request.preview {
            enqueue("\(location)/\(LibraryFolder.previewFileName)", .write(preview))
            folderPreviewsDue.remove(request.key)
        }
        flushOutbox()
        return item
    }

    /// Removes the keeper from the folder (original, kept RAF and `.keepers`), so it's gone on
    /// every device, and its local previews. Exports already made aren't touched.
    public func deleteKeeper(_ key: String) throws {
        guard let entry = entries[key] else { throw LibraryError.unknownItem(key) }
        // Pending writes for it would bring it back.
        let originals = [entry.item.original.fileName, entry.item.original.keptRAF].compactMap { $0 }.map { "\(entry.day)/\($0)" }
        for path in outbox.keys where path.hasPrefix(entry.location + "/") || originals.contains(path) {
            dropOutbox(path)
        }
        enqueue(entry.location, .remove)
        for path in originals { enqueue(path, .remove) }
        staging.remove(key: key)
        try? FileManager.default.removeItem(at: previewFolder(key))
        entries[key] = nil
        keyByLocation[entry.location] = nil
        previewsDue = previewsDue.filter { $0.key != key }
        folderPreviewsDue.remove(key)
        flushOutbox()
    }

    // MARK: Variants

    /// A new variant (Duplicate as variant).
    @discardableResult
    public func createVariant(of key: String, name: String, settings: EditSettings) throws -> Variant {
        guard entries[key] != nil else { throw LibraryError.unknownItem(key) }
        let variant = Variant(name: name, settings: settings, modified: Stamp(date: now(), device: device))
        try storeVariant(variant, key: key)
        flushOutbox()
        return variant
    }

    /// Changes a variant's recipe or name (autosave). Nothing is written if nothing changed.
    @discardableResult
    public func updateVariant(_ id: UUID, of key: String, name: String? = nil, settings: EditSettings? = nil) throws -> Variant {
        guard var variant = entries[key]?.variants[id], !variant.deleted else { throw LibraryError.unknownVariant(id) }
        guard !variant.isReadOnly else { throw LibraryError.readOnly }
        let newName = name ?? variant.name, newSettings = settings ?? variant.settings
        guard newName != variant.name || newSettings != variant.settings else { return variant }
        variant.name = newName
        variant.settings = newSettings
        variant.modified = Stamp(date: now(), device: device)
        try storeVariant(variant, key: key)
        flushOutbox()
        return variant
    }

    /// Deletes a variant, leaving a tombstone so a sync doesn't bring it back. The last live
    /// variant can't go (delete the keeper instead); deleting the main makes the first
    /// remaining one main.
    public func deleteVariant(_ id: UUID, of key: String) throws {
        guard let entry = entries[key], let variant = entry.variants[id], !variant.deleted else {
            throw LibraryError.unknownVariant(id)
        }
        let rest = variants(of: key).filter { $0.id != id }
        guard let first = rest.first else { throw LibraryError.lastVariant }
        let stamp = Stamp(date: now(), device: device)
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
            folderPreviewsDue.insert(key)
        }
        flushOutbox()
    }

    /// Make main: the variant the feeds show and whose preview is the shared one.
    public func setMainVariant(_ id: UUID, of key: String) throws {
        guard var item = entries[key]?.item else { throw LibraryError.unknownItem(key) }
        guard let variant = entries[key]?.variants[id], !variant.deleted else { throw LibraryError.unknownVariant(id) }
        guard item.mainVariant != id else { return }
        guard !item.isReadOnly else { throw LibraryError.readOnly }
        item.mainVariant = id
        item.modified = Stamp(date: now(), device: device)
        try storeItem(item)
        folderPreviewsDue.insert(key)
        flushOutbox()
    }

    /// Records an export of the variant as it is now (✓ until it changes, then ●).
    ///
    /// The variant's stamp isn't moved: an export isn't an edit, so it mustn't beat an edit
    /// made meanwhile on another device. Export histories are merged instead (`merge`).
    @discardableResult
    public func recordExport(of key: String, variant id: UUID, destination: Destination,
                             preset: ExportPreset) throws -> ExportRecord {
        guard var variant = entries[key]?.variants[id], !variant.deleted else { throw LibraryError.unknownVariant(id) }
        guard !variant.isReadOnly else { throw LibraryError.readOnly }
        let record = ExportRecord(date: now(), device: device, destination: destination, preset: preset,
                                  settingsHash: variant.settingsHash)
        variant.exports.append(record)
        variant.exports.sort(by: Self.exportOrder)
        try storeVariant(variant, key: key)
        flushOutbox()
        return record
    }

    // MARK: Previews

    public func previewURL(for ref: VariantRef) -> URL {
        previewFolder(ref.key).appendingPathComponent("\(ref.id.uuidString).heic")
    }

    /// Stores a rendered preview locally and, if this device owes the folder its shared
    /// preview and this is the main variant, writes `preview.heic` too.
    public func storePreview(_ data: Data, for ref: VariantRef) throws {
        let url = previewURL(for: ref)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        previewsDue.remove(ref)
        if folderPreviewsDue.contains(ref.key), mainVariant(of: ref.key)?.id == ref.id, let entry = entries[ref.key] {
            folderPreviewsDue.remove(ref.key)
            enqueue("\(entry.location)/\(LibraryFolder.previewFileName)", .write(data))
            flushOutbox()
        }
    }

    /// Renders every due preview with `renderer`, one at a time.
    public func renderDuePreviews(with renderer: LibraryPreviewRendering) async {
        for ref in previewsDue {
            guard let item = entries[ref.key]?.item, let variant = entries[ref.key]?.variants[ref.id], !variant.deleted else {
                previewsDue.remove(ref)
                continue
            }
            let original = originalStatus(of: ref.key) == .missing ? nil : originalURL(of: ref.key)
            do {
                let data = try await renderer.preview(of: variant, item: item, original: original)
                // The variant may have changed while rendering; then it's still due.
                if entries[ref.key]?.variants[ref.id] == variant { try storePreview(data, for: ref) }
            } catch {
                Self.log.error("Preview for \(ref.key, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func previewFolder(_ key: String) -> URL {
        catalogDirectory.appendingPathComponent("Previews").appendingPathComponent(LibraryCoding.digest(key))
    }

    // MARK: Saving the catalog

    /// Writes the catalog. Losing it costs only a fuller reconcile (the folder and the outbox
    /// hold everything), so it's saved after reconcile and when the app asks (going to the
    /// background), not after every change.
    public func save() throws {
        let stored = StoredCatalog(entries: entries.values.map {
            StoredEntry(location: $0.location, records: $0.records, originalSeen: $0.originalSeen, firstSeen: $0.firstSeen)
        })
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(stored).write(to: catalogDirectory.appendingPathComponent("catalog.plist"), options: .atomic)
    }

    private static func loadCatalog(_ url: URL) -> [String: Entry] {
        guard let data = try? Data(contentsOf: url),
              let stored = try? PropertyListDecoder().decode(StoredCatalog.self, from: data) else { return [:] }
        let decoder = LibraryCoding.decoder()
        var entries: [String: Entry] = [:]
        for s in stored.entries {
            guard let itemData = s.records[LibraryFolder.itemFileName]?.data,
                  let item = try? decoder.decode(LibraryItem.self, from: itemData) else { continue }
            var variants: [UUID: Variant] = [:]
            for (name, record) in s.records where LibraryFolder.isVariantFile(name) {
                if let data = record.data, let variant = try? decoder.decode(Variant.self, from: data) {
                    variants[variant.id] = variant
                }
            }
            entries[item.key] = Entry(location: s.location, item: item, variants: variants, records: s.records,
                                      originalSeen: s.originalSeen, firstSeen: s.firstSeen)
        }
        return entries
    }

    // MARK: Outbox

    /// Tries every pending write, oldest first; what fails stays for next time. Returns how
    /// many are left.
    @discardableResult
    public func flushOutbox() -> Int {
        for pending in outbox.values.sorted(by: { $0.sequence < $1.sequence }) {
            do {
                try perform(pending)
                if outbox[pending.path]?.sequence == pending.sequence { dropOutbox(pending.path) }
            } catch {
                lastWriteError = error
                Self.log.error("Write to \(pending.path, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if outbox.isEmpty { lastWriteError = nil }
        return outbox.count
    }

    private func enqueue(_ path: String, _ operation: OutboxEntry.Operation) {
        let entry = OutboxEntry(sequence: nextSequence, path: path, operation: operation)
        nextSequence += 1
        outbox[path] = entry
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(entry).write(to: outboxURL(path), options: .atomic)
        } catch {
            Self.log.error("Outbox entry for \(path, privacy: .public) not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func dropOutbox(_ path: String) {
        outbox[path] = nil
        try? FileManager.default.removeItem(at: outboxURL(path))
    }

    private func outboxURL(_ path: String) -> URL {
        catalogDirectory.appendingPathComponent("Outbox").appendingPathComponent("\(LibraryCoding.digest(path)).plist")
    }

    private static func loadOutbox(_ directory: URL) -> [String: OutboxEntry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var outbox: [String: OutboxEntry] = [:]
        for file in files where file.pathExtension == "plist" {
            guard let data = try? Data(contentsOf: file),
                  let entry = try? PropertyListDecoder().decode(OutboxEntry.self, from: data) else { continue }
            if let other = outbox[entry.path], other.sequence > entry.sequence { continue }
            outbox[entry.path] = entry
        }
        return outbox
    }

    private func perform(_ pending: OutboxEntry) throws {
        let fs = folder.fileSystem
        let url = folder.url(pending.path)
        switch pending.operation {
        case .write(let ours):
            let name = url.lastPathComponent
            guard name == LibraryFolder.itemFileName || LibraryFolder.isVariantFile(name), fs.exists(url) else {
                try fs.write(ours, to: url)
                adopt(ours, path: pending.path)
                return
            }
            // Something is there already: another device may have written since. Settle it
            // as reconcile would, so this write never undoes a newer one.
            let theirs = try fs.read(url)
            let settled = settle(ours: ours, theirs: theirs, name: name)
            if settled != theirs { try fs.write(settled, to: url) }
            adopt(settled, path: pending.path)
        case .copyStaged(let key, let fileName):
            let source = staging.url(key: key, fileName: fileName)
            guard FileManager.default.fileExists(atPath: source.path) else { return }
            let size = ((try? FileManager.default.attributesOfItem(atPath: source.path))?[.size] as? NSNumber)?.int64Value ?? -1
            let state = fs.state(of: url)
            // The same frame kept on another device and synced already: one copy is enough.
            if !(state.exists && state.size == size) { try fs.copy(source, to: url) }
            if !fs.state(of: url).isUbiquitous { staging.remove(key: key, fileName: fileName) }
        case .remove:
            try fs.remove(url)
        }
    }

    /// The record to keep when ours meets theirs at the same path.
    private func settle(ours: Data, theirs: Data, name: String) -> Data {
        guard ours != theirs else { return theirs }
        if name == LibraryFolder.itemFileName {
            guard let a = try? decoder.decode(LibraryItem.self, from: ours) else { return theirs }
            guard let b = try? decoder.decode(LibraryItem.self, from: theirs) else { return ours }
            return pickItem([(a, ours), (b, theirs)]).data
        }
        guard let a = try? decoder.decode(Variant.self, from: ours) else { return theirs }
        guard let b = try? decoder.decode(Variant.self, from: theirs) else { return ours }
        return merge([Candidate(variant: a, data: ours), Candidate(variant: b, data: theirs)]).data
    }

    /// Takes a record that's now in the folder into the catalog.
    private func adopt(_ data: Data, path: String) {
        let location = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard let key = keyByLocation[location], var entry = entries[key] else { return }
        if name == LibraryFolder.itemFileName {
            if let item = try? decoder.decode(LibraryItem.self, from: data), item.key == key { entry.item = item }
        } else if LibraryFolder.isVariantFile(name) {
            if let variant = try? decoder.decode(Variant.self, from: data) {
                if entry.variants[variant.id] != variant, !variant.deleted { previewsDue.insert(VariantRef(key: key, id: variant.id)) }
                entry.variants[variant.id] = variant
            }
        }
        let modified = folder.fileSystem.state(of: folder.url(path)).modified
        entry.records[name] = Record(data: name == LibraryFolder.previewFileName ? nil : data, modified: modified)
        entries[key] = entry
    }

    // MARK: Storing records

    private func storeVariant(_ variant: Variant, key: String) throws {
        guard var entry = entries[key] else { throw LibraryError.unknownItem(key) }
        let data = try encoder.encode(variant)
        let name = LibraryFolder.variantFileName(variant.id)
        entry.variants[variant.id] = variant
        entry.records[name] = Record(data: data, modified: entry.records[name]?.modified)
        entries[key] = entry
        let ref = VariantRef(key: key, id: variant.id)
        if variant.deleted {
            previewsDue.remove(ref)
            try? FileManager.default.removeItem(at: previewURL(for: ref))
        } else {
            previewsDue.insert(ref)
            if mainVariant(of: key)?.id == variant.id { folderPreviewsDue.insert(key) }
        }
        enqueue("\(entry.location)/\(name)", .write(data))
    }

    private func storeItem(_ item: LibraryItem) throws {
        guard var entry = entries[item.key] else { throw LibraryError.unknownItem(item.key) }
        guard !item.isReadOnly else { throw LibraryError.readOnly }
        let data = try encoder.encode(item)
        entry.item = item
        entry.records[LibraryFolder.itemFileName] = Record(data: data, modified: entry.records[LibraryFolder.itemFileName]?.modified)
        entries[item.key] = entry
        enqueue("\(entry.location)/\(LibraryFolder.itemFileName)", .write(data))
    }

    // MARK: Merging

    struct Candidate {
        var variant: Variant
        var data: Data
    }

    static func exportOrder(_ a: ExportRecord, _ b: ExportRecord) -> Bool {
        (a.date, a.device.id.uuidString) < (b.date, b.device.id.uuidString)
    }

    /// One variant from several copies of it: the newest wins, and the export histories are
    /// merged, so an export on one device survives an edit on another. A newer app's recipe
    /// wins over any this app wrote, and is kept byte for byte.
    private func merge(_ candidates: [Candidate]) -> Candidate {
        let readOnly = candidates.filter(\.variant.isReadOnly)
        if let newest = readOnly.max(by: { $0.variant.modified < $1.variant.modified }) { return newest }
        guard let winner = candidates.max(by: { $0.variant.modified < $1.variant.modified }) else {
            preconditionFailure("merge needs a candidate")
        }
        var seen = Set<ExportRecord>()
        var exports: [ExportRecord] = []
        for candidate in candidates {
            for record in candidate.variant.exports where seen.insert(record).inserted { exports.append(record) }
        }
        exports.sort(by: Self.exportOrder)
        guard exports != winner.variant.exports else { return winner }
        var merged = winner.variant
        merged.exports = exports
        guard let data = try? encoder.encode(merged) else { return winner }
        return Candidate(variant: merged, data: data)
    }

    /// One item from several copies: a newer app's wins, else the newest.
    private func pickItem(_ candidates: [(item: LibraryItem, data: Data)]) -> (item: LibraryItem, data: Data) {
        let readOnly = candidates.filter(\.item.isReadOnly)
        let pool = readOnly.isEmpty ? candidates : readOnly
        guard let winner = pool.max(by: { $0.item.modified < $1.item.modified }) else { preconditionFailure("pickItem needs a candidate") }
        return winner
    }

    // MARK: Reconcile

    /// Brings in what changed in the folder: lists every `.keepers` folder, reads the records
    /// whose files changed, settles conflicts (newest wins, conflict copies merged and
    /// deleted), merges a frame kept on two devices into one, removes keepers deleted
    /// elsewhere, and tidies duplicate originals and the staging folder. Throws
    /// `folderUnavailable` (catalog untouched) when the folder can't be listed.
    @discardableResult
    public func reconcile() throws -> ReconcileReport {
        let started = Date()
        tally = ReconcileReport()
        flushOutbox()
        let days = try folder.scan()

        // 1. Each changed folder on its own.
        var results: [FolderResult] = []
        var unchanged: [String: String] = [:]   // location → key
        for day in days {
            for (dirName, files) in day.keepers {
                let location = "\(day.path)/\(dirName)"
                tally.folders += 1
                if let key = keyByLocation[location], let entry = entries[key], entry.location == location,
                   isUnchanged(entry, files) {
                    unchanged[location] = key
                    continue
                }
                if let result = readFolder(location, files: files) { results.append(result) }
            }
        }

        // 2. One folder per key: a frame kept on two devices before they synced (different
        // day folders, or a provider's "DSCF1234 (1).keepers") becomes one.
        var byKey: [String: [FolderResult]] = [:]
        for result in results { byKey[result.key, default: []].append(result) }
        for (location, key) in unchanged where byKey[key] != nil {
            if let entry = entries[key], entry.location == location { byKey[key]!.append(FolderResult(entry)) }
        }
        let dayFiles = Dictionary(days.map { ($0.path, $0.files) }, uniquingKeysWith: { a, _ in a })
        var mergedAway = Set<String>()
        var finals: [FolderResult] = []
        for (_, group) in byKey {
            finals.append(group.count == 1 ? group[0] : mergeLocations(group, dayFiles: dayFiles, mergedAway: &mergedAway))
        }

        // 3. Into the catalog; keepers whose folder is gone were deleted elsewhere.
        var live = Set(unchanged.keys)
        for result in finals { live.insert(result.location) }
        live.subtract(mergedAway)
        for result in finals { apply(result) }
        for (key, entry) in entries where !live.contains(entry.location) {
            if outbox.keys.contains(where: { $0.hasPrefix(entry.location + "/") }) { continue }
            entries[key] = nil
            keyByLocation[entry.location] = nil
            previewsDue = previewsDue.filter { $0.key != key }
            try? FileManager.default.removeItem(at: previewFolder(key))
            tally.removed.append(key)
        }

        // 4. Originals: second copies from a provider, and which ones this device has seen.
        tidyOriginals(days)
        for (key, entry) in entries where !entry.originalSeen {
            if dayFiles[entry.day]?[entry.item.original.fileName] != nil { entries[key]?.originalSeen = true }
        }
        cleanStaging()
        do { try save() } catch { Self.log.error("Catalog not saved: \(error.localizedDescription, privacy: .public)") }
        tally.duration = Date().timeIntervalSince(started)
        return tally
    }

    /// Removes staged originals the provider has (uploaded, or staged longer than
    /// `stagingLimit` and in the folder).
    public func cleanStaging() {
        let fs = folder.fileSystem
        for staged in staging.all() {
            let waiting = outbox.values.contains {
                if case .copyStaged(let key, _) = $0.operation { return key == staged.key }
                return false
            }
            guard let entry = entries[staged.key] else {
                // Kept, then deleted: nothing to upload.
                if !waiting { staging.remove(key: staged.key) }
                continue
            }
            let old = now().timeIntervalSince(staged.date) > stagingLimit
            for file in staged.files {
                let name = file.lastPathComponent
                let path = "\(entry.day)/\(name)"
                guard outbox[path] == nil else { continue }
                let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? -1
                let state = fs.state(of: folder.url(path))
                guard state.exists, state.size == size else { continue }
                if state.isUploaded || old { staging.remove(key: staged.key, fileName: name) }
            }
        }
    }

    /// A keepers folder as read from the folder (or the catalog), before it goes in.
    struct FolderResult {
        var location: String
        var key: String
        var item: LibraryItem
        var itemData: Data
        var variants: [UUID: Candidate]
        /// Modification dates of the record files and preview, as last listed.
        var dates: [String: Date?]

        init(location: String, key: String, item: LibraryItem, itemData: Data, variants: [UUID: Candidate], dates: [String: Date?]) {
            self.location = location
            self.key = key
            self.item = item
            self.itemData = itemData
            self.variants = variants
            self.dates = dates
        }

        init(_ entry: Entry) {
            location = entry.location
            key = entry.item.key
            item = entry.item
            itemData = entry.records[LibraryFolder.itemFileName]?.data ?? Data()
            variants = [:]
            for (id, variant) in entry.variants {
                variants[id] = Candidate(variant: variant, data: entry.records[LibraryFolder.variantFileName(id)]?.data ?? Data())
            }
            dates = entry.records.mapValues(\.modified)
        }
    }

    private static func isRelevant(_ name: String) -> Bool {
        name == LibraryFolder.itemFileName || name == LibraryFolder.previewFileName || LibraryFolder.isVariantFile(name)
    }

    /// Nothing changed since the catalog read it: the same files with the same dates.
    private func isUnchanged(_ entry: Entry, _ files: [LibraryFileEntry]) -> Bool {
        var count = 0
        for file in files where Self.isRelevant(file.name) {
            guard let record = entry.records[file.name], let seen = record.modified, seen == file.modified else { return false }
            count += 1
        }
        return count == entry.records.count
    }

    /// Reads one `.keepers` folder, folding conflict copies and versions into its records
    /// and writing the settled ones back. Nil until its `item.json` has arrived.
    private func readFolder(_ location: String, files: [LibraryFileEntry]) -> FolderResult? {
        let fs = folder.fileSystem
        let known = keyByLocation[location].flatMap { entries[$0] }.flatMap { $0.location == location ? $0 : nil }
        func data(_ file: LibraryFileEntry) -> Data? {
            if let record = known?.records[file.name], let seen = record.modified, seen == file.modified,
               let data = record.data { return data }
            tally.filesRead += 1
            return try? fs.read(folder.url("\(location)/\(file.name)"))
        }
        func changed(_ file: LibraryFileEntry) -> Bool {
            guard let seen = known?.records[file.name]?.modified else { return true }
            return seen != file.modified
        }
        var wrote = false

        // The item: item.json, its copies, any iCloud conflict versions, and the catalog's.
        let itemName = LibraryFolder.itemFileName
        let itemURL = folder.url("\(location)/\(itemName)")
        var items: [(name: String?, item: LibraryItem, data: Data)] = []
        var itemVersions = 0
        for file in files where LibraryFolder.isItemFile(file.name) {
            guard let d = data(file) else { continue }
            guard let item = try? decoder.decode(LibraryItem.self, from: d) else {
                Self.log.error("Unreadable \(location, privacy: .public)/\(file.name, privacy: .public)")
                continue
            }
            items.append((file.name, item, d))
            if file.name == itemName, changed(file) {
                for v in fs.conflictVersions(of: itemURL) {
                    if let item = try? decoder.decode(LibraryItem.self, from: v) { items.append((nil, item, v)) }
                    itemVersions += 1
                }
            }
        }
        guard !items.isEmpty else { return nil }
        let canonicalItem = items.first { $0.name == itemName }
        let key = canonicalItem?.item.key ?? pickItem(items.map { ($0.item, $0.data) }).item.key
        var same = items.filter { $0.item.key == key }
        if let known, known.item.key == key, let d = known.records[itemName]?.data { same.append((nil, known.item, d)) }
        let winner = pickItem(same.map { ($0.item, $0.data) })
        if winner.data != canonicalItem?.data {
            do {
                try fs.write(winner.data, to: itemURL)
                wrote = true
            } catch {
                Self.log.error("Writing \(location, privacy: .public)/item.json failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        for candidate in same {
            guard let name = candidate.name, name != itemName else { continue }
            try? fs.remove(folder.url("\(location)/\(name)"))
            tally.conflictsResolved += 1
            wrote = true
        }
        if itemVersions > 0 {
            fs.resolveConflicts(of: itemURL)
            tally.conflictsResolved += itemVersions
        }
        for candidate in items where candidate.item.key != key {
            // Two different frames' records under one name: not expected, since names are
            // made unique when kept. Left alone for the owner to sort out.
            Self.log.error("\(location, privacy: .public) holds another keeper's record (\(candidate.item.key, privacy: .public))")
        }

        // The variants, grouped by the ID inside (a copy's name says little).
        var groups: [UUID: [Candidate]] = [:]
        var copies: [UUID: [String]] = [:]
        var inFolder: [UUID: Data] = [:]
        var versions: [UUID: Int] = [:]
        for file in files where LibraryFolder.isVariantFile(file.name) {
            guard let d = data(file), let variant = try? decoder.decode(Variant.self, from: d) else {
                Self.log.error("Unreadable \(location, privacy: .public)/\(file.name, privacy: .public)")
                continue
            }
            let canonical = LibraryFolder.variantFileName(variant.id)
            groups[variant.id, default: []].append(Candidate(variant: variant, data: d))
            if file.name == canonical {
                inFolder[variant.id] = d
                if changed(file) {
                    for v in fs.conflictVersions(of: folder.url("\(location)/\(canonical)")) {
                        if let other = try? decoder.decode(Variant.self, from: v), other.id == variant.id {
                            groups[variant.id]!.append(Candidate(variant: other, data: v))
                        }
                        versions[variant.id, default: 0] += 1
                    }
                }
            } else if LibraryFolder.originalName(ofCopy: file.name) != nil {
                copies[variant.id, default: []].append(file.name)
            }
        }
        // The catalog's copy takes part: one newer than the folder's, or not written yet
        // (the outbox still has it), goes back in.
        if let known, known.item.key == key {
            for (id, variant) in known.variants {
                let name = LibraryFolder.variantFileName(id)
                guard let d = known.records[name]?.data else { continue }
                if groups[id] != nil {
                    groups[id]!.append(Candidate(variant: variant, data: d))
                } else if outbox["\(location)/\(name)"] != nil {
                    groups[id] = [Candidate(variant: variant, data: d)]
                }
            }
        }
        var variants: [UUID: Candidate] = [:]
        for (id, group) in groups {
            let final = merge(group)
            let canonicalURL = folder.url("\(location)/\(LibraryFolder.variantFileName(id))")
            if final.data != inFolder[id] {
                do {
                    try fs.write(final.data, to: canonicalURL)
                    wrote = true
                } catch {
                    Self.log.error("Writing \(canonicalURL.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    if let d = inFolder[id], let v = try? decoder.decode(Variant.self, from: d) {
                        variants[id] = Candidate(variant: v, data: d)
                    }
                    continue
                }
            }
            for name in copies[id] ?? [] {
                try? fs.remove(folder.url("\(location)/\(name)"))
                tally.conflictsResolved += 1
                wrote = true
            }
            if let n = versions[id], n > 0 {
                fs.resolveConflicts(of: canonicalURL)
                tally.conflictsResolved += n
            }
            variants[id] = final
        }

        let listed = wrote ? ((try? fs.list(folder.url(location))) ?? files) : files
        var dates: [String: Date?] = [:]
        for file in listed where file.name == itemName || file.name == LibraryFolder.previewFileName {
            dates[file.name] = file.modified
        }
        for file in listed where LibraryFolder.isVariantFile(file.name) {
            if let id = Self.variantID(file.name), variants[id] != nil { dates[file.name] = file.modified }
        }
        return FolderResult(location: location, key: key, item: winner.item, itemData: winner.data,
                            variants: variants, dates: dates)
    }

    /// The ID in a canonical variant file name.
    static func variantID(_ name: String) -> UUID? {
        guard name.hasPrefix("variant-"), name.hasSuffix(".json") else { return nil }
        return UUID(uuidString: String(name.dropFirst("variant-".count).dropLast(".json".count)))
    }

    /// Merges the folders that hold the same key into one: a folder that isn't a provider's
    /// copy first, then the first by path, so every device picks the same one.
    private func mergeLocations(_ group: [FolderResult], dayFiles: [String: [String: LibraryFileEntry]],
                                mergedAway: inout Set<String>) -> FolderResult {
        let fs = folder.fileSystem
        func isCopy(_ location: String) -> Bool {
            LibraryFolder.originalName(ofCopy: (location as NSString).lastPathComponent) != nil
        }
        let ordered = group.sorted { a, b in
            let (ca, cb) = (isCopy(a.location), isCopy(b.location))
            return ca != cb ? !ca : a.location < b.location
        }
        var winner = ordered[0]
        let winnerDay = (winner.location as NSString).deletingLastPathComponent
        for loser in ordered.dropFirst() where loser.location != winner.location {
            for (id, candidate) in loser.variants {
                let merged = winner.variants[id].map { merge([$0, candidate]) } ?? candidate
                if merged.data != winner.variants[id]?.data {
                    do {
                        try fs.write(merged.data, to: folder.url("\(winner.location)/\(LibraryFolder.variantFileName(id))"))
                        winner.variants[id] = merged
                    } catch {
                        Self.log.error("Merging \(loser.location, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                        continue
                    }
                }
            }
            // The newest item, but with the original as the winning folder has it.
            let picked = pickItem([(winner.item, winner.itemData), (loser.item, loser.itemData)])
            if picked.data != winner.itemData, !picked.item.isReadOnly, !winner.item.isReadOnly {
                var item = picked.item
                item.original = winner.item.original
                if let data = try? encoder.encode(item),
                   (try? fs.write(data, to: folder.url("\(winner.location)/\(LibraryFolder.itemFileName)"))) != nil {
                    winner.item = item
                    winner.itemData = data
                }
            }
            // The loser's original goes, or moves in if the winner's is missing.
            let loserDay = (loser.location as NSString).deletingLastPathComponent
            let pairs = [(winner.item.original.fileName, loser.item.original.fileName)]
                + (winner.item.original.keptRAF.flatMap { w in loser.item.original.keptRAF.map { (w, $0) } }.map { [$0] } ?? [])
            for (w, l) in pairs where "\(winnerDay)/\(w)" != "\(loserDay)/\(l)" {
                guard let lFile = dayFiles[loserDay]?[l] else { continue }
                let wFile = dayFiles[winnerDay]?[w]
                if wFile == nil { try? fs.copy(folder.url("\(loserDay)/\(l)"), to: folder.url("\(winnerDay)/\(w)")) }
                if wFile == nil || wFile?.size == lFile.size {
                    try? fs.remove(folder.url("\(loserDay)/\(l)"))
                    tally.duplicateOriginalsRemoved += 1
                }
            }
            try? fs.remove(folder.url(loser.location))
            mergedAway.insert(loser.location)
            tally.conflictsResolved += 1
        }
        let listed = (try? fs.list(folder.url(winner.location))) ?? []
        winner.dates = [:]
        for file in listed where Self.isRelevant(file.name) {
            if let id = Self.variantID(file.name), winner.variants[id] == nil { continue }
            winner.dates[file.name] = file.modified
        }
        return winner
    }

    private func apply(_ result: FolderResult) {
        let old = entries[result.key]
        var records: [String: Record] = [
            LibraryFolder.itemFileName: Record(data: result.itemData, modified: result.dates[LibraryFolder.itemFileName] ?? nil),
        ]
        for (id, candidate) in result.variants {
            let name = LibraryFolder.variantFileName(id)
            records[name] = Record(data: candidate.data, modified: result.dates[name] ?? nil)
        }
        if let date = result.dates[LibraryFolder.previewFileName] {
            records[LibraryFolder.previewFileName] = Record(data: nil, modified: date)
        }
        let entry = Entry(location: result.location, item: result.item, variants: result.variants.mapValues(\.variant),
                          records: records, originalSeen: old?.originalSeen ?? false, firstSeen: old?.firstSeen ?? now())
        if let old, old.location != result.location, keyByLocation[old.location] == result.key {
            keyByLocation[old.location] = nil
        }
        keyByLocation[result.location] = result.key
        entries[result.key] = entry

        var changed = false
        for (id, variant) in entry.variants where old?.variants[id] != variant {
            changed = true
            let ref = VariantRef(key: result.key, id: id)
            if variant.deleted {
                previewsDue.remove(ref)
            } else {
                previewsDue.insert(ref)
                tally.changedVariants.append(ref)
            }
        }
        if let old {
            if changed || old.item != entry.item || old.variants.count != entry.variants.count {
                tally.updated.append(result.key)
            }
            if let date = records[LibraryFolder.previewFileName]?.modified,
               old.records[LibraryFolder.previewFileName]?.modified != date {
                tally.previewsChanged.append(result.key)
            }
        } else {
            tally.added.append(result.key)
            if records[LibraryFolder.previewFileName] != nil { tally.previewsChanged.append(result.key) }
        }
    }

    /// Provider copies of originals ("DSCF1234 (1).RAF", when both devices kept a frame before
    /// syncing): the copy goes when it's the same size as the original; if only the copy is
    /// there, it becomes the original.
    private func tidyOriginals(_ days: [LibraryFolder.Day]) {
        let fs = folder.fileSystem
        var expected: [String: [String: Int64]] = [:]   // day → file name → size (-1: unknown)
        for entry in entries.values {
            expected[entry.day, default: [:]][entry.item.original.fileName] = entry.item.original.size
            if let raw = entry.item.original.keptRAF { expected[entry.day, default: [:]][raw] = -1 }
        }
        for day in days {
            guard let names = expected[day.path] else { continue }
            for (name, file) in day.files {
                guard let base = LibraryFolder.originalName(ofCopy: name), let size = names[base] else { continue }
                if let original = day.files[base] {
                    guard original.size == file.size else {
                        Self.log.error("\(day.path, privacy: .public)/\(name, privacy: .public) differs from \(base, privacy: .public): left alone")
                        continue
                    }
                } else {
                    guard size < 0 || size == file.size else { continue }
                    try? fs.copy(folder.url("\(day.path)/\(name)"), to: folder.url("\(day.path)/\(base)"))
                }
                if (try? fs.remove(folder.url("\(day.path)/\(name)"))) != nil { tally.duplicateOriginalsRemoved += 1 }
            }
        }
    }

    // MARK: Catalog types

    struct Record: Codable, Equatable {
        /// The record's bytes as in the folder (nil for the preview, tracked by date only).
        var data: Data?
        /// The file's modification date when last read or written; nil until known.
        var modified: Date?
    }

    struct Entry {
        var location: String
        var item: LibraryItem
        var variants: [UUID: Variant]
        var records: [String: Record]
        /// This device has seen the original in the folder (or kept it).
        var originalSeen: Bool
        /// When this device first had the record.
        var firstSeen: Date

        /// "2026/2026-12-03": where the originals are.
        var day: String { (location as NSString).deletingLastPathComponent }
    }

    struct StoredEntry: Codable {
        var location: String
        var records: [String: Record]
        var originalSeen: Bool
        var firstSeen: Date
    }

    struct StoredCatalog: Codable {
        var version = 1
        var entries: [StoredEntry]
    }

    struct OutboxEntry: Codable {
        enum Operation: Codable {
            case write(Data)
            case copyStaged(key: String, fileName: String)
            case remove
        }
        var sequence: Int
        /// Relative to the library folder.
        var path: String
        var operation: Operation
    }
}
