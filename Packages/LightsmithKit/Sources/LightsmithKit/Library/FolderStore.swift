import Foundation
import os

/// The Local folder store: a library in a folder (On My iPhone, or any folder on the Mac),
/// in the layout `LibraryFolder` describes. Settles what a sync provider leaves behind if the
/// folder happens to be synced by something else (conflict copies, iCloud conflict versions,
/// one frame filed under two days, second copies of originals), though sharing a folder
/// between devices isn't a supported setup (docs/LIBRARY-FORMAT-PLAN.md, "Stores").
///
/// Its sync state is an index of each photo's location and its files' modification dates, so
/// `changes()` only reads the folders that changed. It's saved in `stateDirectory`.
public actor FolderStore: LibraryStore {
    public nonisolated let folder: LibraryFolder
    private let stateURL: URL?
    private let sharedStateURL: URL?

    struct IndexEntry: Codable {
        var location: String
        /// Record files and the preview, with their modification dates when last read or written.
        var dates: [String: Date]
        var original: Original?

        var day: String { (location as NSString).deletingLastPathComponent }
    }

    private var index: [String: IndexEntry] = [:]
    private var keyByLocation: [String: String] = [:]
    /// Locations claimed for photos not yet written (key → location). Kept out of the index,
    /// so `changes()` doesn't take a claim with no folder yet for a deleted photo.
    private var claims: [String: String] = [:]
    /// What the `changes()` under way has found.
    private var tally = StoreChanges()
    /// The files in `Presets/` with their modification dates when last read or written.
    private var sharedDates: [String: Date] = [:]

    static let log = Logger(subsystem: "LightsmithKit", category: "FolderStore")

    /// `stateDirectory` holds the index; nil keeps it in memory only.
    public init(folder: LibraryFolder, stateDirectory: URL?) {
        self.folder = folder
        stateURL = stateDirectory?.appendingPathComponent("folder-index.json")
        sharedStateURL = stateDirectory?.appendingPathComponent("folder-shared.json")
        if let sharedStateURL, let data = try? Data(contentsOf: sharedStateURL),
           let loaded = try? JSONDecoder().decode([String: Date].self, from: data) {
            sharedDates = loaded
        }
        if let stateURL, let data = try? Data(contentsOf: stateURL),
           let loaded = try? JSONDecoder().decode([String: IndexEntry].self, from: data) {
            index = loaded
            keyByLocation = Dictionary(loaded.map { ($0.value.location, $0.key) }, uniquingKeysWith: { a, _ in a })
        }
    }

    public func saveState() throws {
        guard let stateURL else { return }
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: stateURL, options: .atomic)
        if let sharedStateURL { try JSONEncoder().encode(sharedDates).write(to: sharedStateURL, options: .atomic) }
    }

    public func forgetReads() throws {
        index = [:]
        keyByLocation = [:]
        try forgetSharedReads()
    }

    public func forgetSharedReads() throws {
        sharedDates = [:]
        try saveState()
    }

    // MARK: Layout

    /// The photo's `.keepers` folder: where the index has it, else where a keep files it.
    private func location(of item: LibraryPhotoItem) -> String {
        if let entry = index[item.key] { return entry.location }
        if let claimed = claims[item.key] { return claimed }
        let day = LibraryFolder.dayFolder(for: item.captureDate ?? item.modified.date)
        return "\(day)/\(item.name).\(LibraryFolder.folderExtension)"
    }

    private static func fileName(_ record: RecordName) -> String {
        switch record {
        case .item: return LibraryFolder.itemFileName
        case .variant(let id): return LibraryFolder.variantFileName(id)
        }
    }

    private func originalPath(_ fileName: String, of item: LibraryPhotoItem) -> String {
        "\((location(of: item) as NSString).deletingLastPathComponent)/\(fileName)"
    }

    /// Makes sure the index has the photo (a write after the index was lost, say).
    private func ensureIndexed(_ item: LibraryPhotoItem) -> String {
        let location = location(of: item)
        if index[item.key] == nil {
            index[item.key] = IndexEntry(location: location, dates: [:], original: item.original)
            keyByLocation[location] = item.key
            claims[item.key] = nil
        }
        return location
    }

    private func noteDate(_ name: String, key: String, url: URL) {
        guard var entry = index[key] else { return }
        entry.dates[name] = folder.fileSystem.state(of: url).modified
        index[key] = entry
    }

    // MARK: LibraryStore

    public func claim(key: String, name base: String, date: Date, fileExtension ext: String) throws -> StoreClaim {
        let fs = folder.fileSystem
        // Known here already, wherever it's filed.
        if let entry = index[key], case .read(let result) = readFolder(entry.location, files: (try? fs.list(folder.url(entry.location))) ?? []),
           result.key == key {
            register(result)
            return .existing(stored(result))
        }
        if let claimed = claims[key] ?? index[key]?.location {
            return .new(name: ((claimed as NSString).lastPathComponent as NSString).deletingPathExtension)
        }
        let day = LibraryFolder.dayFolder(for: date)
        var name = base
        var attempt = 1
        while true {
            let location = "\(day)/\(name).\(LibraryFolder.folderExtension)"
            let itemURL = folder.url("\(location)/\(LibraryFolder.itemFileName)")
            let holder = keyByLocation[location] ?? claims.first { $0.value == location }?.key
            if holder == nil || holder == key {
                if fs.exists(itemURL) {
                    if let data = try? fs.read(itemURL), let item = try? LibraryCoding.decoder().decode(LibraryPhotoItem.self, from: data),
                       item.key == key,
                       case .read(let result) = readFolder(location, files: (try? fs.list(folder.url(location))) ?? []) {
                        // Kept before (on another device, or with a lost catalog): adopt it.
                        register(result)
                        return .existing(stored(result))
                    }
                } else if holder == key || !fs.exists(folder.url("\(day)/\(ext.isEmpty ? name : "\(name).\(ext)")")) {
                    claims[key] = location
                    return .new(name: name)
                }
            }
            // Another frame has it (a second camera, or the counter wrapped).
            attempt += 1
            name = "\(base)-\(attempt)"
        }
    }

    public func read(_ record: RecordName, of item: LibraryPhotoItem) throws -> Data? {
        let url = folder.url("\(location(of: item))/\(Self.fileName(record))")
        guard folder.fileSystem.exists(url) else { return nil }
        return try folder.fileSystem.read(url)
    }

    public func write(_ data: Data, as record: RecordName, of item: LibraryPhotoItem) throws {
        let location = ensureIndexed(item)
        let name = Self.fileName(record)
        let url = folder.url("\(location)/\(name)")
        let itemURL = folder.url("\(location)/\(LibraryFolder.itemFileName)")
        if record != .item, !folder.fileSystem.exists(itemURL) {
            // Deleted (or never written): writing a variant brings the photo back.
            try folder.fileSystem.write(try LibraryCoding.encoder().encode(item), to: itemURL)
            noteDate(LibraryFolder.itemFileName, key: item.key, url: itemURL)
        }
        try folder.fileSystem.write(data, to: url)
        noteDate(name, key: item.key, url: url)
        if record == .item { index[item.key]?.original = item.original }
    }

    public func putOriginal(_ file: URL, named fileName: String, of item: LibraryPhotoItem) throws {
        _ = ensureIndexed(item)
        let fs = folder.fileSystem
        let url = folder.url(originalPath(fileName, of: item))
        let state = fs.state(of: url)
        // The same frame kept on another device and synced already: one copy is enough. An
        // original is never replaced.
        guard state.exists else { return try fs.copy(file, to: url) }
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? -1
        if state.size != size {
            Self.log.error("\(fileName, privacy: .public) is already in the library at another size: left as it is")
        }
    }

    public func originalState(named fileName: String, of item: LibraryPhotoItem) -> OriginalState {
        let state = folder.fileSystem.state(of: folder.url(originalPath(fileName, of: item)))
        guard state.exists else { return .absent }
        return OriginalState(exists: true, size: state.size, isDownloaded: state.isDownloaded,
                             isStored: !state.isUbiquitous || state.isUploaded)
    }

    public func originalURL(named fileName: String, of item: LibraryPhotoItem) -> URL? {
        let url = folder.url(originalPath(fileName, of: item))
        return folder.fileSystem.state(of: url).exists ? url : nil
    }

    public func putPreview(_ data: Data, of item: LibraryPhotoItem) throws {
        let location = ensureIndexed(item)
        let url = folder.url("\(location)/\(LibraryFolder.previewFileName)")
        try folder.fileSystem.write(data, to: url)
        noteDate(LibraryFolder.previewFileName, key: item.key, url: url)
    }

    /// `<name>.keepers/preview-small.heic`.
    public func putSmallPreview(_ data: Data, of item: LibraryPhotoItem) throws {
        let location = ensureIndexed(item)
        let url = folder.url("\(location)/\(LibraryFolder.smallPreviewFileName)")
        try folder.fileSystem.write(data, to: url)
        noteDate(LibraryFolder.smallPreviewFileName, key: item.key, url: url)
    }

    /// `<name>.keepers/preview-<variant>.heic`, with its version in `preview-<variant>.version`.
    public func putVariantPreview(_ data: Data, variant: UUID, version: String, of item: LibraryPhotoItem) throws {
        let location = ensureIndexed(item)
        try folder.fileSystem.write(data, to: folder.url("\(location)/\(LibraryFolder.variantPreviewName(variant))"))
        let name = LibraryFolder.variantPreviewVersionName(variant)
        let url = folder.url("\(location)/\(name)")
        try folder.fileSystem.write(Data(version.utf8), to: url)
        noteDate(name, key: item.key, url: url)
    }

    public func readVariantPreview(variant: UUID, version: String, of item: LibraryPhotoItem) throws -> Data? {
        let location = location(of: item)
        let versionURL = folder.url("\(location)/\(LibraryFolder.variantPreviewVersionName(variant))")
        let url = folder.url("\(location)/\(LibraryFolder.variantPreviewName(variant))")
        guard folder.fileSystem.exists(versionURL), folder.fileSystem.exists(url),
              String(decoding: try folder.fileSystem.read(versionURL), as: UTF8.self) == version else { return nil }
        return try folder.fileSystem.read(url)
    }

    /// `<name>.keepers/measured-<hash>.json` and `measured-<hash>.png`.
    public func putMeasurementFile(_ data: Data, named name: String, of item: LibraryPhotoItem) throws {
        let url = folder.url("\(ensureIndexed(item))/\(LibraryFolder.measurementFileName(name))")
        guard !folder.fileSystem.exists(url) else { return }
        try folder.fileSystem.write(data, to: url)
    }

    public func readMeasurementFile(named name: String, of item: LibraryPhotoItem) throws -> Data? {
        let url = folder.url("\(location(of: item))/\(LibraryFolder.measurementFileName(name))")
        guard folder.fileSystem.exists(url) else { return nil }
        return try folder.fileSystem.read(url)
    }

    public func readPreview(of item: LibraryPhotoItem) throws -> Data? {
        try readFile(LibraryFolder.previewFileName, of: item)
    }

    public func readSmallPreview(of item: LibraryPhotoItem) throws -> Data? {
        try readFile(LibraryFolder.smallPreviewFileName, of: item)
    }

    private func readFile(_ name: String, of item: LibraryPhotoItem) throws -> Data? {
        let url = folder.url("\(location(of: item))/\(name)")
        guard folder.fileSystem.exists(url) else { return nil }
        return try folder.fileSystem.read(url)
    }

    public func remove(_ item: LibraryPhotoItem) throws {
        let fs = folder.fileSystem
        let location = location(of: item)
        try fs.remove(folder.url(location))
        for name in [item.original.fileName, item.original.keptRAF].compactMap({ $0 }) {
            try fs.remove(folder.url(originalPath(name, of: item)))
        }
        if index[item.key]?.location == location { index[item.key] = nil }
        keyByLocation[location] = nil
        claims[item.key] = nil
    }

    /// Lists every `.keepers` folder, reads the ones whose files changed, settles conflicts
    /// (provider copies merged and deleted, one frame under two days made one), reports
    /// photos whose folder is gone, and tidies second copies of originals.
    public func changes() throws -> StoreChanges {
        tally = StoreChanges()
        let days = try folder.scan()

        // 1. Each changed folder on its own.
        var results: [FolderResult] = []
        var unchanged: [String: String] = [:]   // location → key
        // Folders that couldn't be read this time: not deleted, just not reported.
        var unreadable = Set<String>()
        for day in days {
            for (dirName, files) in day.libraryPhotos {
                let location = "\(day.path)/\(dirName)"
                tally.looked += 1
                if let key = keyByLocation[location], let entry = index[key], entry.location == location,
                   isUnchanged(entry, files) {
                    unchanged[location] = key
                    continue
                }
                switch readFolder(location, files: files) {
                case .read(let result): results.append(result)
                case .failed: unreadable.insert(location)
                case .noItemYet: break
                }
            }
        }

        // 2. One folder per key: a frame kept on two devices before they synced (different
        // day folders, or a provider's "DSCF1234 (1).keepers") becomes one.
        var byKey: [String: [FolderResult]] = [:]
        for result in results { byKey[result.key, default: []].append(result) }
        for (location, key) in unchanged where byKey[key] != nil {
            if case .read(let result) = readFolder(location, files: (try? folder.fileSystem.list(folder.url(location))) ?? []) {
                byKey[key]!.append(result)
            }
        }
        let dayFiles = Dictionary(days.map { ($0.path, $0.files) }, uniquingKeysWith: { a, _ in a })
        var mergedAway = Set<String>()
        var finals: [FolderResult] = []
        for (_, group) in byKey {
            finals.append(group.count == 1 ? group[0] : mergeLocations(group, dayFiles: dayFiles, mergedAway: &mergedAway))
        }

        // 3. Into the index; photos whose folder is gone were deleted elsewhere.
        var live = Set(unchanged.keys).union(unreadable)
        for result in finals { live.insert(result.location) }
        live.subtract(mergedAway)
        for result in finals {
            register(result)
            tally.changed.append(stored(result))
        }
        for (key, entry) in index where !live.contains(entry.location) {
            index[key] = nil
            keyByLocation[entry.location] = nil
            tally.removed.append(key)
        }

        // 4. Second copies of originals from a provider.
        tidyOriginals(days)

        // 5. The library's own records.
        readSharedRecords()
        return tally
    }

    // MARK: Library-wide records

    private func sharedPath(_ name: String) -> String { "\(LibraryFolder.presetsFolderName)/\(name)" }

    public func readShared(_ record: SharedRecord) throws -> Data? {
        let url = folder.url(sharedPath(record.fileName))
        guard folder.fileSystem.exists(url) else { return nil }
        return try folder.fileSystem.read(url)
    }

    public func writeShared(_ data: Data, as record: SharedRecord) throws {
        let url = folder.url(sharedPath(record.fileName))
        try folder.fileSystem.write(data, to: url)
        if let date = folder.fileSystem.state(of: url).modified { sharedDates[record.fileName] = date }
    }

    /// Reads the records in `Presets/` whose files changed, settling a provider's copies and
    /// conflict versions into the record's own file as a photo's records are.
    private func readSharedRecords() {
        let fs = folder.fileSystem
        let decoder = LibraryCoding.decoder()
        // By the name it's a copy of; a record with any file changed is read whole.
        var byRecord: [SharedRecord: [LibraryFileEntry]] = [:]
        for file in (try? fs.list(folder.url(LibraryFolder.presetsFolderName))) ?? [] {
            guard !file.isDirectory,
                  let record = SharedRecord(fileName: LibraryFolder.originalName(ofCopy: file.name) ?? file.name)
            else { continue }
            byRecord[record, default: []].append(file)
        }
        var dates: [String: Date] = [:]
        for (record, group) in byRecord {
            let unchanged = group.allSatisfy { file in file.modified.map { sharedDates[file.name] == $0 } ?? false }
            if unchanged {
                for file in group { dates[file.name] = file.modified }
                continue
            }
            let url = folder.url(sharedPath(record.fileName))
            if record.hasOneWriter {
                // Its own file is the record; a copy is an older write of the same device's.
                tally.recordsRead += 1
                // Not readable now (still arriving, say): read again at the next sync rather than
                // counted as read.
                guard let data = try? fs.read(url) else { continue }
                tally.shared[record] = data
                // Every file of the group, copies too: a copy left out would read the record
                // again at every sync.
                for file in group { dates[file.name] = file.modified }
                continue
            }
            // A copy that reads as this record: a Shuffle day, or a preset.
            func reads(_ data: Data) -> Bool {
                if case .shuffleDay = record { return (try? decoder.decode(ShuffleDay.self, from: data))?.record == record }
                return (try? decoder.decode(Preset.self, from: data))?.record == record
            }
            var candidates: [Data] = []
            var canonical: Data?
            for file in group {
                tally.recordsRead += 1
                guard let data = try? fs.read(folder.url(sharedPath(file.name))) else { continue }
                if file.name == record.fileName { canonical = data }
                if reads(data) {
                    candidates.append(data)
                } else {
                    Self.log.error("Unreadable \(LibraryFolder.presetsFolderName, privacy: .public)/\(file.name, privacy: .public)")
                }
            }
            let versions = fs.conflictVersions(of: url)
            for data in versions where reads(data) { candidates.append(data) }
            guard !candidates.isEmpty else {
                // Unreadable (from a much newer app, say): passed on as it is, and looked at
                // again only when it changes.
                if let canonical { tally.shared[record] = canonical }
                for file in group where file.name == record.fileName { dates[file.name] = file.modified }
                continue
            }
            func newest<R: MergedRecord>(_ type: R.Type) -> Data {
                LibraryMerge.pick(candidates.compactMap { data in (try? decoder.decode(R.self, from: data)).map { ($0, data) } }).1
            }
            let winner = if case .shuffleDay = record { newest(ShuffleDay.self) } else { newest(Preset.self) }
            if winner != canonical {
                do {
                    try fs.write(winner, to: url)
                } catch {
                    Self.log.error("Writing \(record.fileName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    continue
                }
            }
            for file in group where file.name != record.fileName {
                try? fs.remove(folder.url(sharedPath(file.name)))
                tally.conflictsResolved += 1
            }
            if !versions.isEmpty {
                fs.resolveConflicts(of: url)
                tally.conflictsResolved += versions.count
            }
            tally.shared[record] = winner
            if let date = fs.state(of: url).modified { dates[record.fileName] = date }
        }
        sharedDates = dates
    }

    // MARK: Reading folders

    /// A photos folder as read from the folder.
    struct FolderResult {
        var location: String
        var key: String
        var item: LibraryPhotoItem
        var itemData: Data
        var variants: [UUID: LibraryMerge.Candidate]
        /// Modification dates of the record files and preview, as last listed.
        var dates: [String: Date?]
        /// Variant previews here, and the recipe each was made from.
        var variantPreviews: [UUID: String] = [:]
    }

    private func register(_ result: FolderResult) {
        if let old = index[result.key], old.location != result.location, keyByLocation[old.location] == result.key {
            keyByLocation[old.location] = nil
        }
        index[result.key] = IndexEntry(location: result.location, dates: result.dates.compactMapValues { $0 },
                                       original: result.item.original)
        keyByLocation[result.location] = result.key
    }

    private func stored(_ result: FolderResult) -> StoredPhoto {
        func tag(_ name: String) -> String? {
            result.dates[name].map { date in date.map { String(LibraryCoding.millis($0)) } ?? "present" }
        }
        return StoredPhoto(item: result.item, itemData: result.itemData, variants: result.variants.mapValues(\.data),
                            previewTag: tag(LibraryFolder.previewFileName), smallPreviewTag: tag(LibraryFolder.smallPreviewFileName),
                            variantPreviews: result.variantPreviews)
    }

    private static func isRelevant(_ name: String) -> Bool {
        LibraryFolder.isItemFile(name) || name == LibraryFolder.previewFileName || name == LibraryFolder.smallPreviewFileName
            || LibraryFolder.isVariantFile(name)
            || LibraryFolder.variantPreviewID(versionFile: name) != nil
    }

    /// Nothing changed since the index saw it: the same files with the same dates.
    private func isUnchanged(_ entry: IndexEntry, _ files: [LibraryFileEntry]) -> Bool {
        var count = 0
        for file in files where Self.isRelevant(file.name) {
            guard let seen = entry.dates[file.name], seen == file.modified else { return false }
            count += 1
        }
        return count == entry.dates.count
    }

    /// The ID in a canonical variant file name.
    static func variantID(_ name: String) -> UUID? { LibraryFolder.uuid(in: name, between: "variant-", and: ".json") }

    enum ReadOutcome {
        case read(FolderResult)
        /// Its `item.json` hasn't arrived yet.
        case noItemYet
        /// A record couldn't be read, or the settled item couldn't be written back: tried again
        /// next time, and the photo isn't taken as deleted meanwhile.
        case failed
    }

    /// Reads one `.keepers` folder, folding conflict copies and versions into its records
    /// and writing the settled ones back.
    private func readFolder(_ location: String, files: [LibraryFileEntry]) -> ReadOutcome {
        let fs = folder.fileSystem
        let decoder = LibraryCoding.decoder()
        let known = keyByLocation[location].flatMap { index[$0] }.flatMap { $0.location == location ? $0 : nil }
        func data(_ file: LibraryFileEntry) -> Data? {
            tally.recordsRead += 1
            return try? fs.read(folder.url("\(location)/\(file.name)"))
        }
        func changed(_ file: LibraryFileEntry) -> Bool {
            guard let seen = known?.dates[file.name] else { return true }
            return seen != file.modified
        }
        var wrote = false

        // The item: item.json, its copies and any iCloud conflict versions.
        let itemName = LibraryFolder.itemFileName
        let itemURL = folder.url("\(location)/\(itemName)")
        var items: [(name: String?, item: LibraryPhotoItem, data: Data)] = []
        var itemVersions = 0
        var itemFiles = 0
        for file in files where LibraryFolder.isItemFile(file.name) {
            itemFiles += 1
            guard let d = data(file) else { continue }
            guard let item = try? decoder.decode(LibraryPhotoItem.self, from: d) else {
                Self.log.error("Unreadable \(location, privacy: .public)/\(file.name, privacy: .public)")
                continue
            }
            items.append((file.name, item, d))
            if file.name == itemName, changed(file) {
                for v in fs.conflictVersions(of: itemURL) {
                    if let item = try? decoder.decode(LibraryPhotoItem.self, from: v) { items.append((nil, item, v)) }
                    itemVersions += 1
                }
            }
        }
        guard !items.isEmpty else { return itemFiles == 0 ? .noItemYet : .failed }
        let canonicalItem = items.first { $0.name == itemName }
        let key = canonicalItem?.item.key ?? LibraryMerge.pickItem(items.map { ($0.item, $0.data) }).item.key
        let same = items.filter { $0.item.key == key }
        let winner = LibraryMerge.pickItem(same.map { ($0.item, $0.data) })
        if winner.data != canonicalItem?.data {
            do {
                try fs.write(winner.data, to: itemURL)
                wrote = true
            } catch {
                Self.log.error("Writing \(location, privacy: .public)/item.json failed: \(error.localizedDescription, privacy: .public)")
                return .failed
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
            Self.log.error("\(location, privacy: .public) holds another photo's record (\(candidate.item.key, privacy: .public))")
        }

        // The variants, grouped by the ID inside (a copy's name says little).
        var groups: [UUID: [LibraryMerge.Candidate]] = [:]
        var copies: [UUID: [String]] = [:]
        var inFolder: [UUID: Data] = [:]
        var versions: [UUID: Int] = [:]
        for file in files where LibraryFolder.isVariantFile(file.name) {
            guard let d = data(file), let variant = try? decoder.decode(Variant.self, from: d) else {
                Self.log.error("Unreadable \(location, privacy: .public)/\(file.name, privacy: .public)")
                continue
            }
            let canonical = LibraryFolder.variantFileName(variant.id)
            groups[variant.id, default: []].append(LibraryMerge.Candidate(variant: variant, data: d))
            if file.name == canonical {
                inFolder[variant.id] = d
                if changed(file) {
                    for v in fs.conflictVersions(of: folder.url("\(location)/\(canonical)")) {
                        if let other = try? decoder.decode(Variant.self, from: v), other.id == variant.id {
                            groups[variant.id]!.append(LibraryMerge.Candidate(variant: other, data: v))
                        }
                        versions[variant.id, default: 0] += 1
                    }
                }
            } else if LibraryFolder.originalName(ofCopy: file.name) != nil {
                copies[variant.id, default: []].append(file.name)
            }
        }
        var variants: [UUID: LibraryMerge.Candidate] = [:]
        for (id, group) in groups {
            let final = LibraryMerge.merge(group)
            let canonicalURL = folder.url("\(location)/\(LibraryFolder.variantFileName(id))")
            if final.data != inFolder[id] {
                do {
                    try fs.write(final.data, to: canonicalURL)
                    wrote = true
                } catch {
                    Self.log.error("Writing \(canonicalURL.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    if let d = inFolder[id], let v = try? decoder.decode(Variant.self, from: d) {
                        variants[id] = LibraryMerge.Candidate(variant: v, data: d)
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
        for file in listed where file.name == itemName || file.name == LibraryFolder.previewFileName
            || file.name == LibraryFolder.smallPreviewFileName {
            dates[file.name] = file.modified
        }
        for file in listed where LibraryFolder.isVariantFile(file.name) {
            if let id = Self.variantID(file.name), variants[id] != nil { dates[file.name] = file.modified }
        }
        var previews: [UUID: String] = [:]
        for file in listed {
            guard let id = LibraryFolder.variantPreviewID(versionFile: file.name),
                  let d = try? fs.read(folder.url("\(location)/\(file.name)")) else { continue }
            previews[id] = String(decoding: d, as: UTF8.self)
            dates[file.name] = file.modified
        }
        return .read(FolderResult(location: location, key: key, item: winner.item, itemData: winner.data,
                                  variants: variants, dates: dates, variantPreviews: previews))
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
            // Anything not carried over keeps the loser's folder, to be merged next time.
            var complete = true
            for (id, candidate) in loser.variants {
                let merged = winner.variants[id].map { LibraryMerge.merge([$0, candidate]) } ?? candidate
                if merged.data != winner.variants[id]?.data {
                    do {
                        try fs.write(merged.data, to: folder.url("\(winner.location)/\(LibraryFolder.variantFileName(id))"))
                        winner.variants[id] = merged
                    } catch {
                        Self.log.error("Merging \(loser.location, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                        complete = false
                        continue
                    }
                }
            }
            // The newest item, but with the original as the winning folder has it.
            let picked = LibraryMerge.pickItem([(winner.item, winner.itemData), (loser.item, loser.itemData)])
            if picked.data != winner.itemData, !picked.item.isReadOnly, !winner.item.isReadOnly {
                var item = picked.item
                item.original = winner.item.original
                if let data = try? LibraryCoding.encoder().encode(item),
                   (try? fs.write(data, to: folder.url("\(winner.location)/\(LibraryFolder.itemFileName)"))) != nil {
                    winner.item = item
                    winner.itemData = data
                } else {
                    complete = false
                }
            }
            // Measurement files (named by content: the same name is the same file) the merged item
            // may refer to.
            for file in (try? fs.list(folder.url(loser.location))) ?? [] where LibraryFolder.isMeasurementFile(file.name) {
                let destination = folder.url("\(winner.location)/\(file.name)")
                guard !fs.exists(destination) else { continue }
                do {
                    try fs.write(try fs.read(folder.url("\(loser.location)/\(file.name)")), to: destination)
                } catch {
                    Self.log.error("Merging \(loser.location, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    complete = false
                }
            }
            guard complete else { continue }
            // The loser's original goes, or moves in if the winner's is missing.
            let loserDay = (loser.location as NSString).deletingLastPathComponent
            let pairs = [(winner.item.original.fileName, loser.item.original.fileName)]
                + (winner.item.original.keptRAF.flatMap { w in loser.item.original.keptRAF.map { (w, $0) } }.map { [$0] } ?? [])
            for (w, l) in pairs where "\(winnerDay)/\(w)" != "\(loserDay)/\(l)" {
                guard let lFile = dayFiles[loserDay]?[l] else { continue }
                let wFile = dayFiles[winnerDay]?[w]
                if wFile == nil {
                    guard moved(folder.url("\(loserDay)/\(l)"), to: folder.url("\(winnerDay)/\(w)"), size: lFile.size) else {
                        complete = false
                        continue
                    }
                }
                if wFile == nil || wFile?.size == lFile.size {
                    try? fs.remove(folder.url("\(loserDay)/\(l)"))
                    tally.duplicateOriginalsRemoved += 1
                }
            }
            guard complete else { continue }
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

    /// Copies an original to where it belongs; true only when the copy is there whole, so the
    /// source can go.
    private func moved(_ source: URL, to destination: URL, size: Int64) -> Bool {
        do {
            try folder.fileSystem.copy(source, to: destination)
        } catch {
            Self.log.error("Copying \(source.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        let copied = folder.fileSystem.state(of: destination)
        return copied.exists && copied.size == size
    }

    /// Provider copies of originals ("DSCF1234 (1).RAF", when both devices kept a frame before
    /// syncing): the copy goes when it's the same size as the original; if only the copy is
    /// there, it becomes the original.
    private func tidyOriginals(_ days: [LibraryFolder.Day]) {
        let fs = folder.fileSystem
        var expected: [String: [String: Int64]] = [:]   // day → file name → size (-1: unknown)
        for entry in index.values {
            guard let original = entry.original else { continue }
            expected[entry.day, default: [:]][original.fileName] = original.size
            if let raw = original.keptRAF { expected[entry.day, default: [:]][raw] = -1 }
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
                    guard size < 0 || size == file.size,
                          moved(folder.url("\(day.path)/\(name)"), to: folder.url("\(day.path)/\(base)"), size: file.size)
                    else { continue }
                }
                if (try? fs.remove(folder.url("\(day.path)/\(name)"))) != nil { tally.duplicateOriginalsRemoved += 1 }
            }
        }
    }
}
