import Foundation

/// One record of a photo: its item, or one of its variants.
public enum RecordName: Hashable, Sendable, Codable, CustomStringConvertible {
    case item
    case variant(UUID)

    public var description: String {
        switch self {
        case .item: return "item"
        case .variant(let id): return "variant-\(id.uuidString)"
        }
    }
}

/// A photo as a store holds it: its records' bytes (kept exactly, so a newer app's record is
/// never re-encoded) and a tag for its shared preview.
public struct StoredPhoto: Sendable, Equatable {
    public var item: LibraryPhotoItem
    public var itemData: Data
    public var variants: [UUID: Data]
    /// Changes whenever the shared preview does; nil while there's none.
    public var previewTag: String?
    /// Changes whenever the shared preview's small copy does (`putSmallPreview`); nil while
    /// there's none (a photo whose preview was shared before small ones were).
    public var smallPreviewTag: String?
    /// The variants whose own preview the store has, and the recipe (`settingsHash`) each was
    /// made from, so a device knows what it can fetch without asking.
    public var variantPreviews: [UUID: String]

    public init(item: LibraryPhotoItem, itemData: Data, variants: [UUID: Data], previewTag: String? = nil,
                smallPreviewTag: String? = nil, variantPreviews: [UUID: String] = [:]) {
        self.item = item
        self.itemData = itemData
        self.variants = variants
        self.previewTag = previewTag
        self.smallPreviewTag = smallPreviewTag
        self.variantPreviews = variantPreviews
    }
}

/// What a store reports from `changes()`.
public struct StoreChanges: Sendable {
    /// Photos new or changed since the last call, with whatever the store settled itself
    /// (a folder's conflict copies, for one) already folded in.
    public var changed: [StoredPhoto] = []
    /// Keys gone from the store (deleted on another device).
    public var removed: [String] = []
    /// Library-wide records (presets) new or changed since the last call, as the store has
    /// them now. Never removed: a deleted one stays as a marker.
    public var shared: [SharedRecord: Data] = [:]
    /// For the reconcile report: places looked at, records read, store-level conflicts settled
    /// and duplicate originals removed.
    public var looked = 0
    public var recordsRead = 0
    public var conflictsResolved = 0
    public var duplicateOriginalsRemoved = 0

    public init() {}
}

/// What a store says about one original.
public struct OriginalState: Sendable, Equatable {
    public var exists: Bool
    public var size: Int64
    /// Readable on this device without fetching it first.
    public var isDownloaded: Bool
    /// Safe in the store: uploaded, or a local folder, so the staged copy can go.
    public var isStored: Bool

    public init(exists: Bool, size: Int64 = 0, isDownloaded: Bool = true, isStored: Bool = true) {
        self.exists = exists
        self.size = size
        self.isDownloaded = isDownloaded
        self.isStored = isStored
    }

    public static let absent = OriginalState(exists: false, isDownloaded: false, isStored: false)
}

/// The result of claiming a name for a new photo.
public enum StoreClaim: Sendable {
    /// Free: keep it under this name (the request's, or "DSCF1234-2" when that one is taken).
    case new(name: String)
    /// The store already holds this key (kept on another device): adopt it.
    case existing(StoredPhoto)
}

/// Where a library lives: a local folder, iCloud (CloudKit) or Google Drive
/// (docs/LIBRARY-FORMAT-PLAN.md, "Stores"). `LightsmithLibrary` keeps the catalog, the outbox
/// and the merge rules; a store only moves records and originals and reports what changed.
/// Each store keeps its own sync state (a folder's index, CloudKit's engine state, Drive's
/// page token) and saves it in `saveState()`.
///
/// Stores never decide between two versions of a record: writes go read → merge → write
/// through the library, which uses the same rules (`LibraryMerge`) on every device.
///
/// Every store keeps the same contract (`StoreContractTests` checks it on each):
/// - Writing any record of a removed photo brings the photo back.
/// - `changes()` may or may not report this device's own writes and removes back; the library
///   takes either. It never reports a photo this device removed as changed.
/// - `changes()` reports library-wide records (`shared`) another device wrote, and may report
///   this device's own.
/// - The change position moves in memory with each `changes()` and lasts across a relaunch
///   only once `saveState()` has run, so after a relaunch without it changes can come again.
public protocol LibraryStore: Sendable {
    /// A name for a new photo (unique in the store), or the photo itself if the store
    /// already has `key` (filed under any date). `date` is the capture date (or when it was
    /// kept), for stores that file by day. Claiming the same key again before it's written
    /// gives the same name.
    func claim(key: String, name: String, date: Date, fileExtension: String) async throws -> StoreClaim

