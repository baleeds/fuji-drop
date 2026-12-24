import Foundation

/// A store in memory, shared by every library given it: for tests (two libraries on one
/// `MemoryStore` play two devices on one iCloud or Google Drive account) and SwiftUI previews.
/// Like the direct stores, it never makes conflict copies: the last write wins, and the
/// library's read → merge → write keeps that safe.
public actor MemoryStore {
    private struct LibraryPhoto {
        var item: LibraryPhotoItem
        var itemData: Data
        var variants: [UUID: Data] = [:]
        var preview: Data?
        var previewVersion = 0
        var smallPreview: Data?
        var smallPreviewVersion = 0
        var version = 0
    }

    private var libraryPhotos: [String: LibraryPhoto] = [:]
    private var names: [String: String] = [:]        // name → key
    private var claims: [String: String] = [:]       // key → claimed name, before its item is written
    private var originals: [String: Data] = [:]      // "key/fileName" → bytes
    private var removed: [String: Int] = [:]         // key → change number
    private var shared: [SharedRecord: (data: Data, change: Int)] = [:]
    private var change = 0
    private let directory: URL

    /// When set, every write and upload throws (offline, signed out, full).
    public var failWrites = false
    /// When set, originals arrive but aren't reported stored yet (an upload in progress).
    public var holdUploads = false

    public init() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MemoryStore-\(UUID().uuidString)")
    }

    public func setFailWrites(_ fail: Bool) { failWrites = fail }
    public func setHoldUploads(_ hold: Bool) { holdUploads = hold }

    /// A view of the store for one device: its own change cursor, as each device has its own
    /// page token or sync engine state.
    public nonisolated func device() -> MemoryStoreDevice { MemoryStoreDevice(store: self) }

    private func check() throws {
        if failWrites { throw CocoaError(.fileWriteNoPermission) }
    }

    private func bump(_ key: String) {
        change += 1
        libraryPhotos[key]?.version = change
    }

    func claim(key: String, name base: String) -> StoreClaim {
        if let k = libraryPhotos[key] {
            return .existing(stored(key, k))
        }
        if let name = claims[key] { return .new(name: name) }
        var name = base
        var attempt = 1
        while names[name] != nil || claims.values.contains(name) {
            attempt += 1
            name = "\(base)-\(attempt)"
        }
        claims[key] = name
        return .new(name: name)
    }

    func changes(since cursor: Int) -> (StoreChanges, Int) {
        var out = StoreChanges()
        for (key, k) in libraryPhotos where k.version > cursor {
            out.changed.append(stored(key, k))
            out.recordsRead += 1 + k.variants.count
        }
        out.removed = removed.filter { $0.value > cursor }.map(\.key)
        out.shared = shared.filter { $0.value.change > cursor }.mapValues(\.data)
        out.looked = libraryPhotos.count
        return (out, change)
    }

    func preview(key: String) -> Data? { libraryPhotos[key]?.preview }
    func smallPreview(key: String) -> Data? { libraryPhotos[key]?.smallPreview }

    private func stored(_ key: String, _ k: LibraryPhoto) -> StoredPhoto {
        StoredPhoto(item: k.item, itemData: k.itemData, variants: k.variants,
                     previewTag: k.preview.map { _ in String(k.previewVersion) },
                     smallPreviewTag: k.smallPreview.map { _ in String(k.smallPreviewVersion) },
                     variantPreviews: (variantPreviews[key] ?? [:]).mapValues(\.version))
    }

    /// Key → variant → its preview and recipe.
    private var variantPreviews: [String: [UUID: (data: Data, version: String)]] = [:]

    func putVariantPreview(_ data: Data, key: String, variant: UUID, version: String) throws {
        try check()
        variantPreviews[key, default: [:]][variant] = (data, version)
        bump(key)
    }

    func variantPreview(key: String, variant: UUID, version: String) -> Data? {
        guard let stored = variantPreviews[key]?[variant], stored.version == version else { return nil }
        return stored.data
    }

    /// Key → name → measurement file.
    private var measurementFiles: [String: [String: Data]] = [:]

    func putMeasurementFile(_ data: Data, named name: String, key: String) throws {
        try check()
        if measurementFiles[key]?[name] == nil { measurementFiles[key, default: [:]][name] = data }
    }

    func measurementFile(named name: String, key: String) -> Data? { measurementFiles[key]?[name] }

    func read(_ record: RecordName, key: String) -> Data? {
        guard let k = libraryPhotos[key] else { return nil }
        switch record {
        case .item: return k.itemData
        case .variant(let id): return k.variants[id]
        }
    }

    func write(_ data: Data, as record: RecordName, of item: LibraryPhotoItem) throws {
        try check()
        switch record {
        case .item:
            if var k = libraryPhotos[item.key] {
                k.item = item
                k.itemData = data
                libraryPhotos[item.key] = k
            } else {
                libraryPhotos[item.key] = LibraryPhoto(item: item, itemData: data)
                names[item.name] = item.key
                claims[item.key] = nil
                removed[item.key] = nil
            }
        case .variant(let id):
            if libraryPhotos[item.key] == nil {
                // A variant can arrive first; the item follows in the same flush.
                libraryPhotos[item.key] = LibraryPhoto(item: item, itemData: (try? LibraryCoding.encoder().encode(item)) ?? Data())
                names[item.name] = item.key
                claims[item.key] = nil
                removed[item.key] = nil
            }
            libraryPhotos[item.key]!.variants[id] = data
        }
        bump(item.key)
    }

    func putOriginal(_ file: URL, named fileName: String, key: String) throws {
        try check()
        let slot = "\(key)/\(fileName)"
        if originals[slot] == nil { originals[slot] = try Data(contentsOf: file) }
    }

    func originalState(named fileName: String, key: String) -> OriginalState {
        guard let data = originals["\(key)/\(fileName)"] else { return .absent }
        return OriginalState(exists: true, size: Int64(data.count), isDownloaded: true, isStored: !holdUploads)
    }

    /// A file to read the original from (written out on demand, as a download would).
    func originalURL(named fileName: String, key: String) -> URL? {
        guard let data = originals["\(key)/\(fileName)"] else { return nil }
        let url = directory.appendingPathComponent(LibraryCoding.digest(key)).appendingPathComponent(fileName)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        return url
    }

    /// Takes an original away, as if it were deleted in the store by hand.
    public func dropOriginal(named fileName: String, key: String) {
        originals["\(key)/\(fileName)"] = nil
    }

    func putPreview(_ data: Data, key: String) throws {
        try check()
        guard libraryPhotos[key] != nil else { return }
        libraryPhotos[key]!.preview = data
        libraryPhotos[key]!.previewVersion += 1
        bump(key)
    }

    func putSmallPreview(_ data: Data, key: String) throws {
        try check()
        guard libraryPhotos[key] != nil else { return }
        libraryPhotos[key]!.smallPreview = data
        libraryPhotos[key]!.smallPreviewVersion += 1
        bump(key)
    }

    func remove(_ item: LibraryPhotoItem) throws {
        try check()
        if let k = libraryPhotos[item.key] { names[k.item.name] = nil }
        libraryPhotos[item.key] = nil
        claims[item.key] = nil
        variantPreviews[item.key] = nil
        measurementFiles[item.key] = nil
        for name in [item.original.fileName, item.original.keptRAF].compactMap({ $0 }) {
            originals["\(item.key)/\(name)"] = nil
        }
        change += 1
        removed[item.key] = change
    }

    func readShared(_ record: SharedRecord) -> Data? { shared[record]?.data }

    func allShared() -> [SharedRecord: Data] { shared.mapValues(\.data) }

    func writeShared(_ data: Data, as record: SharedRecord) throws {
        try check()
        change += 1
        shared[record] = (data, change)
    }

    public var photoCount: Int { libraryPhotos.count }
}

