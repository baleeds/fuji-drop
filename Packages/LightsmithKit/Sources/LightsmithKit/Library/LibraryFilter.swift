import Foundation
import GRDB

/// What the Library's filters ask for (docs/LIBRARY-INDEX-PLAN.md, "Filters"): the camera's
/// fields from the mirror, and the index's keywords and scores. Empty asks for nothing.
/// Codable, so a set of filters can be saved (a smart album, later).
public struct LibraryFilter: Hashable, Codable, Sendable {
    public enum Faces: String, Codable, Sendable, CaseIterable {
        case any, with, without
        public var title: String {
            switch self {
            case .any: "Any"
            case .with: "With faces"
            case .without: "No faces"
            }
        }
    }

    /// How the main variant is edited.
    public enum Edited: String, Codable, Sendable, CaseIterable {
        case any, edited, unedited
        /// Exactly as Auto set it.
        case autoOnly
        /// Edited, and not only by Auto.
        case byHand
        public var title: String {
            switch self {
            case .any: "Any"
            case .edited: "Edited"
            case .unedited: "Not edited"
            case .autoOnly: "Auto only"
            case .byHand: "By hand"
            }
        }
    }

    /// The ISO choices.
    public enum ISO: String, Codable, Sendable, CaseIterable {
        case any, low, middle, high
        public var title: String {
            switch self {
            case .any: "Any"
            case .low: "Up to 400"
            case .middle: "400 – 1600"
            case .high: "1600 and up"
            }
        }
        var bounds: (Double?, Double?) {
            switch self {
            case .any: (nil, nil)
            case .low: (nil, 400)
            case .middle: (400, 1600)
            case .high: (1600, nil)
            }
        }
    }

    /// The aperture choices.
    public enum Aperture: String, Codable, Sendable, CaseIterable {
        case any, wide, middle, narrow
        public var title: String {
            switch self {
            case .any: "Any"
            case .wide: "f/2 and wider"
            case .middle: "f/2 – f/5.6"
            case .narrow: "f/5.6 and narrower"
            }
        }
        /// Widened a little: cameras store f/5.6 as 5.6 or 5.66.
        var bounds: (Double?, Double?) {
            switch self {
            case .any: (nil, nil)
            case .wide: (nil, 2.05)
            case .middle: (1.95, 5.7)
            case .narrow: (5.5, nil)
            }
        }
    }

    /// The quality choices: Vision's aesthetics score (-1…1) at least so much.
    public enum Quality: String, Codable, Sendable, CaseIterable {
        case any, good, best
        public var title: String {
            switch self {
            case .any: "Any"
            case .good: "Good"
            case .best: "Best"
            }
        }
        var minimum: Double? {
            switch self {
            case .any: nil
            case .good: 0
            case .best: 0.3
            }
        }
    }

    public var from: Date?
    /// Up to the end of this day.
    public var to: Date?
    public var cameras: Set<String> = []
    public var lenses: Set<String> = []
    public var filmSimulations: Set<String> = []
    public var iso = ISO.any
    public var aperture = Aperture.any
    /// Vision labels, or words for them, every one of which a photo must have (`LibraryKeywords.terms`).
    public var keywords: [String] = []
    public var quality = Quality.any
    /// Leaves out the softest quarter of the photos measured (`ShotScore.sharpness` has no
    /// absolute scale, so "sharp" is relative to the library, among photos measured from the
    /// same size of preview).
    public var sharpOnly = false
    public var faces = Faces.any
    public var edited = Edited.any
    /// Leaves out what Vision calls a utility shot (receipts, screenshots, documents).
    public var hideUtility = false
    /// The main variant's edit uses masks.
    public var hasMasks = false
    /// A variant is marked an Auto Miss.
    public var autoMissed = false
    /// More than one variant.
    public var hasVariants = false
    /// More Like This: the photo (by key) whose nearest photos by feature print
    /// (`LibraryDatabase.similarCount` of them, itself among them) are let through, among those
    /// the other filters let through.
    public var similar: String?

    public init() {}

    public var isEmpty: Bool { self == LibraryFilter() }

    /// Adds a keyword as typed (or a suggested label), once.
    public mutating func addKeyword(_ typed: String) {
        guard let word = LibraryKeywords.terms(for: typed).first, !keywords.contains(word) else { return }
        keywords.append(word)
    }

    /// Whether it asks anything of the index (so photos not measured yet can't match).
    public var usesIndex: Bool {
        !keywords.isEmpty || quality != .any || sharpOnly || faces != .any || hideUtility || similar != nil
    }
}

