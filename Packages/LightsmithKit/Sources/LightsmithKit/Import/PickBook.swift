import Foundation

/// What's selected and what's kept, all by `Shot.key` so it survives reconnecting and never
/// carries over to a different file (or camera) that reuses a DSCF number.
///
/// A selection saves in the background; until it has, it's a pick without a `saved` entry.
/// Deselecting a kept frame removes it from its destination first, so a pick and its keep
/// always go together once the save has landed.
public struct PickBook: Equatable, Sendable {
    /// Selected frames (any number per moment).
    public private(set) var picks: Set<String>
    /// Kept frames: `Shot.key` → the destination's id (the library's key). Kept so nothing
    /// saves twice, and so deselecting can remove it.
    public private(set) var saved: [String: String]
    /// The format each save used (`SaveFormat`), so changing the setting later neither re-saves
    /// anything nor leaves it unclear what was saved. Absent = RAF (saves from before the
    /// setting existed).
    public private(set) var savedFormats: [String: String]
    /// What the Library needs about each selection: name, capture date and the moment it was
    /// picked from. Written when a frame is selected and again when it saves.
    public private(set) var libraryPhotos: [String: LibraryPhotoRecord]

    public init(picks: Set<String> = [], saved: [String: String] = [:],
                savedFormats: [String: String] = [:], libraryPhotos: [String: LibraryPhotoRecord] = [:]) {
        self.picks = picks
        self.saved = saved
        self.savedFormats = savedFormats
        self.libraryPhotos = libraryPhotos
    }

    /// The book as `store` last saved it.
    public init(store: CullingStore) {
        self.init(picks: store.picks, saved: store.saved, savedFormats: store.savedFormats, libraryPhotos: store.libraryPhotos)
    }

    public func isSelected(_ key: String) -> Bool { picks.contains(key) }
    public func isSaved(_ key: String) -> Bool { saved[key] != nil }
    /// Selected but not kept yet (still saving, or cut off by an unplug or the app closing).
    public func isWaiting(_ key: String) -> Bool { picks.contains(key) && saved[key] == nil }

    public mutating func select(_ key: String) {
        picks.insert(key)
    }

    /// Remembers a selected frame's name, date and moment. A frame selected again from a view
    /// that doesn't know its moment keeps the one it was first picked from.
    public mutating func remember(_ key: String, name: String, date: Date?, moment: String?) {
        let old = libraryPhotos[key]
        let record = LibraryPhotoRecord(name: name, date: date, moment: moment ?? old?.moment)
        guard record != old else { return }
        libraryPhotos[key] = record
    }

    /// A save finished. Also (re)selects it: it's kept now, even if it was deselected while
    /// being written.
    public mutating func markSaved(_ key: String, id: String, format: SaveFormat) {
        saved[key] = id
        savedFormats[key] = format.rawValue
        picks.insert(key)
    }

    /// Forgets frames entirely: unselected, not kept, no record.
    public mutating func forget(_ keys: [String]) {
        for key in keys {
            saved[key] = nil
            savedFormats[key] = nil
            picks.remove(key)
            libraryPhotos[key] = nil
        }
    }

    /// Writes what changed since `old` (only those keys, as the app always has).
    public func persist(since old: PickBook, to store: CullingStore) {
        if picks != old.picks { store.picks = picks }
        if saved != old.saved { store.saved = saved }
        if savedFormats != old.savedFormats { store.savedFormats = savedFormats }
        if libraryPhotos != old.libraryPhotos { store.libraryPhotos = libraryPhotos }
    }
}
