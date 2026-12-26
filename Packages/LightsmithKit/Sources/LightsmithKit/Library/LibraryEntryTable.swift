import Foundation

extension LightsmithLibrary {
    /// The catalog's entries by key (docs/LIBRARY-DATA-PLAN.md, step 2): read from the database
    /// when they're needed, not all at open.
    ///
    /// Every write goes through the table. An entry written since the catalog was last saved is
    /// held here (`pinned`) and is the truth until the save writes it; any other is the
    /// database's row, kept decoded in a cache of `cacheLimit` entries that only ever holds a
    /// copy of what's stored. The keys are all known (a set, read at open).
    ///
    /// It also remembers which keys changed since the database's mirror last took them, so the
    /// mirror rewrites only those photos (`LibraryMirror.swift`). Keys the mirror hasn't caught
    /// up with are saved with the catalog (`due`), so a catalog read again starts with them; a
    /// photo missing from the database is found by the mirror's full check.
    struct EntryTable {
        /// Where the saved entries are read from; nil: there are none (tests).
        private let database: LibraryDatabase?
        /// Every photo in the catalog.
        private(set) var keys: Set<String>
        /// Entries written since they were last saved.
        private var pinned: [String: Entry]
        /// Saved entries, decoded. A class, so a read can fill it.
        private let cache: EntryCache
        /// Keys written since `takeChanged()`.
        private var changed: Set<String> = []
        /// Keys taken by a mirror update that hasn't finished writing them (`mirrored()`).
        private var taken: Set<String> = []
        /// Keys whose entry changed (or went) since the catalog was last saved, bookkeeping included.
        private var unsaved: Set<String> = []

        /// Saved entries kept decoded: enough for the screens and what's acted on around them.
        static let cacheLimit = 512

        /// `keys`: the photos saved in `database`. `pinned`: entries not saved there (each
        /// counts as unsaved).
        init(database: LibraryDatabase?, keys: Set<String> = [], pinned: [String: Entry] = [:], due: Set<String> = [],
             cacheLimit: Int = EntryTable.cacheLimit) {
            self.database = database
            self.keys = keys.union(pinned.keys)
            self.pinned = pinned
            cache = EntryCache(limit: cacheLimit)
            changed = due
            unsaved = Set(pinned.keys)
        }

        /// Keys the database hasn't caught up with yet: saved with the catalog.
        var due: Set<String> { changed.union(taken) }

        var count: Int { keys.count }
        var isEmpty: Bool { keys.isEmpty }
        func contains(_ key: String) -> Bool { keys.contains(key) }

        subscript(key: String) -> Entry? {
            get {
                guard keys.contains(key) else { return nil }
                if let entry = pinned[key] { return entry }
                return cache.entry(key) { read(key) }
            }
            set { write(newValue, for: key, tracked: true) }
            _modify {
                // Taken out, so it's changed in place rather than copied.
                var entry = take(key)
                let found = entry != nil
                // Nil before and after is no change: a stored entry that didn't read (the
                // database busy, say) isn't written as gone by `entries[key]?.x = y`.
                defer { if found || entry != nil { write(entry, for: key, tracked: true) } }
                yield &entry
            }
        }

        /// Entries the cache holds decoded (for tests).
        var decodedCount: Int { cache.count }

        /// The entry of `key`, out of the table until it's written back.
        private mutating func take(_ key: String) -> Entry? {
            guard keys.contains(key) else { return nil }
            return pinned.removeValue(forKey: key) ?? cache.take(key) ?? read(key)
        }

