import CoreGraphics
import Foundation

/// A record of the whole library, belonging to no photo (docs/PRESETS-PLAN.md, B5). Stores
/// keep these apart from photos' records and report them in `StoreChanges.shared`. A store that
/// meets a kind it doesn't know (from a newer app) leaves it alone.
public enum SharedRecord: Hashable, Sendable, Codable, CustomStringConvertible {
    case preset(UUID)
    /// A refined stock's name (`RefinedStock`).
    case refinedStock(UUID)
    /// One version of a refined stock (`StockVersion`), by its id. Never changes.
    case stockVersion(String)
    /// One device's index rows of a month's photos (`IndexMonthFile`): "2026-03" (UTC), or
    /// "undated". Only that device writes it.
    case indexMonth(device: UUID, month: String)
    /// One day of Shuffle (`ShuffleDay`): "2026-12-26", the day on the device that offered it.
    case shuffleDay(String)

    public var description: String {
        switch self {
        case .preset(let id): return "preset-\(id.uuidString)"
        case .refinedStock(let id): return "stock-\(id.uuidString)"
        case .stockVersion(let id): return "stockversion-\(id)"
        case .indexMonth(let device, let month): return "index-\(device.uuidString)-\(month)"
        case .shuffleDay(let day): return "shuffle-\(day)"
        }
    }

    /// Written by one device only, always whole: nothing to settle, and copies are stale.
    var hasOneWriter: Bool { if case .indexMonth = self { return true } else { return false } }
    /// Small enough for a store to keep a copy of its bytes in its own state. Not an index file:
    /// big, and rebuilt from the database whenever it's written.
    var keepsBytes: Bool { !hasOneWriter }

    /// The month at the end of an index file's name ("…-2026-03.json", "…-undated.json").
    private static func indexMonth(in name: String) -> String? {
        guard name.hasPrefix("index-"), name.hasSuffix(".json") else { return nil }
        if name.hasSuffix("-undated.json") { return "undated" }
        let month = String(name.dropLast(".json".count).suffix(7))
        let parts = month.split(separator: "-")
        guard parts.count == 2, parts[0].count == 4, parts[1].count == 2, month.allSatisfy({ $0.isNumber || $0 == "-" }) else { return nil }
        return month
    }

    /// Taken in before the others: a variant on a refined stock needs its version
    /// (`EditSettings.isFromNewerApp`).
    var isStockVersion: Bool { if case .stockVersion = self { return true } else { return false } }

    /// Its file name in a store that keeps one file per record: "preset-<id>.json".
    public var fileName: String { "\(description).json" }

    /// The record a file name ("preset-<id>.json") is for; nil for any other name.
    public init?(fileName name: String) {
        if let id = LibraryFolder.uuid(in: name, between: "preset-", and: ".json") {
            self = .preset(id)
        } else if let id = LibraryFolder.uuid(in: name, between: "stock-", and: ".json") {
            self = .refinedStock(id)
        } else if let month = Self.indexMonth(in: name),
                  let device = LibraryFolder.uuid(in: name, between: "index-", and: "-\(month).json") {
            self = .indexMonth(device: device, month: month)
        } else if name.hasPrefix("shuffle-"), name.hasSuffix(".json") {
            let day = String(name.dropFirst("shuffle-".count).dropLast(".json".count))
            guard ShuffleDay.isDay(day) else { return nil }
            self = .shuffleDay(day)
        } else if name.hasPrefix("stockversion-"), name.hasSuffix(".json") {
            let id = String(name.dropFirst("stockversion-".count).dropLast(".json".count))
            guard id.count == 32, id.allSatisfy(\.isHexDigit) else { return nil }
            self = .stockVersion(id)
        } else {
            return nil
        }
    }
}

