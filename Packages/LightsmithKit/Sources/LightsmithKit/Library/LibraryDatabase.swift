import Foundation
import GRDB
import Synchronization

/// The library's database on this device (docs/LIBRARY-INDEX-PLAN.md): a cache, never the
/// truth. It mirrors what the Library screens need from the catalog's records (each photo and
/// its variants, with their previews' versions and shapes), so listing the library reads no
/// files and asks the store nothing. `LightsmithLibrary.updateMirror` keeps it up to date, a
/// photo at a time; `LibraryFeed` reads it.
///
/// It also holds the catalog, this device's copy of the records (`LibraryCatalogStore.swift`).
/// Deleting it costs a full sync: the next reconcile reads the store again (and the outbox, in
/// its own files, still sends this device's writes). This device's own bookkeeping goes with
/// it, as it did with a lost `catalog.plist` (shared previews it still owed, what it had
/// seen). It's kept out of device backups.
public final class LibraryDatabase: Sendable {
    let pool: DatabasePool
    public let url: URL
    /// This device (`DeviceID.id`, as a string): whose index rows it sends (`IndexMonthFile`).
    let device: String
    /// Made now (there was none, or it was unusable): what came from other devices (their
    /// index files) must be read again.
    let isNew: Bool
    /// Feature prints decoded for More Like This (`LibrarySimilar.swift`), kept between searches.
    let prints = Mutex<[String: LibraryDatabase.CachedPrint]>([:])

    /// Opens (or makes) the database at `url`. One that can't be opened or brought up to date
    /// is deleted and made again: it holds nothing that isn't elsewhere.
    public init(url: URL, device: String) throws {
        self.url = url
        self.device = device
        let existed = FileManager.default.fileExists(atPath: url.path)
        do {
            pool = try Self.open(url)
            isNew = !existed
            if isNew { LightsmithLibrary.log.notice("Library database made: \(url.lastPathComponent, privacy: .public)") }
        } catch let error as DatabaseError where [.SQLITE_BUSY, .SQLITE_LOCKED].contains(error.resultCode.primaryResultCode) {
            // In use (a library on the same catalog still closing): not broken, so not deleted
            // from under the connection that holds it.
            throw error
        } catch {
            LightsmithLibrary.log.error("Library database unusable, made again: \(error.localizedDescription, privacy: .public)")
            Self.remove(url)
            pool = try Self.open(url)
            isNew = true
        }
    }

    private static func open(_ url: URL) throws -> DatabasePool {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        // Another library on the same catalog (one closing as the next opens) may be writing.
        configuration.busyMode = .timeout(5)
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        try migrator.migrate(pool)
        // Rows an older build wrote since (it opens this database without complaint).
        try pool.write { try fillCatalogColumns($0) }
        excludeFromBackup(url)
        return pool
    }

    /// A database file and the files SQLite keeps beside it.
    static func files(_ url: URL) -> [URL] {
        ["", "-wal", "-shm", "-journal"].map { URL(fileURLWithPath: url.path + $0) }
    }

    /// Deletes a database that can't be used, to make it again.
    static func remove(_ url: URL) {
        for file in files(url) { try? FileManager.default.removeItem(at: file) }
    }

