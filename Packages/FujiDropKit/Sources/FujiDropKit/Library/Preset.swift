import CoreGraphics
import Foundation

/// A record of the whole library, belonging to no keeper (docs/PRESETS-PLAN.md, B5). Stores
/// keep these apart from keepers' records and report them in `StoreChanges.shared`.
public enum SharedRecord: Hashable, Sendable, Codable, CustomStringConvertible {
    case preset(UUID)

    public var description: String {
        switch self {
        case .preset(let id): return "preset-\(id.uuidString)"
        }
    }

    /// Its file name in a store that keeps one file per record: "preset-<id>.json".
    public var fileName: String { "\(description).json" }

    /// The record a file name ("preset-<id>.json") is for; nil for any other name.
    public init?(fileName name: String) {
        guard let id = LibraryFolder.uuid(in: name, between: "preset-", and: ".json") else { return nil }
        self = .preset(id)
    }
}

/// A preset (docs/PRESETS-PLAN.md, "Presets"): a name, Off · Fixed · Auto for each group, and
/// the edit it was made from with that photo's Auto baseline, so its groups can be switched
/// between Fixed and Auto later without the photo. It applies whole, as a paste with these
/// choices would.
///
/// Synced like a variant: the newest `Stamp` wins, deleting leaves a marker so another device
/// doesn't bring it back, and one from a newer app is shown and applied but never written back.
public struct Preset: Codable, Equatable, Sendable, Identifiable {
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
        let auto = try c.decodeIfPresent(EditSettings.self, forKey: .auto).map { EditSettings.opened($0) ?? $0 }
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
        try c.encodeIfPresent(edit.auto.map { $0.isFromNewerApp ? $0 : $0.forStorage }, forKey: .auto)
        try c.encodeIfPresent(edit.asShot, forKey: .asShot)
        try c.encodeIfPresent(edit.size, forKey: .size)
        try c.encodeIfPresent(edit.camera, forKey: .camera)
        try c.encode(deleted, forKey: .deleted)
        try c.encode(modified, forKey: .modified)
    }
}

extension LibraryMerge {
    /// One preset from several copies: the newest, deletions included, except that this app's
    /// edits never beat a newer app's preset (this app can't edit one, only delete it).
    public static func pickPreset(_ candidates: [(preset: Preset, data: Data)]) -> (preset: Preset, data: Data) {
        let hasReadOnly = candidates.contains { $0.preset.isReadOnly }
        let pool = hasReadOnly ? candidates.filter { $0.preset.isReadOnly || $0.preset.deleted } : candidates
        guard let winner = pool.max(by: { $0.preset.modified < $1.preset.modified }) else {
            preconditionFailure("pickPreset needs a candidate")
        }
        return winner
    }

    /// The shared record to keep when ours meets theirs: the bytes of whichever wins.
    public static func settle(ours: Data, theirs: Data, shared record: SharedRecord) -> Data {
        guard ours != theirs else { return theirs }
        let decoder = LibraryCoding.decoder()
        switch record {
        case .preset:
            guard let a = try? decoder.decode(Preset.self, from: ours) else { return theirs }
            guard let b = try? decoder.decode(Preset.self, from: theirs) else { return ours }
            return pickPreset([(a, ours), (b, theirs)]).data
        }
    }
}
