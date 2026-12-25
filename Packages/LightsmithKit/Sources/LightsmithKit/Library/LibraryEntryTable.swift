import Foundation

extension LightsmithLibrary {
    /// The catalog's entries by key, remembering which keys changed since the database's mirror
    /// last took them (`LibraryDatabase`), so it rewrites only those photos, and which since
    /// the catalog was last saved, so a save writes only those. Keys the mirror hasn't caught up
    /// with are saved with the catalog (`due`), so a catalog read again starts with them; a
    /// photo missing from the database is found by the mirror's full check.
    struct EntryTable: Sequence {
        private var storage: [String: Entry]
        /// Keys written since `takeChanged()`.
        private var changed: Set<String> = []
        /// Keys taken by a mirror update that hasn't finished writing them (`mirrored()`).
        private var taken: Set<String> = []
        /// Keys whose entry changed (or went) since the catalog was last saved, bookkeeping included.
        private var unsaved: Set<String> = []

        init(_ entries: [String: Entry] = [:], due: Set<String> = []) {
            storage = entries
            changed = due
        }

        /// Keys the database hasn't caught up with yet: saved with the catalog.
        var due: Set<String> { changed.union(taken) }

        subscript(key: String) -> Entry? {
            get { storage[key] }
            _modify {
                changed.insert(key)
                unsaved.insert(key)
                yield &storage[key]
            }
        }

        var keys: Dictionary<String, Entry>.Keys { storage.keys }
        var values: Dictionary<String, Entry>.Values { storage.values }
        var count: Int { storage.count }

        func makeIterator() -> Dictionary<String, Entry>.Iterator { storage.makeIterator() }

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
            guard storage[key] != nil else { return }
            unsaved.insert(key)
            change(&storage[key]!)
        }

        /// The keys to save (each entry, or nil for one that's gone), forgotten until they
        /// change again; `markUnsaved(_:)` puts them back if the save fails.
        mutating func takeUnsaved() -> Set<String> {
            defer { unsaved = [] }
            return unsaved
        }

        mutating func markUnsaved(_ keys: Set<String>) { unsaved.formUnion(keys) }
    }
}
