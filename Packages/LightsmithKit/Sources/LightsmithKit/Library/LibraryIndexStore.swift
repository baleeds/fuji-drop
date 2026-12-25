import Foundation
import GRDB

/// The index's rows in the database: each device's `PhotoAnalysis` of each photo, its keywords
/// by label, and the photos this device couldn't measure.
extension LibraryDatabase {
    /// The photo's row to read (`PhotoAnalysis.isBetter`), whichever device measured it.
    public func analysis(of key: String) throws -> PhotoAnalysis? {
        try pool.read { db in try PhotoAnalysis.fetchOne(db, sql: "SELECT * FROM best WHERE key = ?", arguments: [key]) }
    }

    /// The row `device` has of the photo.
    public func analysis(of key: String, by device: String) throws -> PhotoAnalysis? {
        try pool.read { db in try PhotoAnalysis.fetchOne(db, key: ["key": key, "device": device]) }
    }

    /// Writes `analysis` as its device's row of the photo, in place of the one before.
    public func write(_ analysis: PhotoAnalysis) throws {
        try pool.write { db in
            try Self.save(analysis, db)
            try db.cachedStatement(sql: "DELETE FROM failure WHERE key = ?").execute(arguments: [analysis.key])
        }
    }

    /// The photo's rows (and keywords) from `device`, or from every device for nil.
    static func deleteRows(of key: String, device: String?, _ db: Database) throws {
        let which = device == nil ? "key = ?" : "key = ? AND device = ?"
        let arguments: StatementArguments = device.map { [key, $0] } ?? [key]
        for table in ["analysis", "keyword", "indexFile"] {
            try db.cachedStatement(sql: "DELETE FROM \(table) WHERE \(which)").execute(arguments: arguments)
        }
    }

    /// The row and its keywords.
    static func save(_ analysis: PhotoAnalysis, _ db: Database) throws {
        try analysis.save(db)
        try db.cachedStatement(sql: "DELETE FROM keyword WHERE key = ? AND device = ?")
            .execute(arguments: [analysis.key, analysis.device])
        let insert = try db.cachedStatement(sql: "INSERT INTO keyword (key, device, label, confidence) VALUES (?, ?, ?, ?)")
        for (label, confidence) in analysis.keywords {
            try insert.execute(arguments: [analysis.key, analysis.device, label, Double(confidence)])
        }
    }

    /// This device couldn't measure the photo at `change`: not tried again until it changes
    /// (or what's measured does).
    public func recordFailure(_ key: String, change: String) throws {
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO failure (key, change, version) VALUES (?, ?, ?)",
                           arguments: [key, change, PhotoAnalysis.currentVersion])
        }
    }

    /// A photo whose index row is missing or out of date, and the main variant to measure.
    public struct DueAnalysis: Sendable, Equatable {
        public var key: String
        public var variant: UUID
        public var change: String
    }

    /// Photos for `device` to measure, newest first: no row of the main variant's current change
    /// at the current version from this device, nor one from another device made from at least
    /// `pixels` (the biggest preview this device has); not failed here at that change. A row whose
    /// print was made with another revision than `FeaturePrinter.revision` doesn't count.
    public func dueAnalyses(limit: Int, device: String, pixels: Int) throws -> [DueAnalysis] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.key, v.id, v.change FROM photo p
                JOIN variant v ON v.key = p.key AND v.isMain = 1
                WHERE NOT EXISTS (SELECT 1 FROM analysis a WHERE a.key = p.key AND a.change = v.change AND a.version >= ?1
                                  AND (a.device = ?2 OR a.previewPixels >= ?3)
                                  AND (a.print IS NULL OR a.printRevision = ?5))
                  AND NOT EXISTS (SELECT 1 FROM failure f WHERE f.key = p.key AND f.change = v.change AND f.version >= ?1)
                ORDER BY p.captureDate DESC
                LIMIT ?4
                """, arguments: [PhotoAnalysis.currentVersion, device, pixels, limit, FeaturePrinter.revision])
            .compactMap { row in
                UUID(uuidString: row[1]).map { DueAnalysis(key: row[0], variant: $0, change: row[2]) }
            }
        }
    }

    /// How many photos the index has up to date (a row of the current version and edit, from any
    /// device), of how many.
    public func indexProgress() throws -> (done: Int, total: Int) {
        try pool.read { db in
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM photo") ?? 0
            let done = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM photo p
                JOIN variant v ON v.key = p.key AND v.isMain = 1
                WHERE EXISTS (SELECT 1 FROM analysis a WHERE a.key = p.key AND a.change = v.change AND a.version >= ?
                              AND (a.print IS NULL OR a.printRevision = ?))
                """, arguments: [PhotoAnalysis.currentVersion, FeaturePrinter.revision]) ?? 0
            return (done, total)
        }
    }
}