    /// What changed since the last call (everything, the first time). Throws
    /// `LibraryError.folderUnavailable` when the store can't be reached, so an unreachable
    /// store never reads as an empty library.
    func changes() async throws -> StoreChanges
    /// `changes()`, handing photos to `arriving` in batches as they're read, before the call
    /// returns (a long catch-up shows as it goes). Those come again in the result; taking a
    /// photo twice is harmless. Stores that read quickly just return.
    func changes(arriving: @escaping @Sendable ([StoredPhoto]) async -> Void) async throws -> StoreChanges

    /// A record's bytes as the store has them now; nil if it has none.
    func read(_ record: RecordName, of item: LibraryPhotoItem) async throws -> Data?
    /// Writes a record. Writing to a photo that isn't there (removed, or never written)
    /// makes it, item record included.
    func write(_ data: Data, as record: RecordName, of item: LibraryPhotoItem) async throws

    /// Stores an original (written once, never changed). An original already there under the
    /// name is never replaced: the same size is the same frame kept on another device; a
    /// different size is left alone too (and the library keeps its staged copy).
    func putOriginal(_ file: URL, named fileName: String, of item: LibraryPhotoItem) async throws
    func originalState(named fileName: String, of item: LibraryPhotoItem) async -> OriginalState
    /// Where to read the original from on this device (a coordinated read downloads it when
    /// needed); nil when it isn't in the store, or the store has to fetch it first.
    func originalURL(named fileName: String, of item: LibraryPhotoItem) async -> URL?

    /// The photo's shared preview (`preview.heic`, the main variant's).
    func putPreview(_ data: Data, of item: LibraryPhotoItem) async throws
    /// The shared preview, if the photo has one: how a device that didn't make it (a new one,
    /// a reinstall) shows the photo without its original.
    func readPreview(of item: LibraryPhotoItem) async throws -> Data?
    /// The shared preview's small copy (`PreviewTiers.smallPixels`), made from it: what a
    /// device that doesn't keep every full preview (the phone) fetches instead. The library
    /// writes it before the shared preview, so a device that sees the shared one change finds
    /// a small one at least as new.
    func putSmallPreview(_ data: Data, of item: LibraryPhotoItem) async throws
    /// The small copy of the shared preview, if the photo has one.
    func readSmallPreview(of item: LibraryPhotoItem) async throws -> Data?
    /// A variant's own preview, made for its recipe as `version` (its settings hash), so any
    /// device can show any variant without the original. Replaces the variant's earlier one.
    func putVariantPreview(_ data: Data, variant: UUID, version: String, of item: LibraryPhotoItem) async throws
    /// The variant's preview if the store has one for exactly `version` (an older recipe's is
    /// no use), else nil.
    func readVariantPreview(variant: UUID, version: String, of item: LibraryPhotoItem) async throws -> Data?

    /// A measurement file of the photo (`PhotoMeasurements`' record, or a mask as PNG), named
    /// by the hash of its content ("<hash>.json", "<hash>.png"): written once, never changed. A
    /// file already there under the name is left alone (the same content).
    func putMeasurementFile(_ data: Data, named name: String, of item: LibraryPhotoItem) async throws
    /// The measurement file called `name`, if the store has it.
    func readMeasurementFile(named name: String, of item: LibraryPhotoItem) async throws -> Data?