/// A library-wide record synced by `Stamp` (`LibraryMerge.pick`): presets, refined stocks'
/// names and Shuffle's days.
protocol MergedRecord: Decodable {
    var modified: Stamp { get }
    var deleted: Bool { get }
    var isReadOnly: Bool { get }
    /// Of two copies, a higher rank wins whatever their stamps (a done Shuffle day over one
    /// that isn't); the newest wins between equal ranks.
    var mergeRank: Int { get }
}

extension MergedRecord {
    var mergeRank: Int { 0 }
}

/// A merged record listed by name (`LibraryMerge.byName`): presets and refined stocks.
protocol StampedRecord: MergedRecord {
    var name: String { get }
    var created: Date { get }
}

/// A preset (docs/PRESETS-PLAN.md, "Presets"): a name, Off · Fixed · Auto for each group, and
/// the edit it was made from with that photo's Auto baseline, so its groups can be switched
/// between Fixed and Auto later without the photo. It applies whole, as a paste with these
/// choices would.
///
/// Synced like a variant: the newest `Stamp` wins, deleting leaves a marker so another device
/// doesn't bring it back, and one from a newer app is shown and applied but never written back.
public struct Preset: Codable, Equatable, Sendable, Identifiable, StampedRecord {
    public static let currentVersion = 1

    public var version = Preset.currentVersion
    public let id: UUID
    public var name: String
    public var created: Date
    /// The groups it applies and how, and whether gradients go with Regions.
    public var choices: PasteChoices
    /// The edit as it was when the preset was made (or last made again from a photo).
    public var edit: CopiedEdit
    /// A marker, so a sync doesn't bring a deleted preset back.
    public var deleted: Bool
    public var modified: Stamp
    /// From a newer app: applied, never edited or written back. Not stored.
    public private(set) var isReadOnly = false

    public init(id: UUID = UUID(), name: String, choices: PasteChoices, edit: CopiedEdit, deleted: Bool = false,
                created: Date? = nil, modified: Stamp) {
        self.id = id
        self.name = name
        self.choices = choices
        self.edit = edit
        self.deleted = deleted
        self.created = LibraryCoding.rounded(created ?? modified.date)
        self.modified = modified
    }

    public var record: SharedRecord { .preset(id) }

    /// Its name, or "Untitled Preset" when it has none.
    public var displayName: String { name.isEmpty ? "Untitled Preset" : name }

    /// What it applies, in a line: "Look · Light Auto · White Balance Fixed".
    public var groupsLine: String {
        let groups = EditSettings.Group.allCases.compactMap { group -> String? in
            switch edit.mode(group, in: choices) {
            case .off: return nil
            case _ where !group.takesAuto: return group.title
            case .fixed: return "\(group.title) Fixed"
            case .auto: return "\(group.title) Auto"
            }
        }
        return groups.isEmpty ? "Nothing" : groups.joined(separator: " · ")
    }

    /// The choices it's applied with: a preset lands on the variants it's applied to (the one
    /// shown, else the main one), never on a new one, whatever a stored one says.
    public var pasteChoices: PasteChoices {
        var choices = choices
        choices.newVariant = false
        return choices
    }

    /// Choices as a preset keeps them: Auto where `edit` has no baseline to compare with is
    /// kept as Fixed, which is what it applies, and it never makes a new variant.
    static func stored(_ choices: PasteChoices, for edit: CopiedEdit) -> PasteChoices {
        var stored = choices
        for group in EditSettings.Group.allCases where edit.mode(group, in: choices) != choices[group] {
            stored[group] = edit.mode(group, in: choices)
        }
        stored.newVariant = false
        return stored
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, name, created, choices, settings, auto, asShot, size, camera, deleted, modified
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        modified = try c.decode(Stamp.self, forKey: .modified)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? modified.date
        choices = try c.decodeIfPresent(PasteChoices.self, forKey: .choices) ?? .defaults
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        // As a variant's recipe: brought up to the current version when this app can open it,
        // else kept as stored and the preset is read-only.
        let stored = try c.decode(EditSettings.self, forKey: .settings)
        let settings = EditSettings.opened(stored)
        if settings == nil { isReadOnly = true }
        let auto = try c.decodeIfPresent(EditSettings.self, forKey: .auto)?.openedOrStored
        edit = CopiedEdit(settings: settings ?? stored, auto: auto,
                          asShot: try c.decodeIfPresent(EditSettings.Balance.self, forKey: .asShot),
                          size: try c.decodeIfPresent(CGSize.self, forKey: .size),
                          camera: try c.decodeIfPresent(String.self, forKey: .camera))
        if version > Self.currentVersion { isReadOnly = true }
    }