/// Vision's labels as people read and search them.
public enum LibraryKeywords {
    /// "sky", "people", "structure"… → "Sky", "People", "Structure"; "con_vehicle" → "Con Vehicle".
    public static func name(_ label: String) -> String {
        label.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Words that mean the same as one of Vision's labels.
    static let synonyms: [String: [String]] = [
        "beach": ["shore", "sand", "seashore"],
        "sea": ["ocean", "water_body", "waves"],
        "ocean": ["sea", "water_body", "waves"],
        "mountain": ["mountains", "hill", "cliff"],
        "forest": ["tree", "woodland", "jungle"],
        "city": ["cityscape", "urban", "skyscraper", "street"],
        "person": ["people", "adult", "child", "portrait"],
        "people": ["person", "adult", "child", "crowd"],
        "dog": ["canine"],
        "cat": ["feline"],
        "car": ["vehicle", "automobile"],
        "food": ["dish", "meal"],
        "sunset": ["sunrise", "sky", "dusk"],
        "snow": ["winter", "ice"],
        "flower": ["blossom", "flora"],
        "night": ["night_sky", "darkness"],
    ]

    /// The words a search for `text` looks for in labels: the text and its synonyms.
    static func terms(for text: String) -> [String] {
        let word = text.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: " ", with: "_")
        guard !word.isEmpty else { return [] }
        return [word] + (synonyms[word] ?? [])
    }
}

/// What the filters can offer: the values the library has, with how many photos have each.
public struct LibraryFacets: Sendable {
    /// Up to `limit` of the library's labels that hold what's typed, commonest first, leaving
    /// out those already asked for.
    public func keywordSuggestions(for typed: String, excluding chosen: [String], limit: Int = 4) -> [String] {
        guard let word = LibraryKeywords.terms(for: typed).first else { return [] }
        return keywords.lazy.map(\.value).filter { $0.contains(word) && !chosen.contains($0) }.prefix(limit).map { $0 }
    }

    public var cameras: [(value: String, count: Int)] = []
    public var lenses: [(value: String, count: Int)] = []
    public var filmSimulations: [(value: String, count: Int)] = []
    /// The commonest labels first.
    public var keywords: [(value: String, count: Int)] = []
    public init() {}
}

/// What a filter lets through (`LibraryDatabase.matches(_:)`).
public struct LibraryMatches: Equatable, Sendable {
    public var keys: Set<String>
    /// More Like This: the same photos, closest first (the photo itself first).
    public var ranked: [String]?

    public init(keys: Set<String>, ranked: [String]? = nil) {
        self.keys = keys
        self.ranked = ranked
    }
}

extension LibraryDatabase {
    /// The photos `filter` lets through, by key; nil when it asks nothing.
    public func keys(matching filter: LibraryFilter) throws -> Set<String>? {
        try matches(filter)?.keys
    }