    /// Removes the photo: records, previews, measurement files and originals.
    func remove(_ item: LibraryPhotoItem) async throws

    /// A library-wide record's bytes as the store has them now; nil if it has none.
    func readShared(_ record: SharedRecord) async throws -> Data?
    /// Writes a library-wide record (a preset), replacing the store's copy. The library reads,
    /// settles and writes, as with a photo's records.
    func writeShared(_ data: Data, as record: SharedRecord) async throws

    /// Saves the store's sync state (called when the library saves its catalog).
    func saveState() async throws

    /// Forgets which records it has read, so the next `changes()` reports every record and
    /// shared record again, as on a first sync. The library asks when its catalog couldn't be
    /// read (missing, or from another version) while the store's state survived. Uploads
    /// waiting stay.
    func forgetReads() async throws
    /// Forgets only which library-wide records (`SharedRecord`) it has read, so the next
    /// `changes()` reports every one of them again. The library asks when its database was
    /// made anew: other devices' index files are only there.
    func forgetSharedReads() async throws
}

/// The rules every device applies the same way when two copies of a record meet.
public enum LibraryMerge {
    public struct Candidate: Sendable, Equatable {
        public var variant: Variant
        public var data: Data

        public init(variant: Variant, data: Data) {
            self.variant = variant
            self.data = data
        }
    }

    static func exportOrder(_ a: ExportRecord, _ b: ExportRecord) -> Bool {
        (a.date, a.device.id.uuidString) < (b.date, b.device.id.uuidString)
    }

    /// One variant from several copies of it: the newest wins, and the export histories are
    /// merged, so an export on one device survives an edit on another. A newer app's recipe
    /// wins over any this app wrote, and is kept byte for byte.
    public static func merge(_ candidates: [Candidate]) -> Candidate {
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
        exports.sort(by: exportOrder)
        guard exports != winner.variant.exports else { return winner }
        var merged = winner.variant
        merged.exports = exports
        guard let data = try? LibraryCoding.encoder().encode(merged) else { return winner }
        return Candidate(variant: merged, data: data)
    }

    /// One item from several copies: a newer app's wins, else the newest, then filled with
    /// what isn't an edit from the others (`LibraryPhotoItem.filled`), as `merge` does with export
    /// histories.
    public static func pickItem(_ candidates: [(item: LibraryPhotoItem, data: Data)]) -> (item: LibraryPhotoItem, data: Data) {
        let readOnly = candidates.filter(\.item.isReadOnly)
        let pool = readOnly.isEmpty ? candidates : readOnly
        guard let winner = pool.max(by: { $0.item.modified < $1.item.modified }) else { preconditionFailure("pickItem needs a candidate") }
        guard !winner.item.isReadOnly else { return winner }
        let filled = winner.item.filled(from: candidates.map(\.item))
        guard filled != winner.item, let data = try? LibraryCoding.encoder().encode(filled) else { return winner }
        return (filled, data)
    }

    /// The record to keep when ours meets theirs: the bytes of whichever wins (or a merge).
    public static func settle(ours: Data, theirs: Data, record: RecordName) -> Data {
        guard ours != theirs else { return theirs }
        let decoder = LibraryCoding.decoder()
        switch record {
        case .item:
            guard let a = try? decoder.decode(LibraryPhotoItem.self, from: ours) else { return theirs }
            guard let b = try? decoder.decode(LibraryPhotoItem.self, from: theirs) else { return ours }
            return pickItem([(a, ours), (b, theirs)]).data
        case .variant:
            guard let a = try? decoder.decode(Variant.self, from: ours) else { return theirs }
            guard let b = try? decoder.decode(Variant.self, from: theirs) else { return ours }
            return merge([Candidate(variant: a, data: ours), Candidate(variant: b, data: theirs)]).data
        }
    }
}

extension LibraryStore {
    public func changes(arriving: @escaping @Sendable ([StoredPhoto]) async -> Void) async throws -> StoreChanges {
        try await changes()
    }
}
