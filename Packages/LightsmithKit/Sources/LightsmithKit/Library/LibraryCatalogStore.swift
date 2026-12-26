import Foundation
import GRDB

/// The catalog in the library's database (docs/LIBRARY-INDEX-PLAN.md, step 5): each photo's
/// records a row, so a save writes the photos that changed rather than the whole catalog.
/// Beside each row's entry, the columns the library's scans read without decoding it
/// (docs/LIBRARY-DATA-PLAN.md, step 1): written with the entry, from it.
extension LibraryDatabase {
    /// One of the catalog's lists, by id: record bytes, or nil for a set of keys.
    typealias CatalogListRows = [String: Data?]

    /// The catalog's lists as stored, by kind.
    typealias CatalogLists = [CatalogList: CatalogListRows]

    /// The catalog's lists (`catalogList.kind`).
    enum CatalogList: String {
        case preset, refinedStock, stockVersion, shuffleDay
        /// Keys: photos whose shared preview this device writes; photos the mirror hasn't caught up with.
        case sharedPreviewDue, mirrorDue
    }

    /// What the scans read of one photo of the catalog (`catalogEntry`'s columns and its
    /// `catalogVariant` rows), without its entry.
    struct CatalogPhoto: Equatable, Sendable {
        var key: String
        /// Seconds since 1970, as `PhotoRow.captureDate`.
        var captureDate: Double?
        /// As the record names it: it may be deleted (`liveMain`).
        var mainVariant: UUID?
        var previewTag: String?
        var smallPreviewTag: String?
        var originalSeen: Bool
        /// Seconds since 1970.
        var firstSeen: Double
        /// Live variants, in the order they were made (`LightsmithLibrary.variants(of:)`).
        var variants: [CatalogVariant]

        /// The main variant, or the first live one if the main was deleted: `Entry.liveMain`'s
        /// rule, for the columns.
        var liveMain: CatalogVariant? {
            variants.first { $0.id == mainVariant } ?? variants.first
        }

        /// `liveMain`, as a variant of this photo.
        var mainRef: VariantRef? { liveMain.map { VariantRef(key: key, id: $0.id) } }
    }

    /// A live variant as the scans read it.
    struct CatalogVariant: Equatable, Sendable {
        var id: UUID
        /// Seconds since 1970.
        var created: Double
        /// The refined stock version its recipe is on (`EditSettings.refinedVersion`).
        var refinedVersion: String?
        var autoMissed: Bool
    }

    /// One photo as the catalog stores it: its entry (`LightsmithLibrary.StoredEntry`, a binary
    /// plist), its item record's bytes, and its columns.
    struct CatalogRow: Sendable {
        var photo: CatalogPhoto
        var entry: Data
        var item: Data
    }

    /// The `catalogList` row that says a catalog has been stored here: a database without it
    /// has none (made anew, or from before the catalog moved here).
    private static let storedMarker = "stored"

    /// The catalog's keys and lists, or nil if none has been stored here.
    func catalog() throws -> (keys: Set<String>, lists: CatalogLists)? {
        try pool.read { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM catalogList WHERE kind = ?", arguments: [Self.storedMarker]) == true
            else { return nil }
            let keys = Set(try String.fetchAll(db, sql: "SELECT key FROM catalogEntry"))
            var lists: CatalogLists = [:]
            for row in try Row.fetchAll(db, sql: "SELECT kind, id, data FROM catalogList") {
                guard let kind = CatalogList(rawValue: row["kind"]) else { continue }
                lists[kind, default: [:]].updateValue(row["data"], forKey: row["id"])
            }
            return (keys, lists)
        }
    }

    /// The stored entry of one photo.
    func catalogEntry(_ key: String) throws -> Data? {
        try pool.read { try Data.fetchOne($0, sql: "SELECT entry FROM catalogEntry WHERE key = ?", arguments: [key]) }
    }

    /// The stored entries of `keys` (every photo if nil), by key.
    func catalogEntries(_ keys: Set<String>? = nil) throws -> [String: Data] { try catalogBlobs("entry", keys) }

