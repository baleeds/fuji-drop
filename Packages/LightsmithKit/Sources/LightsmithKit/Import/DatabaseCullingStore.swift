import Foundation
import GRDB

/// Culling's memory in its own small database (docs/LIBRARY-INDEX-PLAN.md, step 4), not in
/// UserDefaults: picks, what's kept and how, each selection's name, date and moment, and the
/// merged groups. Those grow with every card culled (thousands at 10,000 photos), and
/// UserDefaults rewrote each whole list on every change and loaded them all at launch; here a
/// change writes only the rows it touched. Its own file, not the library's database: culling
/// comes before any library (and outlives switching one). The Moments setting stays a setting
/// (UserDefaults).
///
/// The first open takes in what UserDefaults has (`UserDefaultsCullingStore`'s keys), then
/// removes those keys.
public final class DatabaseCullingStore: CullingStore {
    private let queue: DatabaseQueue
    private let defaults: UserDefaults
    private let settings: UserDefaultsCullingStore
    /// False when only an in-memory database could be made: UserDefaults then keeps its lists.
    private let persistent: Bool

    private var cachedPicks: Set<String>
    private var cachedSaved: [String: String]
    private var cachedFormats: [String: String]
    private var cachedPhotos: [String: LibraryPhotoRecord]
    private var cachedMerges: Set<String>

    /// Next to the libraries' catalogs.
    public static var defaultURL: URL { URL.applicationSupportDirectory.appendingPathComponent("Culling.sqlite") }

    /// Opens (or makes) the store at `url`. One that can't be opened is made again (its picks
    /// waiting to save are lost; kept photos are in the library either way).
    public init(url: URL = defaultURL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = UserDefaultsCullingStore(defaults: defaults)
        let queue: DatabaseQueue
        var persistent = true
        do {
            queue = try Self.open(url)
        } catch let error as DatabaseError where [.SQLITE_BUSY, .SQLITE_LOCKED].contains(error.resultCode.primaryResultCode) {
            // In use (another window's store writing): not broken, so not deleted. In memory for
            // this launch, starting from what the file holds (read only), so culling still shows
            // its picks; this launch's changes aren't saved.
            LightsmithLibrary.log.error("Culling store busy, in memory this launch: \(error.localizedDescription, privacy: .public)")
            queue = try! DatabaseQueue()
            try? Self.migrator.migrate(queue)
            var readOnly = Configuration()
            readOnly.readonly = true
            if let file = try? DatabaseQueue(path: url.path, configuration: readOnly),
               let rows = try? file.read({ db in try Row.fetchAll(db, sql: "SELECT kind, key, value FROM entry") }) {
                try? queue.write { db in
                    for row in rows {
                        try db.execute(sql: "INSERT OR REPLACE INTO entry (kind, key, value) VALUES (?, ?, ?)",
                                       arguments: [row["kind"] as String, row["key"] as String, row["value"] as String?])
                    }
                }
            }
            persistent = false
        } catch {
            LightsmithLibrary.log.error("Culling store unusable, made again: \(error.localizedDescription, privacy: .public)")
            LibraryDatabase.remove(url)
            if let reopened = try? Self.open(url) {
                queue = reopened
            } else {
                // In memory if even that fails: culling still works for this launch.
                queue = try! DatabaseQueue()
                try? Self.migrator.migrate(queue)
                persistent = false
            }
        }
        self.queue = queue
        self.persistent = persistent
        let rows = (try? queue.read { db in try Row.fetchAll(db, sql: "SELECT kind, key, value FROM entry") }) ?? []
        var picks = Set<String>(), saved: [String: String] = [:], formats: [String: String] = [:]
        var photos: [String: LibraryPhotoRecord] = [:], merges = Set<String>()
        let decoder = JSONDecoder()
        for row in rows {
            let key: String = row["key"], value: String? = row["value"]
            switch Kind(rawValue: row["kind"]) {
            case .pick: picks.insert(key)
            case .saved: saved[key] = value
            case .format: formats[key] = value
            case .photo:
                if let data = value?.data(using: .utf8), let record = try? decoder.decode(LibraryPhotoRecord.self, from: data) {
                    photos[key] = record
                }
            case .merge: merges.insert(key)
            case nil: break
            }
        }
        (cachedPicks, cachedSaved, cachedFormats, cachedPhotos, cachedMerges) = (picks, saved, formats, photos, merges)
        takeInDefaults()
    }

    private enum Kind: String {
        case pick, saved, format, photo, merge
    }