        private func read(_ key: String) -> Entry? {
            guard let database else { return nil }
            do {
                guard let data = try database.catalogEntry(key) else { return nil }
                guard let entry = Self.decode(data, decoder: cache.decoder) else {
                    LightsmithLibrary.log.error("Catalog entry of \(key, privacy: .public) unreadable")
                    return nil
                }
                return entry
            } catch {
                LightsmithLibrary.log.error("Catalog unreadable: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }

        private static func decode(_ data: Data, decoder: JSONDecoder) -> Entry? {
            (try? PropertyListDecoder().decode(StoredEntry.self, from: data)).flatMap { Entry($0, decoder: decoder) }
        }

        private mutating func write(_ entry: Entry?, for key: String, tracked: Bool) {
            if tracked { changed.insert(key) }
            unsaved.insert(key)
            cache.remove(key)
            pinned[key] = entry
            if entry != nil { keys.insert(key) } else { keys.remove(key) }
        }

        /// What the scans read of the photos `scan` asks for (docs/LIBRARY-DATA-PLAN.md, step 3):
        /// the database's columns, the entries written since the last save in their place.
        /// Throws if the database can't be read, so a scan never takes part of the catalog for
        /// the whole.
        func photos(_ scan: CatalogScan = .every) throws -> [String: LibraryDatabase.CatalogPhoto] {
            var found: [String: LibraryDatabase.CatalogPhoto] = [:]
            for (key, entry) in pinned {
                let photo = LibraryDatabase.CatalogPhoto(key: key, entry: entry)
                if scan.test(photo) { found[key] = photo }
            }
            guard let database, keys.count > pinned.count else { return found }
            for (key, photo) in try database.catalogPhotos(scan) where isSaved(key) { found[key] = photo }
            return found
        }

        /// The item records of `keys` (every photo if nil), from their column, decoded across
        /// the cores, rather than from their entries. Throws as `photos(_:)` does.
        func items(_ keys: Set<String>? = nil) throws -> [String: LibraryPhotoItem] {
            var found = pinned.filter { keys?.contains($0.key) ?? true }.mapValues(\.item)
            guard let database, self.keys.count > pinned.count, keys.map({ $0.count > found.count }) ?? true else { return found }
            let rows = try database.catalogItems(keys).filter { isSaved($0.key) }.map { ($0.key, $0.value) }
            let decoded = parallelChunks(rows.count) { indices in
                let decoder = LibraryCoding.decoder()
                var made: [String: LibraryPhotoItem] = [:]
                for index in indices {
                    if let item = try? decoder.decode(LibraryPhotoItem.self, from: rows[index].1) { made[rows[index].0] = item }
                }
                return made
            }
            found.merge(decoded) { a, _ in a }
            return found
        }

        /// A photo whose database row is its entry (not written since, nor gone).
        private func isSaved(_ key: String) -> Bool { keys.contains(key) && pinned[key] == nil }

        /// The keys changed since last asked, and forgets them once `mirrored()` says they're
        /// written (until then they still count as `due`).
        mutating func takeChanged() -> Set<String> {
            defer { taken.formUnion(changed); changed = [] }
            return changed
        }

        /// The keys last taken are in the database (or marked changed again).
        mutating func mirrored() { taken = [] }

        /// A key to rewrite though its entry didn't change (its preview or original did).
        mutating func touch(_ key: String) { changed.insert(key) }

        /// Changes an entry's bookkeeping, which the mirror doesn't show (what was sent, whether
        /// the original was seen), without marking it changed. Nothing if there's no entry.
        mutating func untracked(_ key: String, _ change: (inout Entry) -> Void) {
            guard var entry = take(key) else { return }
            change(&entry)
            write(entry, for: key, tracked: false)
        }

        /// The keys to save (each entry, or nil for one that's gone), forgotten until they
        /// change again; `markUnsaved(_:)` puts them back if the save fails, `saved(_:)` lets
        /// their entries go once it succeeds.
        mutating func takeUnsaved() -> Set<String> {
            defer { unsaved = [] }
            return unsaved
        }

        mutating func markUnsaved(_ keys: Set<String>) { unsaved.formUnion(keys) }

        /// `keys` are saved as they are: their entries are the database's now, read again when
        /// they're next needed. (A key written again since is unsaved again, and stays.)
        mutating func saved(_ keys: Set<String>) {
            for key in keys where !unsaved.contains(key) { pinned[key] = nil }
        }
    }

    /// The table's decoded copies of saved entries, the least recently used let go past `limit`.
    /// Only the library's actor uses it.
    final class EntryCache {
        private let limit: Int
        private var entries: [String: (entry: Entry, used: Int)] = [:]
        private var clock = 0
        /// For reading entries, kept: a miss is one per photo slot scrolled past what's held.
        let decoder = LibraryCoding.decoder()

        init(limit: Int) { self.limit = limit }

        var count: Int { entries.count }

        /// The entry of `key`, read and kept if it isn't here (nil from `read` isn't kept).
        func entry(_ key: String, read: () -> Entry?) -> Entry? {
            clock += 1
            if let hit = entries[key] {
                entries[key]?.used = clock
                return hit.entry
            }
            guard let entry = read() else { return nil }
            put(entry, for: key)
            return entry
        }

        func put(_ entry: Entry, for key: String) {
            clock += 1
            entries[key] = (entry, clock)
            guard entries.count > limit else { return }
            // A quarter at a time, so a scan through more than fit doesn't sort on every read.
            for (old, _) in entries.sorted(by: { $0.value.used < $1.value.used }).prefix(max(1, limit / 4)) {
                entries[old] = nil
            }
        }

        func remove(_ key: String) { entries[key] = nil }

        func take(_ key: String) -> Entry? { entries.removeValue(forKey: key)?.entry }
    }
}