    /// The item records of `keys` (every photo if nil), as stored, by key.
    func catalogItems(_ keys: Set<String>? = nil) throws -> [String: Data] { try catalogBlobs("item", keys) }

    private func catalogBlobs(_ column: String, _ keys: Set<String>?) throws -> [String: Data] {
        try pool.read { db in
            var found: [String: Data] = [:]
            // The keys as one JSON value: no limit on how many.
            let rows = try keys.map { keys in
                try Row.fetchCursor(db, sql: "SELECT key, \(column) FROM catalogEntry WHERE key IN (SELECT value FROM json_each(?))",
                                    arguments: [String(decoding: try JSONEncoder().encode(Array(keys)), as: UTF8.self)])
            } ?? Row.fetchCursor(db, sql: "SELECT key, \(column) FROM catalogEntry")
            while let row = try rows.next() { found[row["key"]] = row[column] }
            return found
        }
    }

    /// The columns of the photos `scan` asks for, by key.
    func catalogPhotos(_ scan: CatalogScan = .every) throws -> [String: CatalogPhoto] {
        try pool.read { db in
            let condition = scan.condition.map { "WHERE \($0)" } ?? ""
            var photos: [String: CatalogPhoto] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT key, captureDate, mainVariant, previewTag, smallPreviewTag, originalSeen, firstSeen FROM catalogEntry e \(condition)
                """, arguments: scan.arguments) {
                let key: String = row["key"]
                photos[key] = CatalogPhoto(key: key, captureDate: row["captureDate"], mainVariant: UUID(uuidString: row["mainVariant"]),
                                           previewTag: row["previewTag"], smallPreviewTag: row["smallPreviewTag"],
                                           originalSeen: row["originalSeen"], firstSeen: row["firstSeen"], variants: [])
            }
            let ofThose = scan.condition.map { " WHERE key IN (SELECT key FROM catalogEntry e WHERE \($0))" } ?? ""
            for row in try Row.fetchAll(db, sql: """
                SELECT key, id, created, refinedVersion, autoMissed FROM catalogVariant\(ofThose) ORDER BY key, created, id
                """, arguments: scan.arguments) {
                guard let id = UUID(uuidString: row["id"]) else { continue }
                photos[row["key"]]?.variants.append(CatalogVariant(id: id, created: row["created"],
                                                                   refinedVersion: row["refinedVersion"], autoMissed: row["autoMissed"]))
            }
            return photos
        }
    }

    /// Writes the photos that changed (nil: the photo is gone) and replaces the lists given,
    /// and marks the catalog stored. `replacing` clears every photo first (a whole catalog
    /// taken in).
    func saveCatalog(_ rows: [String: CatalogRow?], lists: CatalogLists, replacing: Bool = false) throws {
        try pool.write { db in
            if replacing {
                try db.execute(sql: "DELETE FROM catalogEntry")
                try db.execute(sql: "DELETE FROM catalogVariant")
            }
            for (key, row) in rows {
                if let row { try Self.write(row, db) } else { try Self.deleteCatalogRow(key, db) }
            }
            let insert = try db.cachedStatement(sql: "INSERT OR REPLACE INTO catalogList (kind, id, data) VALUES (?, ?, ?)")
            for (kind, rows) in lists {
                try db.execute(sql: "DELETE FROM catalogList WHERE kind = ?", arguments: [kind.rawValue])
                for (id, data) in rows { try insert.execute(arguments: [kind.rawValue, id, data]) }
            }
            try db.execute(sql: "INSERT OR IGNORE INTO catalogList (kind, id) VALUES (?, '')", arguments: [Self.storedMarker])
        }
    }

    private static func deleteCatalogRow(_ key: String, _ db: Database) throws {
        try db.cachedStatement(sql: "DELETE FROM catalogEntry WHERE key = ?").execute(arguments: [key])
        try db.cachedStatement(sql: "DELETE FROM catalogVariant WHERE key = ?").execute(arguments: [key])
    }

    /// A photo's row and its variants' rows, replacing what was there.
    private static func write(_ row: CatalogRow, _ db: Database) throws {
        let photo = row.photo
        try db.cachedStatement(sql: "DELETE FROM catalogVariant WHERE key = ?").execute(arguments: [photo.key])
        try db.cachedStatement(sql: """
            INSERT OR REPLACE INTO catalogEntry
            (key, entry, item, captureDate, mainVariant, previewTag, smallPreviewTag, originalSeen, firstSeen)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [photo.key, row.entry, row.item, photo.captureDate, photo.mainVariant?.uuidString ?? "", photo.previewTag,
                                     photo.smallPreviewTag, photo.originalSeen, photo.firstSeen])
        try insertVariants(of: photo, db)
    }

