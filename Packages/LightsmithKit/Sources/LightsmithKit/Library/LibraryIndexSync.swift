import Foundation
import GRDB

/// One device's index rows of one month's photos, as the store keeps them
/// (`SharedRecord.indexMonth`, which names the device and month): how the index syncs
/// (docs/LIBRARY-INDEX-PLAN.md, step 3). Only its device writes it, always whole, from its own
/// rows in the database, so the database is the only copy a device keeps. A month with none of
/// its rows left is written empty.
///
/// Its own JSON coding, not `LibraryCoding`'s: dates as the seconds the database stores (so a
/// row read back compares equal), no pretty printing (the files are big), and scores that
/// aren't numbers survive.
struct IndexMonthFile: Codable, Sendable {
    /// Bump when the file's shape changes; a device ignores files newer than it reads.
    static let currentFormat = 1

    var format = currentFormat
    var rows: [PhotoAnalysis]

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return decoder
    }
}

extension LibraryDatabase {
    /// A photo's month as its index file is named: by capture date, UTC.
    private static let monthSQL = "COALESCE(strftime('%Y-%m', p.captureDate, 'unixepoch'), 'undated')"

    /// The months whose file this device owes the store, and what each file will hold: those
    /// whose rows here differ from what was last sent (`indexSent`), including months whose
    /// rows have all gone (sent empty). Worked out from the rows themselves, so no write needs
    /// to remember to mark anything.
    func indexMonthsToSend() throws -> [(month: String, digest: String)] {
        try pool.read { db in
            var current: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT \(Self.monthSQL) AS month, COUNT(*), TOTAL(a.analysedAt), MAX(a.analysedAt), TOTAL(length(a.key))
                FROM analysis a JOIN photo p ON p.key = a.key
                WHERE a.device = ?
                GROUP BY month
                """, arguments: [device]) {
                current[row[0]] = "\(row[1] as Int):\(row[2] as Double):\(row[3] as Double):\(row[4] as Double)"
            }
            var due: [(String, String)] = []
            for sent in try Row.fetchAll(db, sql: "SELECT month, digest FROM indexSent") {
                let month: String = sent[0]
                let now = current.removeValue(forKey: month) ?? Self.emptyDigest
                if now != sent[1] as String { due.append((month, now)) }
            }
            due += current.map { ($0.key, $0.value) }
            return due.sorted { $0.0 > $1.0 }
        }
    }

    private static let emptyDigest = "0"

    /// Whether the mirror holds any photo (it's empty while a migration's rebuild is due).
    func hasMirroredPhotos() throws -> Bool {
        try pool.read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM photo)") ?? false }
    }

    /// `month`'s file went to the store as `digest` says.
    func indexMonthSent(_ month: String, digest: String) throws {
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO indexSent (month, digest) VALUES (?, ?)", arguments: [month, digest])
        }
    }

    /// This device's file of `month`, from its rows now.
    func indexMonthFile(_ month: String) throws -> Data {
        let rows = try pool.read { db in
            try PhotoAnalysis.fetchAll(db, sql: """
                SELECT a.* FROM analysis a JOIN photo p ON p.key = a.key
                WHERE a.device = ? AND \(Self.monthSQL) = ?
                ORDER BY a.key
                """, arguments: [device, month])
        }
        return try IndexMonthFile.encoder().encode(IndexMonthFile(rows: rows))
    }

    /// Takes in `device`'s file of `month` (as the store has it): its rows replace that device's
    /// rows of the photos it holds, and the photos the last copy held that this one doesn't
    /// (deleted, or moved to another month) lose theirs. This device's own file (its database
    /// was lost) only fills in rows it doesn't have newer. Returns how many rows changed; nil
    /// if the file isn't readable here.
    @discardableResult
    func adoptIndexMonth(_ data: Data, device: UUID, month: String) throws -> Int? {
        guard let file = try? IndexMonthFile.decoder().decode(IndexMonthFile.self, from: data),
              file.format <= IndexMonthFile.currentFormat else { return nil }
        let writer = device.uuidString, own = writer == self.device
        let rows = file.rows.filter { $0.device == writer }
        let held = Set(rows.map(\.key))
        return try pool.write { db in
            var changed = 0
            let existing = try PhotoAnalysis
                .filter(Column("device") == writer && held.contains(Column("key")))
                .fetchAll(db)
            let before = Dictionary(existing.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            for row in rows {
                if let old = before[row.key], own ? old.analysedAt >= row.analysedAt : old == row { continue }
                try Self.save(row, db)
                changed += 1
            }
            guard !own else { return changed }
            let filed = try Set(String.fetchAll(db, sql: "SELECT key FROM indexFile WHERE device = ? AND month = ?",
                                                arguments: [writer, month]))
            for key in filed.subtracting(held) {
                try Self.deleteRows(of: key, device: writer, db)
                changed += 1
            }
            let record = try db.cachedStatement(sql: "INSERT OR REPLACE INTO indexFile (device, key, month) VALUES (?, ?, ?)")
            for key in held.subtracting(filed) { try record.execute(arguments: [writer, key, month]) }
            return changed
        }
    }
}
