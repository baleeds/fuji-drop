import Foundation
import GRDB

/// The catalog in the library's database (docs/LIBRARY-INDEX-PLAN.md, step 5): each photo's
/// records a row, so a save writes the photos that changed rather than the whole catalog.
extension LibraryDatabase {
    /// One of the catalog's lists, by id: record bytes, or nil for a set of keys.
    typealias CatalogListRows = [String: Data?]

    /// The catalog as stored: each photo's entry (a binary plist), and the lists by kind.
    struct StoredCatalogRows {
        var entries: [Data] = []
        var lists: [CatalogList: CatalogListRows] = [:]
    }

    /// The catalog's lists (`catalogList.kind`).
    enum CatalogList: String {
        case preset, refinedStock, stockVersion
        /// Keys: photos whose shared preview this device writes; photos the mirror hasn't caught up with.
        case sharedPreviewDue, mirrorDue
    }

    /// The `catalogList` row that says a catalog has been stored here: a database without it
    /// has none (made anew, or from before the catalog moved here).
    private static let storedMarker = "stored"

    /// The catalog, or nil if none has been stored here.
    func catalog() throws -> StoredCatalogRows? {
        try pool.read { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM catalogList WHERE kind = ?", arguments: [Self.storedMarker]) == true
            else { return nil }
            var rows = StoredCatalogRows()
            rows.entries = try Data.fetchAll(db, sql: "SELECT entry FROM catalogEntry")
            for row in try Row.fetchAll(db, sql: "SELECT kind, id, data FROM catalogList") {
                guard let kind = CatalogList(rawValue: row["kind"]) else { continue }
                rows.lists[kind, default: [:]].updateValue(row["data"], forKey: row["id"])
            }
            return rows
        }
    }

    /// Writes the entries that changed (nil: the photo is gone) and replaces the lists given,
    /// and marks the catalog stored. `replacing` clears every entry first (a whole catalog
    /// taken in).
    func saveCatalog(_ entries: [String: Data?], lists: [CatalogList: CatalogListRows], replacing: Bool = false) throws {
        try pool.write { db in
            if replacing { try db.execute(sql: "DELETE FROM catalogEntry") }
            let upsert = try db.cachedStatement(sql: "INSERT OR REPLACE INTO catalogEntry (key, entry) VALUES (?, ?)")
            let delete = try db.cachedStatement(sql: "DELETE FROM catalogEntry WHERE key = ?")
            for (key, entry) in entries {
                if let entry { try upsert.execute(arguments: [key, entry]) } else { try delete.execute(arguments: [key]) }
            }
            let insert = try db.cachedStatement(sql: "INSERT OR REPLACE INTO catalogList (kind, id, data) VALUES (?, ?, ?)")
            for (kind, rows) in lists {
                try db.execute(sql: "DELETE FROM catalogList WHERE kind = ?", arguments: [kind.rawValue])
                for (id, data) in rows { try insert.execute(arguments: [kind.rawValue, id, data]) }
            }
            try db.execute(sql: "INSERT OR IGNORE INTO catalogList (kind, id) VALUES (?, '')", arguments: [Self.storedMarker])
        }
    }
}