    /// Backed up, unlike the library's database: picks not yet kept are only here.
    private static func open(_ url: URL) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        // Each change commits on the main actor (a tap's pick): WAL with NORMAL syncs doesn't
        // wait on the disk for each one, and a crash loses at most the last few.
        configuration.journalMode = .wal
        // Another store on the same file (a second window) may be writing.
        configuration.busyMode = .timeout(5)
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA synchronous = NORMAL") }
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        try migrator.migrate(queue)
        return queue
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1: culling") { db in
            // One row per entry of each of culling's lists; `value` as the list holds it.
            try db.create(table: "entry") { t in
                t.column("kind", .text).notNull()
                t.column("key", .text).notNull()
                t.column("value", .text)
                t.primaryKey(["kind", "key"])
            }
        }
        return migrator
    }

    /// What UserDefaults still holds (an install from before this store), taken in once and
    /// then removed there.
    private func takeInDefaults() {
        let keys = [UserDefaultsCullingStore.picksKey, UserDefaultsCullingStore.savedKey,
                    UserDefaultsCullingStore.savedFormatsKey, UserDefaultsCullingStore.photosKey,
                    UserDefaultsCullingStore.mergesKey]
        guard keys.contains(where: { defaults.object(forKey: $0) != nil }) else { return }
        // Anything already here wins over the old copy.
        let picks = cachedPicks.union(settings.picks), merges = cachedMerges.union(settings.merges)
        let saved = cachedSaved.merging(settings.saved) { mine, _ in mine }
        let formats = cachedFormats.merging(settings.savedFormats) { mine, _ in mine }
        let photos = cachedPhotos.merging(settings.libraryPhotos) { mine, _ in mine }
        do {
            try queue.write { db in
                try write(.pick, Self.asDictionary(picks), over: [:], db)
                try write(.saved, saved, over: [:], db)
                try write(.format, formats, over: [:], db)
                try write(.photo, encoded(photos), over: [:], db)
                try write(.merge, Self.asDictionary(merges), over: [:], db)
            }
        } catch {
            LightsmithLibrary.log.error("Culling's lists not taken in: \(error.localizedDescription, privacy: .public)")
            return
        }
        (cachedPicks, cachedSaved, cachedFormats, cachedPhotos, cachedMerges) = (picks, saved, formats, photos, merges)
        // Taken into a database that dies with this launch: the old copy is still the only one.
        guard persistent else { return }
        for key in keys { defaults.removeObject(forKey: key) }
    }

    /// Writes the entries of `kind` that differ between `old` and `new`.
    private func write(_ kind: Kind, _ new: [String: String], over old: [String: String], _ db: Database) throws {
        let delete = try db.cachedStatement(sql: "DELETE FROM entry WHERE kind = ? AND key = ?")
        for key in old.keys where new[key] == nil { try delete.execute(arguments: [kind.rawValue, key]) }
        let upsert = try db.cachedStatement(sql: "INSERT OR REPLACE INTO entry (kind, key, value) VALUES (?, ?, ?)")
        for (key, value) in new where old[key] != value { try upsert.execute(arguments: [kind.rawValue, key, value]) }
    }

    /// Writes the entries of a set-like `kind` that came or went.
    private func change(_ kind: Kind, from old: Set<String>, to new: Set<String>) {
        guard old != new else { return }
        change(kind, from: Self.asDictionary(old.subtracting(new)), to: Self.asDictionary(new.subtracting(old)))
    }

    private func change(_ kind: Kind, from old: [String: String], to new: [String: String]) {
        do {
            try queue.write { db in try write(kind, new, over: old, db) }
        } catch {
            LightsmithLibrary.log.error("Culling's \(kind.rawValue, privacy: .public) list not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func asDictionary(_ set: Set<String>) -> [String: String] { set.reduce(into: [:]) { $0[$1] = "" } }

    private func encoded(_ photos: [String: LibraryPhotoRecord]) -> [String: String] {
        let encoder = JSONEncoder()
        return photos.compactMapValues { (try? encoder.encode($0)).flatMap { String(data: $0, encoding: .utf8) } }
    }

    // MARK: CullingStore

    public var picks: Set<String> {
        get { cachedPicks }
        set {
            change(.pick, from: cachedPicks, to: newValue)
            cachedPicks = newValue
        }
    }

    public var saved: [String: String] {
        get { cachedSaved }
        set {
            change(.saved, from: cachedSaved, to: newValue)
            cachedSaved = newValue
        }
    }

    public var savedFormats: [String: String] {
        get { cachedFormats }
        set {
            change(.format, from: cachedFormats, to: newValue)
            cachedFormats = newValue
        }
    }

    public var libraryPhotos: [String: LibraryPhotoRecord] {
        get { cachedPhotos }
        set {
            // Only the records that changed are encoded: the old ones that went or changed, the
            // new ones that came or changed.
            let old = encoded(cachedPhotos.filter { newValue[$0.key] != $0.value })
            let new = encoded(newValue.filter { cachedPhotos[$0.key] != $0.value })
            change(.photo, from: old, to: new)
            cachedPhotos = newValue
        }
    }

    public var grouper: MomentGrouper {
        get { settings.grouper }
        set { settings.grouper = newValue }
    }

    public var merges: Set<String> {
        get { cachedMerges }
        set {
            change(.merge, from: cachedMerges, to: newValue)
            cachedMerges = newValue
        }
    }
}