/// One device's view of a `MemoryStore`: the store's contents, with its own change cursor.
public actor MemoryStoreDevice: LibraryStore {
    public nonisolated let store: MemoryStore
    private var cursor = 0
    private var rereadShared = false

    init(store: MemoryStore) {
        self.store = store
    }

    public func claim(key: String, name: String, date: Date, fileExtension: String) async throws -> StoreClaim {
        await store.claim(key: key, name: name)
    }

    public func forgetReads() { cursor = 0 }

    public func forgetSharedReads() { rereadShared = true }

    public func changes() async throws -> StoreChanges {
        var (changes, next) = await store.changes(since: cursor)
        cursor = next
        if rereadShared {
            rereadShared = false
            changes.shared = await store.allShared()
        }
        return changes
    }

    public func read(_ record: RecordName, of item: LibraryPhotoItem) async throws -> Data? {
        await store.read(record, key: item.key)
    }

    public func write(_ data: Data, as record: RecordName, of item: LibraryPhotoItem) async throws {
        try await store.write(data, as: record, of: item)
    }

    public func putOriginal(_ file: URL, named fileName: String, of item: LibraryPhotoItem) async throws {
        try await store.putOriginal(file, named: fileName, key: item.key)
    }

    public func originalState(named fileName: String, of item: LibraryPhotoItem) async -> OriginalState {
        await store.originalState(named: fileName, key: item.key)
    }

    public func originalURL(named fileName: String, of item: LibraryPhotoItem) async -> URL? {
        await store.originalURL(named: fileName, key: item.key)
    }

    public func putPreview(_ data: Data, of item: LibraryPhotoItem) async throws {
        try await store.putPreview(data, key: item.key)
    }

    public func readPreview(of item: LibraryPhotoItem) async throws -> Data? {
        await store.preview(key: item.key)
    }

    public func putSmallPreview(_ data: Data, of item: LibraryPhotoItem) async throws {
        try await store.putSmallPreview(data, key: item.key)
    }

    public func readSmallPreview(of item: LibraryPhotoItem) async throws -> Data? {
        await store.smallPreview(key: item.key)
    }

    public func putVariantPreview(_ data: Data, variant: UUID, version: String, of item: LibraryPhotoItem) async throws {
        try await store.putVariantPreview(data, key: item.key, variant: variant, version: version)
    }

    public func readVariantPreview(variant: UUID, version: String, of item: LibraryPhotoItem) async throws -> Data? {
        await store.variantPreview(key: item.key, variant: variant, version: version)
    }

    public func putMeasurementFile(_ data: Data, named name: String, of item: LibraryPhotoItem) async throws {
        try await store.putMeasurementFile(data, named: name, key: item.key)
    }

    public func readMeasurementFile(named name: String, of item: LibraryPhotoItem) async throws -> Data? {
        await store.measurementFile(named: name, key: item.key)
    }

    public func remove(_ item: LibraryPhotoItem) async throws {
        try await store.remove(item)
    }

    public func readShared(_ record: SharedRecord) async throws -> Data? {
        await store.readShared(record)
    }

    public func writeShared(_ data: Data, as record: SharedRecord) async throws {
        try await store.writeShared(data, as: record)
    }

    public func saveState() async throws {}
}