    public func encode(to encoder: Encoder) throws {
        // The library never writes a read-only preset, and this makes sure.
        guard !isReadOnly else { throw LibraryError.readOnly }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(created, forKey: .created)
        try c.encode(choices, forKey: .choices)
        try c.encode(edit.settings.forStorage, forKey: .settings)
        try c.encodeIfPresent(edit.auto?.storedKeepingNewer, forKey: .auto)
        try c.encodeIfPresent(edit.asShot, forKey: .asShot)
        try c.encodeIfPresent(edit.size, forKey: .size)
        try c.encodeIfPresent(edit.camera, forKey: .camera)
        try c.encode(deleted, forKey: .deleted)
        try c.encode(modified, forKey: .modified)
    }
}

extension LibraryMerge {
    /// One record from several copies: the newest, deletions included, except that this app's
    /// edits never beat a newer app's record (this app can't edit one, only delete it).
    static func pick<R: MergedRecord>(_ candidates: [(R, Data)]) -> (R, Data) {
        let hasReadOnly = candidates.contains { $0.0.isReadOnly }
        let pool = hasReadOnly ? candidates.filter { $0.0.isReadOnly || $0.0.deleted } : candidates
        guard let winner = pool.max(by: { ($0.0.mergeRank, $0.0.modified) < ($1.0.mergeRank, $1.0.modified) }) else {
            preconditionFailure("pick needs a candidate")
        }
        return winner
    }

    /// `theirs` settled with the catalog's copy (`old`): the winner, or nil when that's `old`.
    static func newer<R: MergedRecord>(_ theirs: R, _ data: Data, than old: (R, Data)?) -> (R, Data)? {
        let winner = old.map { pick([$0, (theirs, data)]) } ?? (theirs, data)
        return winner.1 == old?.1 ? nil : winner
    }

    /// By name, then oldest first; `includingDeleted` keeps deletion markers.
    static func byName<R: StampedRecord>(_ records: some Sequence<R>, includingDeleted: Bool) -> [R] {
        records.filter { includingDeleted || !$0.deleted }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.created < $1.created : order == .orderedAscending
        }
    }

    /// The bytes of whichever of two copies of a record wins; an unreadable copy loses.
    private static func settle<R: MergedRecord>(_ type: R.Type, ours: Data, theirs: Data, _ decoder: JSONDecoder) -> Data {
        guard let a = try? decoder.decode(R.self, from: ours) else { return theirs }
        guard let b = try? decoder.decode(R.self, from: theirs) else { return ours }
        return pick([(a, ours), (b, theirs)]).1
    }

    /// The shared record to keep when ours meets theirs: the bytes of whichever wins.
    public static func settle(ours: Data, theirs: Data, shared record: SharedRecord) -> Data {
        guard ours != theirs else { return theirs }
        let decoder = LibraryCoding.decoder()
        switch record {
        case .preset:
            return settle(Preset.self, ours: ours, theirs: theirs, decoder)
        case .refinedStock:
            return settle(RefinedStock.self, ours: ours, theirs: theirs, decoder)
        case .shuffleDay:
            return settle(ShuffleDay.self, ours: ours, theirs: theirs, decoder)
        case .stockVersion:
            // Never changes: any readable copy is the version.
            return (try? decoder.decode(StockVersion.self, from: theirs)) != nil ? theirs : ours
        case .indexMonth:
            // One writer (`hasOneWriter`), building it from its own rows: its latest is the file.
            return ours
        }
    }
}