    private static func excludeFromBackup(_ url: URL) {
        for var file in files(url) where FileManager.default.fileExists(atPath: file.path) {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? file.setResourceValues(values)
        }
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1: mirror") { db in
            try db.create(table: "photo") { t in
                t.primaryKey("key", .text)
                t.column("name", .text).notNull()
                t.column("captureDate", .double)
                t.column("mainVariant", .text).notNull()
                t.column("originalStatus", .text).notNull()
                t.column("camera", .blob)
            }
            try db.create(table: "variant") { t in
                t.primaryKey("id", .text)
                t.column("key", .text).notNull().indexed().references("photo", onDelete: .cascade)
                t.column("position", .integer).notNull()
                t.column("name", .text).notNull()
                t.column("change", .text).notNull()
                t.column("previewVersion", .text).notNull()
                t.column("previewIsStandIn", .boolean).notNull()
                t.column("exportState", .text).notNull()
                t.column("isMain", .boolean).notNull()
                t.column("isEdited", .boolean).notNull()
                t.column("aspect", .double)
            }
        }
        migrator.registerMigration("v2: index by device") { db in
            // Camera fields as columns, for filters. The mirror is rebuilt to fill them.
            // (Variants first: foreign keys are off in migrations, so nothing cascades.)
            try db.execute(sql: "DELETE FROM variant")
            try db.execute(sql: "DELETE FROM photo")
            try db.alter(table: "photo") { t in
                t.add(column: "cameraModel", .text)
                t.add(column: "lens", .text)
                t.add(column: "aperture", .double)
                t.add(column: "focalLength", .double)
                t.add(column: "iso", .integer)
                t.add(column: "filmSimulation", .text)
            }
            try db.create(index: "photo_captureDate", on: "photo", columns: ["captureDate"])
            // The index (`PhotoAnalysis`): each device's row of each photo. No link to `photo`,
            // since another device's rows may come first.
            try db.create(table: "analysis") { t in
                t.column("key", .text).notNull()
                t.column("device", .text).notNull()
                t.column("version", .integer).notNull()
                t.column("change", .text).notNull()
                t.column("previewPixels", .integer).notNull()
                t.column("analysedAt", .double).notNull()
                t.column("aesthetics", .double)
                t.column("isUtility", .boolean)
                t.column("sharpness", .double)
                t.column("faceQuality", .double)
                t.column("faceCount", .integer).notNull()
                t.column("eyesOpen", .double)
                t.column("shadowsClipped", .double).notNull()
                t.column("highlightsClipped", .double).notNull()
                t.column("brightness", .double).notNull()
                t.column("saturation", .double).notNull()
                t.column("hue", .double)
                t.column("light", .text)
                t.column("keywords", .text).notNull()
                t.column("printRevision", .integer)
                t.column("print", .blob)
                t.primaryKey(["key", "device"])
            }
            // Each photo's row to read (`PhotoAnalysis.isBetter`): one for the main variant's
            // current change first, then the newer version, the bigger preview, the newer date.
            try db.execute(sql: """
                CREATE VIEW best AS
                SELECT a.* FROM analysis a
                WHERE a.rowid = (
                    SELECT b.rowid FROM analysis b
                    LEFT JOIN variant v ON v.key = b.key AND v.isMain = 1
                    WHERE b.key = a.key
                    ORDER BY (b.change = v.change) DESC, b.version DESC, b.previewPixels DESC, b.analysedAt DESC
                    LIMIT 1)
                """)
            // `PhotoAnalysis.keywords` by label, for filters.
            try db.create(table: "keyword") { t in
                t.column("key", .text).notNull()
                t.column("device", .text).notNull()
                t.column("label", .text).notNull().indexed()
                t.column("confidence", .double).notNull()
                t.primaryKey(["key", "device", "label"])
            }
            // This device's photos that couldn't be measured at a change (no preview, unreadable),
            // so they aren't tried again until they change.
            try db.create(table: "failure") { t in
                t.primaryKey("key", .text)
                t.column("change", .text).notNull()
                t.column("version", .integer).notNull()
            }
        }
        migrator.registerMigration("v3: index files") { db in
            // Rows the step 2 build wrote with `analysedAt` as text: seconds since 1970, as now.
            try db.execute(sql: """
                UPDATE analysis SET analysedAt = (julianday(analysedAt) - 2440587.5) * 86400.0
                WHERE typeof(analysedAt) = 'text'
                """)
            // What this device last sent of each month's index file (`indexMonthsToSend`).
            try db.create(table: "indexSent") { t in
                t.primaryKey("month", .text)
                t.column("digest", .text).notNull()
            }
            // Which of another device's files each of its rows came from, so a file read again
            // drops the photos it no longer holds (deleted, or moved to another month).
            try db.create(table: "indexFile") { t in
                t.column("device", .text).notNull()
                t.column("key", .text).notNull()
                t.column("month", .text).notNull()
                t.primaryKey(["device", "key"])
            }
        }
        migrator.registerMigration("v4: catalog") { db in
            // The catalog (docs/LIBRARY-INDEX-PLAN.md, step 5): one row per photo, its records
            // and this device's bookkeeping as a binary plist (`LightsmithLibrary.StoredEntry`).
            try db.create(table: "catalogEntry") { t in
                t.primaryKey("key", .text)
                t.column("entry", .blob).notNull()
            }
            // The rest of the catalog, small lists rewritten whole on each save: the presets'
            // and refined stocks' records (`data`), and sets of keys (no `data`).
            try db.create(table: "catalogList") { t in
                t.column("kind", .text).notNull()
                t.column("id", .text).notNull()
                t.column("data", .blob)
                t.primaryKey(["kind", "id"])
            }
        }
        migrator.registerMigration("v5: edit state") { db in
            // For the edit-state filters. The mirror is rebuilt to fill them (the catalog is
            // untouched: deleting photos removes only their mirrored rows).
            try db.alter(table: "variant") { t in
                t.add(column: "edit", .text).notNull().defaults(to: "")
                t.add(column: "hasMasks", .boolean).notNull().defaults(to: false)
                t.add(column: "autoMissed", .boolean).notNull().defaults(to: false)
            }
            // Variants first: migrations run with foreign keys off, so deleting photos doesn't
            // cascade, and rows left pointing at no photo fail the check at the end (the whole
            // database, catalog and all, would be deleted and made again).
            try db.execute(sql: "DELETE FROM variant")
            try db.execute(sql: "DELETE FROM photo")
        }
        migrator.registerMigration("v6: catalog columns") { db in
            // What the library's scans read without decoding entries (docs/LIBRARY-DATA-PLAN.md).
            try addCatalogColumns(db)
        }
        return migrator
    }

    // MARK: Rows

    /// A photo as mirrored.
    struct PhotoRow: Codable, Equatable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "photo"
        var key: String
        var name: String
        /// Seconds since 1970, as stored exactly (a `Date` column would round it).
        var captureDate: Double?
        var mainVariant: String
        var originalStatus: String
        var camera: Data?
        // The camera's fields as columns, for filters.
        var cameraModel: String?
        var lens: String?
        var focalLength: Double?
        var aperture: Double?
        var iso: Int?
        var filmSimulation: String?
    }

    /// A live variant as mirrored.
    struct VariantRow: Codable, Equatable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "variant"
        var id: String
        var key: String
        /// Its place among the photo's variants, oldest first.
        var position: Int
        var name: String
        var change: String
        var previewVersion: String
        /// The full preview stands in for a small one not made yet.
        var previewIsStandIn: Bool
        var exportState: String
        var isMain: Bool
        /// Written as ever (v1's column); `edit` says more and is what's read.
        var isEdited: Bool
        var aspect: Double?
        /// `LibraryListing.VariantEntry.Edit`.
        var edit: String
        var hasMasks: Bool
        var autoMissed: Bool
    }

    /// One photo's rows.
    struct Mirrored: Equatable {
        var photo: PhotoRow
        var variants: [VariantRow]
    }

    /// The mirrored photos of `keys` (every photo if nil), by key.
    func mirrored(_ keys: Set<String>?) throws -> [String: Mirrored] {
        try pool.read { db in
            let photos: [PhotoRow]
            let variants: [VariantRow]
            // Many keys (a rebuild, every original checked): all the rows, filtered here, rather
            // than an `IN` list past SQLite's limit on bound values.
            if let keys, keys.count > 500 {
                photos = try PhotoRow.fetchAll(db).filter { keys.contains($0.key) }
                variants = try VariantRow.fetchAll(db).filter { keys.contains($0.key) }
            } else if let keys {
                guard !keys.isEmpty else { return [:] }
                photos = try PhotoRow.filter(keys: Array(keys)).fetchAll(db)
                variants = try VariantRow.filter(keys.contains(Column("key"))).fetchAll(db)
            } else {
                photos = try PhotoRow.fetchAll(db)
                variants = try VariantRow.fetchAll(db)
            }
            return Self.grouped(photos, variants)
        }
    }

    /// Each photo with its variants, by key.
    private static func grouped(_ photos: [PhotoRow], _ variants: [VariantRow]) -> [String: Mirrored] {
        var found = Dictionary(uniqueKeysWithValues: photos.map { ($0.key, Mirrored(photo: $0, variants: [])) })
        for variant in variants { found[variant.key]?.variants.append(variant) }
        for key in found.keys { found[key]?.variants.sort { $0.position < $1.position } }
        return found
    }

    /// The newest photos, for the first screens at launch (docs/LIBRARY-DATA-PLAN.md, step 4):
    /// the newest `count`, with every photo of the last day they reach (`calendar`'s days, as
    /// the listing groups them). Nil if that's the whole library.
    func firstPage(_ count: Int, calendar: Calendar = .current) throws -> [String: Mirrored]? {
        try pool.read { db in
            guard count > 0, let last = try Double.fetchOne(db, sql: """
                SELECT captureDate FROM photo WHERE captureDate IS NOT NULL ORDER BY captureDate DESC LIMIT 1 OFFSET ?
                """, arguments: [count - 1]) else { return nil }
            let start = calendar.startOfDay(for: Date(timeIntervalSince1970: last)).timeIntervalSince1970
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM photo WHERE captureDate IS NULL OR captureDate < ?)",
                                    arguments: [start]) == true else { return nil }
            let photos = try PhotoRow.filter(Column("captureDate") >= start).fetchAll(db)
            let variants = try VariantRow.fetchAll(db, sql: """
                SELECT variant.* FROM variant JOIN photo ON photo.key = variant.key WHERE photo.captureDate >= ?
                """, arguments: [start])
            return Self.grouped(photos, variants)
        }
    }

    /// Every mirrored photo's original status, by key: what a full check compares, without
    /// reading every row.
    func statuses() throws -> [String: String] {
        try pool.read { db in
            var found: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT key, originalStatus FROM photo") { found[row["key"]] = row["originalStatus"] }
            return found
        }
    }

    /// Writes `changes` in one transaction: a photo's rows replaced, or removed for nil.
    /// `gone`: photos no longer in the catalog, whose index rows go too (one only without a
    /// live variant for now keeps them).
    func write(_ changes: [String: Mirrored?], gone: Set<String> = []) throws {
        guard !changes.isEmpty else { return }
        try pool.write { db in
            for (key, mirrored) in changes {
                try PhotoRow.deleteOne(db, key: key)
                // Changed (a preview came, say): worth measuring again if it failed here.
                try db.cachedStatement(sql: "DELETE FROM failure WHERE key = ?").execute(arguments: [key])
                guard let mirrored else {
                    // Gone: so is what the index knew of it.
                    if gone.contains(key) { try Self.deleteRows(of: key, device: nil, db) }
                    continue
                }
                try mirrored.photo.insert(db)
                for variant in mirrored.variants { try variant.insert(db) }
            }
        }
    }
}