    private static func insertVariants(of photo: CatalogPhoto, _ db: Database) throws {
        let insert = try db.cachedStatement(sql: """
            INSERT INTO catalogVariant (key, id, created, refinedVersion, autoMissed) VALUES (?, ?, ?, ?, ?)
            """)
        for variant in photo.variants {
            try insert.execute(arguments: [photo.key, variant.id.uuidString, variant.created, variant.refinedVersion, variant.autoMissed])
        }
    }

    /// v6: the columns, and each photo's filled from its entry (`fillCatalogColumns`). An entry
    /// that doesn't read is dropped (reading the catalog left it out already; a full sync
    /// brings it back).
    static func addCatalogColumns(_ db: Database) throws {
        try db.alter(table: "catalogEntry") { t in
            t.add(column: "item", .blob)
            t.add(column: "captureDate", .double)
            t.add(column: "mainVariant", .text).notNull().defaults(to: "")
            t.add(column: "previewTag", .text)
            t.add(column: "smallPreviewTag", .text)
            t.add(column: "originalSeen", .boolean).notNull().defaults(to: false)
            t.add(column: "firstSeen", .double).notNull().defaults(to: 0)
        }
        try db.create(table: "catalogVariant") { t in
            t.column("key", .text).notNull()
            t.column("id", .text).notNull()
            t.column("created", .double).notNull()
            t.column("refinedVersion", .text).indexed()
            t.column("autoMissed", .boolean).notNull()
            t.primaryKey(["key", "id"])
        }
        try fillCatalogColumns(db)
    }

    /// Fills the columns of the photos that lack them (`item` null) from their entries: every
    /// photo at v6, and later any an older build wrote (it knows only `key` and `entry`, so its
    /// writes leave the columns at their defaults and its deletes leave the variants' rows).
    static func fillCatalogColumns(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM catalogVariant WHERE key NOT IN (SELECT key FROM catalogEntry)")
        let stored = try Row.fetchAll(db, sql: "SELECT key, entry FROM catalogEntry WHERE item IS NULL").map { (key: $0["key"] as String, entry: $0["entry"] as Data) }
        let rows = parallelChunks(stored.count) { indices in
            let decoder = LibraryCoding.decoder(), plist = PropertyListDecoder()
            var made: [String: CatalogRow] = [:]
            for index in indices {
                let (key, data) = stored[index]
                guard let entry = (try? plist.decode(LightsmithLibrary.StoredEntry.self, from: data))
                    .flatMap({ LightsmithLibrary.Entry($0, decoder: decoder) }) else { continue }
                made[key] = CatalogRow(key: key, entry: entry, stored: data)
            }
            return made
        }
        // The entries stay as they are: only their columns are written.
        let update = try db.makeStatement(sql: """
            UPDATE catalogEntry SET item = ?, captureDate = ?, mainVariant = ?, previewTag = ?, smallPreviewTag = ?,
            originalSeen = ?, firstSeen = ? WHERE key = ?
            """)
        for (key, _) in stored {
            guard let photo = rows[key]?.photo, let item = rows[key]?.item else { try deleteCatalogRow(key, db); continue }
            try update.execute(arguments: [item, photo.captureDate, photo.mainVariant?.uuidString ?? "", photo.previewTag, photo.smallPreviewTag,
                                           photo.originalSeen, photo.firstSeen, key])
            try db.cachedStatement(sql: "DELETE FROM catalogVariant WHERE key = ?").execute(arguments: [key])
            try insertVariants(of: photo, db)
        }
    }
}