    /// The photos `filter` lets through, judged by each photo's best index row
    /// (`PhotoAnalysis.isBetter`), ranked when it's More Like This; nil when it asks nothing.
    public func matches(_ filter: LibraryFilter) throws -> LibraryMatches? {
        if filter.similar == nil { forgetPrints() }
        guard !filter.isEmpty else { return nil }
        return try pool.read { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            func add(_ sql: String, _ values: [any DatabaseValueConvertible] = []) {
                clauses.append(sql)
                arguments.append(contentsOf: values)
            }
            func placeholders(_ count: Int) -> String { Array(repeating: "?", count: count).joined(separator: ",") }
            func list(_ column: String, _ values: Set<String>) {
                guard !values.isEmpty else { return }
                add("p.\(column) IN (\(placeholders(values.count)))", values.sorted())
            }
            func between(_ column: String, _ bounds: (Double?, Double?)) {
                if let low = bounds.0 { add("p.\(column) >= ?", [low]) }
                if let high = bounds.1 { add("p.\(column) <= ?", [high]) }
            }
            if let from = filter.from { add("p.captureDate >= ?", [Calendar.current.startOfDay(for: from).timeIntervalSince1970]) }
            if let to = filter.to, let end = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: to)) {
                add("p.captureDate < ?", [end.timeIntervalSince1970])
            }
            list("cameraModel", filter.cameras)
            list("lens", filter.lenses)
            list("filmSimulation", filter.filmSimulations)
            between("iso", filter.iso.bounds)
            between("aperture", filter.aperture.bounds)
            for keyword in filter.keywords {
                let labels = try Self.labels(for: keyword, db)
                guard !labels.isEmpty else { return LibraryMatches(keys: []) }
                add("EXISTS (SELECT 1 FROM keyword k WHERE k.key = a.key AND k.device = a.device AND k.label IN (\(placeholders(labels.count))))",
                    labels)
            }
            if let v = filter.quality.minimum { add("a.aesthetics >= ?", [v]) }
            switch filter.faces {
            case .any: break
            case .with: add("a.faceCount > 0")
            // A seed with no score (culling measured only its print) doesn't know its faces.
            case .without: add("a.faceCount = 0 AND (a.version > 0 OR a.sharpness IS NOT NULL)")
            }
            switch filter.edited {
            case .any: break
            case .edited: add("v.edit != ?", [LibraryListing.VariantEntry.Edit.unedited.rawValue])
            case .unedited: add("v.edit = ?", [LibraryListing.VariantEntry.Edit.unedited.rawValue])
            case .autoOnly: add("v.edit = ?", [LibraryListing.VariantEntry.Edit.auto.rawValue])
            case .byHand: add("v.edit = ?", [LibraryListing.VariantEntry.Edit.hand.rawValue])
            }
            if filter.hasMasks { add("v.hasMasks = 1") }
            if filter.autoMissed { add("EXISTS (SELECT 1 FROM variant w WHERE w.key = p.key AND w.autoMissed = 1)") }
            if filter.hasVariants { add("EXISTS (SELECT 1 FROM variant w WHERE w.key = p.key AND w.isMain = 0)") }
            if filter.hideUtility { add("COALESCE(a.isUtility, 0) = 0") }
            if filter.usesIndex { add("a.key IS NOT NULL") }
            let sql = """
                SELECT p.key, a.previewPixels, a.sharpness, a.device, a.analysedAt FROM photo p
                LEFT JOIN best a ON a.key = p.key
                LEFT JOIN variant v ON v.key = p.key AND v.isMain = 1
                WHERE \(clauses.isEmpty ? "1" : clauses.joined(separator: " AND "))
                """
            var rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments.map { $0.databaseValue }))
            if filter.sharpOnly {
                let floors = try softestQuarter(db)
                rows = rows.filter { row in
                    guard let sharpness = row[2] as Double?, let pixels = row[1] as Int? else { return false }
                    return sharpness >= (floors[Self.previewSize(pixels)] ?? -.infinity)
                }
            }
            guard let similar = filter.similar else { return LibraryMatches(keys: Set(rows.map { $0[0] as String })) }
            // Each candidate's best row, from this query: the prints are read by it.
            var candidates: [String: PrintSource] = [:]
            for row in rows {
                if let device = row[3] as String?, let at = row[4] as Double? { candidates[row[0]] = PrintSource(device: device, analysedAt: at) }
            }
            let ranked = try nearest(to: similar, among: candidates, limit: Self.similarCount, db)
            return LibraryMatches(keys: Set(ranked), ranked: ranked)
        }
    }

    /// The labels a keyword asks for: those that hold it or one of its synonyms as a whole word
    /// ("water" finds "water_body"; "sea" doesn't find "seal", nor "dog" "hotdog").
    private static func labels(for keyword: String, _ db: Database) throws -> [String] {
        let terms = LibraryKeywords.terms(for: keyword)
        guard !terms.isEmpty else { return [] }
        func escaped(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
        }
        let match = "(label = ? OR label LIKE ? ESCAPE '\\' OR label LIKE ? ESCAPE '\\' OR label LIKE ? ESCAPE '\\')"
        let arguments = terms.flatMap { term -> [String] in
            let e = escaped(term)
            return [term, e + "\\_%", "%\\_" + e, "%\\_" + e + "\\_%"]
        }
        return try String.fetchAll(db, sql: "SELECT DISTINCT label FROM keyword WHERE \(terms.map { _ in match }.joined(separator: " OR "))",
                                   arguments: StatementArguments(arguments))
    }

    /// Sharpness is measured on the picture as given, so rows from full and small previews
    /// aren't compared: a row's size class.
    private static func previewSize(_ pixels: Int) -> Bool { pixels > PreviewTiers.smallPixels }

    /// For each size of preview, the sharpness below which a quarter of the best rows fall.
    private func softestQuarter(_ db: Database) throws -> [Bool: Double] {
        var bySize: [Bool: [Double]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT previewPixels, sharpness FROM best WHERE sharpness IS NOT NULL") {
            bySize[Self.previewSize(row[0]), default: []].append(row[1])
        }
        return bySize.compactMapValues { values in
            guard values.count >= 4 else { return nil }
            return values.sorted()[values.count / 4]
        }
    }

    /// The values the library has for each filter, commonest first.
    public func facets() throws -> LibraryFacets {
        try pool.read { db in
            func counts(_ column: String, from table: String = "photo", limit: Int = 300) throws -> [(value: String, count: Int)] {
                try Row.fetchAll(db, sql: """
                    SELECT \(column), COUNT(*) FROM \(table) WHERE \(column) IS NOT NULL
                    GROUP BY \(column) ORDER BY COUNT(*) DESC LIMIT \(limit)
                    """).map { (value: $0[0], count: $0[1]) }
            }
            var facets = LibraryFacets()
            facets.cameras = try counts("cameraModel")
            facets.lenses = try counts("lens")
            facets.filmSimulations = try counts("filmSimulation")
            facets.keywords = try counts("label", from: "(SELECT DISTINCT key, label FROM keyword)")
            return facets
        }
    }
}
