import Foundation
import GRDB

/// More Like This (docs/LIBRARY-INDEX-PLAN.md, step 6): the photos nearest one by the feature
/// print in each photo's best index row.
extension LibraryDatabase {
    /// How many photos More Like This lets through, the photo itself among them.
    public static let similarCount = 60
    /// What More Like This shows, for the filters.
    public static let similarExplanation = "The \(similarCount) photos most like it, closest first, among those the other filters let through."

    /// Whether the photo has a print to search with (a best index row with one): More Like This
    /// finds nothing for a photo not indexed yet.
    public func hasPrint(_ key: String) -> Bool {
        (try? pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM best WHERE key = ? AND print IS NOT NULL)", arguments: [key])
        }) == true
    }

    /// Which row a photo's print comes from: a newer row (or another device's) is read again.
    struct PrintSource: Hashable, Sendable {
        var device: String
        var analysedAt: Double
    }

    /// A print as decoded, with the row it came from.
    struct CachedPrint: Sendable {
        var source: PrintSource
        var print: FeaturePrint
    }

    /// The photos nearest `key` by feature print among `candidates` (each with its best row),
    /// nearest first, at most `limit`. Only the photo itself while it has no print (not measured
    /// yet); photos without one aren't among the nearest.
    func nearest(to key: String, among candidates: [String: PrintSource], limit: Int, _ db: Database) throws -> [String] {
        var sources = candidates
        if sources[key] == nil,
           let row = try Row.fetchOne(db, sql: "SELECT device, analysedAt FROM best WHERE key = ?", arguments: [key]) {
            sources[key] = PrintSource(device: row[0], analysedAt: row[1])
        }
        let prints = try prints(of: sources, db)
        guard let target = prints[key] else { return candidates[key] != nil ? [key] : [] }
        var scored: [(key: String, distance: Float)] = []
        for (other, print) in prints where candidates[other] != nil {
            if let distance = target.distance(to: print) { scored.append((other, distance)) }
        }
        return scored.sorted { $0.distance < $1.distance }.prefix(limit).map(\.key)
    }

    /// The photos' prints. One already decoded from the same row is reused, so a search after
    /// the first reads and decodes only rows written since.
    private func prints(of sources: [String: PrintSource], _ db: Database) throws -> [String: FeaturePrint] {
        let cached = prints.withLock { $0 }
        var found: [String: CachedPrint] = [:]
        let read = try db.cachedStatement(sql: "SELECT printRevision, print FROM analysis WHERE key = ? AND device = ?")
        for (key, source) in sources {
            if let hit = cached[key], hit.source == source { found[key] = hit; continue }
            guard let row = try Row.fetchOne(read, arguments: [key, source.device]),
                  let print = FeaturePrint.decoded(row[1], revision: row[0]) else { continue }
            found[key] = CachedPrint(source: source, print: print)
        }
        prints.withLock { $0.merge(found) { $1 } }
        return found.mapValues(\.print)
    }

    /// Lets the decoded prints go (More Like This is off): about 3 KB a photo.
    func forgetPrints() {
        prints.withLock { if !$0.isEmpty { $0 = [:] } }
    }
}

extension FeaturePrint {
    /// A print as an index row stores it (`PhotoAnalysis.print`, `printRevision`).
    static func decoded(_ data: Data?, revision: Int?) -> FeaturePrint? {
        guard let data, let revision else { return nil }
        return FeaturePrint(archive: data, revision: revision)
    }
}