extension LibraryDatabase.CatalogRow {
    /// `entry` as the catalog stores it, encoded with `encoder` (`LightsmithLibrary.entryEncoder()`).
    init(key: String, entry: LightsmithLibrary.Entry, encoder: PropertyListEncoder) throws {
        self.init(key: key, entry: entry, stored: try encoder.encode(LightsmithLibrary.StoredEntry(entry)))
    }

    /// `entry`, already encoded as `stored`.
    init(key: String, entry: LightsmithLibrary.Entry, stored: Data) {
        self.init(photo: LibraryDatabase.CatalogPhoto(key: key, entry: entry), entry: stored, item: entry.itemData)
    }
}

extension LibraryDatabase.CatalogPhoto {
    /// What the scans read of `entry`.
    init(key: String, entry: LightsmithLibrary.Entry) {
        let live = entry.liveVariants
        self.init(key: key, captureDate: entry.item.captureDate?.timeIntervalSince1970,
                  mainVariant: entry.item.mainVariant, previewTag: entry.previewTag,
                  smallPreviewTag: entry.smallPreviewTag, originalSeen: entry.originalSeen,
                  firstSeen: entry.firstSeen.timeIntervalSince1970,
                  variants: live.map { LibraryDatabase.CatalogVariant(id: $0.id, created: $0.created.timeIntervalSince1970,
                                                                      refinedVersion: $0.settings.refinedVersion,
                                                                      autoMissed: $0.autoMiss != nil) })
    }
}

/// Which photos a scan reads (`LibraryDatabase.catalogPhotos(_:)`): a condition on the stored
/// rows (`catalogEntry e`), and the same test of a photo written since the last save
/// (`LightsmithLibrary.EntryTable.photos(_:)`).
struct CatalogScan {
    var condition: String?
    var arguments: StatementArguments = []
    var test: (LibraryDatabase.CatalogPhoto) -> Bool

    static var every: CatalogScan { CatalogScan(condition: nil) { _ in true } }
    /// The store has the photo's shared preview.
    static var previewShared: CatalogScan { CatalogScan(condition: "e.previewTag IS NOT NULL") { $0.previewTag != nil } }
    static var previewNotShared: CatalogScan { CatalogScan(condition: "e.previewTag IS NULL") { $0.previewTag == nil } }
    /// The store has the shared preview but not its small copy.
    static var smallPreviewNotShared: CatalogScan {
        CatalogScan(condition: "e.previewTag IS NOT NULL AND e.smallPreviewTag IS NULL") { $0.previewTag != nil && $0.smallPreviewTag == nil }
    }
    static var originalNotSeen: CatalogScan { CatalogScan(condition: "NOT e.originalSeen") { !$0.originalSeen } }
    static var autoMissed: CatalogScan {
        CatalogScan(condition: "EXISTS (SELECT 1 FROM catalogVariant v WHERE v.key = e.key AND v.autoMissed)") {
            $0.variants.contains(where: \.autoMissed)
        }
    }

    /// Photos with a live variant on one of these refined stock versions.
    static func onVersions(_ ids: Set<String>) -> CatalogScan {
        let json = String(decoding: (try? JSONEncoder().encode(Array(ids))) ?? Data("[]".utf8), as: UTF8.self)
        return CatalogScan(condition: """
            EXISTS (SELECT 1 FROM catalogVariant v WHERE v.key = e.key AND v.refinedVersion IN (SELECT value FROM json_each(?)))
            """, arguments: [json]) { $0.variants.contains { $0.refinedVersion.map(ids.contains) == true } }
    }
}
