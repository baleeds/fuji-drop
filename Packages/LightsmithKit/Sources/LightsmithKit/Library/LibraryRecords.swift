import CryptoKit
import Foundation

// The library's records (docs/LIBRARY-FORMAT-PLAN.md, "Records"): small JSON files in each
// photo's `<name>.keepers` folder, shared by every device that opens the library folder.
// Each carries a version, and decoding is lenient (missing keys take defaults, unknown values
// are kept as strings) so a record from a newer app still opens; what this app can't
// represent is never written back.

/// One device that writes to the library. Made on first launch; the name is for the
/// "Changed on MacBook" bar.
public struct DeviceID: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }

    // The same device whatever it's called now.
    public static func == (a: DeviceID, b: DeviceID) -> Bool { a.id == b.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// This device's ID, kept in `directory` (the local catalog's), made the first time. The
    /// stored name is updated if the device was renamed.
    public static func local(in directory: URL, name: String) throws -> DeviceID {
        let url = directory.appendingPathComponent("device.json")
        if let data = try? Data(contentsOf: url), var device = try? JSONDecoder().decode(DeviceID.self, from: data) {
            if device.name != name {
                device.name = name
                try? JSONEncoder().encode(device).write(to: url, options: .atomic)
            }
            return device
        }
        let device = DeviceID(name: name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(device).write(to: url, options: .atomic)
        return device
    }
}

/// When and where a record last changed. The newest wins; at the same millisecond the device
/// ID decides, so every device picks the same winner.
public struct Stamp: Codable, Hashable, Sendable, Comparable {
    /// Whole milliseconds, as stored, so a stamp read back compares equal to the one written.
    public private(set) var date: Date
    public var device: DeviceID

    public init(date: Date, device: DeviceID) {
        self.date = LibraryCoding.rounded(date)
        self.device = device
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(date: try c.decode(Date.self, forKey: .date), device: try c.decode(DeviceID.self, forKey: .device))
    }

    public static func < (a: Stamp, b: Stamp) -> Bool {
        if a.date != b.date { return a.date < b.date }
        return a.device.id.uuidString < b.device.id.uuidString
    }

    // Equal stamps are the same change: same moment, same device.
    public static func == (a: Stamp, b: Stamp) -> Bool { a.date == b.date && a.device.id == b.device.id }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(date)
        hasher.combine(device.id)
    }
}

/// The photo's original file, beside its `.keepers` folder.
public struct Original: Codable, Hashable, Sendable {
    /// What the original is. A string underneath, so a kind from a newer app still decodes.
    public struct Kind: RawRepresentable, Codable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(rawValue)
        }

        public static let raf = Kind(rawValue: "raf")
        public static let nef = Kind(rawValue: "nef")
        public static let dng = Kind(rawValue: "dng")
        public static let merged = Kind(rawValue: "merged")
        public static let jpeg = Kind(rawValue: "jpeg")

        /// A camera's own RAW, by its file: "raf" for a RAF, "nef" for a NEF (and the lowercase
        /// extension for any other).
        public static func cameraRAW(_ url: URL) -> Kind {
            let ext = url.pathExtension.lowercased()
            return ext.isEmpty ? .raf : Kind(rawValue: ext)
        }
    }

    public var fileName: String
    public var kind: Kind
    public var size: Int64
    /// With DNG saves, the RAF kept beside it.
    public var keptRAF: String?

    public init(fileName: String, kind: Kind, size: Int64, keptRAF: String? = nil) {
        self.fileName = fileName
        self.kind = kind
        self.size = size
        self.keptRAF = keptRAF
    }
}

/// `<name>.keepers/item.json`: one photo.
public struct LibraryPhotoItem: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version = LibraryPhotoItem.currentVersion
    /// `Shot.key` (camera, name and size). A frame kept anywhere is kept: the camera part is as each device named it, so devices match on `Shot.fileIdentity` (`CullingModel.keptElsewhereKey`).
    public let key: String
    /// DSCF1234 / DSCF2729-merged.
    public var name: String
    public var captureDate: Date?
    /// The moment's first frame's key, as keepers.v1.
    public var moment: String?
    public var original: Original
    public var mainVariant: UUID
    public var modified: Stamp
    /// What the camera recorded (Info), read from the original. Absent in records from before
    /// it was kept, and filled in once the original is on a device (`recordCamera`); not an
    /// edit (`filled(from:)`).
    public var camera: CameraInfo?
    /// The auto masks and what was measured with them (docs/MASKS-PLAN.md M2), shared by every
    /// variant and device: a reference to their record, a measurement file in the store.
    /// Measured once from the original (`LightsmithLibrary.recordMeasurements`) and replaced only by
    /// Regenerate; not an edit (`filled(from:)`). An older app drops it when it writes the item
    /// back, and the next device to open the photo measures again.
    public var measurements: PhotoMeasurements.Ref?
    /// The masks measured again with removals in (docs/REMOVE-PLAN.md, "Masks after a removal"),
    /// so a removed person is out of People and the Subject: each a `PhotoMeasurements` record's
    /// file, by "<generation> <removals>" (`measurements`' generation, so Regenerate measures them
    /// again; `EditSettings.removalMasksKey`), shared by every variant with those removals. Measured once per set, never again; not an edit (`filled(from:)`). Nil
    /// when there are none.
    public var removalMeasurements: [String: String]?

    public init(key: String, name: String, captureDate: Date?, moment: String?,
                original: Original, mainVariant: UUID, modified: Stamp, camera: CameraInfo? = nil) {
        self.camera = camera
        self.key = key
        self.name = name
        self.captureDate = captureDate.map(LibraryCoding.rounded)
        self.moment = moment
        self.original = original
        self.mainVariant = mainVariant
        self.modified = modified
    }

    /// Written by a newer app: read, never written back.
    public var isReadOnly: Bool { version > Self.currentVersion }

    /// This copy with what isn't an edit taken from other copies of it: facts read from the
    /// original (camera details, the measurements), which any device may fill in without a new
    /// stamp, so they never compete with a real change made elsewhere. Of several copies'
    /// measurements, every device keeps the same (`PhotoMeasurements.preferred`).
    public func filled(from others: [LibraryPhotoItem]) -> LibraryPhotoItem {
        var item = self
        if item.camera == nil { item.camera = others.lazy.compactMap(\.camera).first }
        item.measurements = ([measurements] + others.map(\.measurements)).compactMap { $0 }
            .reduce(nil) { kept, next in kept.map { PhotoMeasurements.Ref.preferred($0, next) } ?? next }
        // Every copy's; two devices' records of one set: the same one everywhere (the first by name).
        let removed = ([removalMeasurements] + others.map(\.removalMeasurements)).compactMap { $0 }
            .reduce(into: [String: String]()) { all, next in all.merge(next) { min($0, $1) } }
        item.removalMeasurements = removed.isEmpty ? nil : removed
        return item
    }
}

/// `<name>.keepers/variant-<id>.json`: one recipe and its export history.
public struct Variant: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version = Variant.currentVersion
    public let id: UUID
    public var name: String
    /// When the variant was made, for ordering the variant strip (not in the plan's sketch;
    /// absent in a record, it's the last change).
    public var created: Date
    public var settings: EditSettings
    /// What Auto set when it last ran on this variant (before any slider moved after it), for
    /// pasting corrections "based on Auto" (docs/DESKTOP-PLAN.md, Batch edits). nil: Auto never
    /// ran, or Reset cleared it. An older app drops it when it writes the variant back, which
    /// only means "based on Auto" isn't offered for it.
    public var auto: EditSettings?
    /// The owner's Mark Auto Miss on this variant (`AutoMiss`), nil if never marked. An older app
    /// drops it when it writes the variant back.
    public var autoMiss: AutoMiss?
    /// A marker, so a sync doesn't bring a deleted variant back.
    public var deleted: Bool
    public var exports: [ExportRecord]
    public var modified: Stamp
    /// The recipe (or the record) comes from a newer app: shown, exported from its preview,
    /// never edited or written back, so this device can't downgrade it ("Edited in a newer
    /// Photos"). Not stored.
    public private(set) var isReadOnly = false

    public init(id: UUID = UUID(), name: String, settings: EditSettings, auto: EditSettings? = nil,
                deleted: Bool = false, exports: [ExportRecord] = [], created: Date? = nil, modified: Stamp) {
        self.id = id
        self.name = name
        self.settings = settings
        self.auto = auto
        self.deleted = deleted
        self.exports = exports
        self.created = LibraryCoding.rounded(created ?? modified.date)
        self.modified = modified
    }

    /// The recipe's hash, for "changed since export" (●).
    public var settingsHash: String { LibraryCoding.hash(settings) }
    /// Never edited: still the blank recipe a keep starts with (any edit, even back to the
    /// start, sets at least the photo's base exposure).
    public var isUnedited: Bool { settings == EditSettings() }

    /// The settings it opens with on `source` (`EditSettings.opening`).
    public func opening(on source: EditRenderer.Source) -> (EditSettings, [EditSettings.OpeningChange]) {
        EditSettings.opening(isUnedited ? nil : settings, on: source)
    }

    /// The newest export from any device.
    public var lastExport: ExportRecord? { exports.max { $0.date < $1.date } }

    public var exportState: ExportState {
        guard let last = lastExport else { return .never }
        return last.settingsHash == settingsHash ? .exported : .changedSinceExport
    }

    private enum CodingKeys: String, CodingKey { case version, id, name, created, settings, auto, autoMiss, deleted, exports, modified }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        exports = try c.decodeIfPresent([ExportRecord].self, forKey: .exports) ?? []
        modified = try c.decode(Stamp.self, forKey: .modified)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? modified.date
        // As stored; a recipe this app can open is brought up to the current version, as a
        // Photos edit is (`EditSettings.decode`).
        let stored = try c.decode(EditSettings.self, forKey: .settings)
        if let opened = EditSettings.opened(stored) {
            settings = opened
        } else {
            settings = stored
            isReadOnly = true
        }
        // Kept as stored when this app can't open it (a newer app's), so it isn't lost.
        auto = try c.decodeIfPresent(EditSettings.self, forKey: .auto)?.openedOrStored
        // A miss that can't be read is dropped, not the variant.
        autoMiss = (try? c.decodeIfPresent(AutoMiss.self, forKey: .autoMiss)) ?? nil
        if version > Self.currentVersion { isReadOnly = true }
    }

    public func encode(to encoder: Encoder) throws {
        // Belt and braces: the library never writes a read-only variant, and this makes sure.
        guard !isReadOnly else { throw LibraryError.readOnly }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(created, forKey: .created)
        try c.encode(settings.forStorage, forKey: .settings)
        try c.encodeIfPresent(auto?.storedKeepingNewer, forKey: .auto)
        try c.encodeIfPresent(autoMiss, forKey: .autoMiss)
        try c.encode(deleted, forKey: .deleted)
        try c.encode(exports, forKey: .exports)
        try c.encode(modified, forKey: .modified)
    }
}

/// A variant's state against its exports: none, ✓, or ● (changed since its last export).
public enum ExportState: String, Sendable, Equatable {
    case never, exported, changedSinceExport
}

/// One export of a variant, from any device.
public struct ExportRecord: Codable, Hashable, Sendable {
    public var date: Date
    public var device: DeviceID
    public var destination: Destination
    public var preset: ExportPreset
    /// The recipe's hash when it was exported (`LibraryCoding.hash`).
    public var settingsHash: String

    public init(date: Date, device: DeviceID, destination: Destination, preset: ExportPreset, settingsHash: String) {
        self.date = LibraryCoding.rounded(date)
        self.device = device
        self.destination = destination
        self.preset = preset
        self.settingsHash = settingsHash
    }

    // The same export: two devices merging their histories keep one of each.
    public static func == (a: ExportRecord, b: ExportRecord) -> Bool {
        a.date == b.date && a.device.id == b.device.id && a.destination == b.destination
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(date)
        hasher.combine(device.id)
        hasher.combine(destination)
    }
}

/// Where an export went.
public enum Destination: Codable, Hashable, Sendable {
    /// A new Photos asset, by its local identifier (meaningful only on the device that made it).
    case photos(localIdentifier: String)
    case share
    case files
    /// A destination from a newer app.
    case other(String)

    private enum CodingKeys: String, CodingKey { case type, localIdentifier }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "photos": self = .photos(localIdentifier: try c.decodeIfPresent(String.self, forKey: .localIdentifier) ?? "")
        case "share": self = .share
        case "files": self = .files
        default: self = .other(type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .photos(let id):
            try c.encode("photos", forKey: .type)
            try c.encode(id, forKey: .localIdentifier)
        case .share: try c.encode("share", forKey: .type)
        case .files: try c.encode("files", forKey: .type)
        case .other(let type): try c.encode(type, forKey: .type)
        }
    }
}

/// The export sheet's settings.
public struct ExportPreset: Codable, Hashable, Sendable {
    public struct Format: RawRepresentable, Codable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(rawValue)
        }
        public static let jpeg = Format(rawValue: "jpeg")
        public static let heic = Format(rawValue: "heic")
    }

    public struct Quality: RawRepresentable, Codable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(rawValue)
        }
        public static let high = Quality(rawValue: "high")
        public static let standard = Quality(rawValue: "standard")
    }

    /// The long edge in pixels; nil is full size.
    public var longEdge: Int?
    public var format: Format
    public var quality: Quality
    /// For Photos a RAW+JPEG asset; for Share and Files the RAF as a second file.
    public var includeRAW: Bool
    public var includeLocation: Bool

    public init(longEdge: Int? = nil, format: Format = .jpeg, quality: Quality = .high,
                includeRAW: Bool = false, includeLocation: Bool = true) {
        self.longEdge = longEdge
        self.format = format
        self.quality = quality
        self.includeRAW = includeRAW
        self.includeLocation = includeLocation
    }

    /// Full-size JPEG, high quality, with location: what saving did before export settings.
    public static let standard = ExportPreset()

    private enum CodingKeys: String, CodingKey { case longEdge, format, quality, includeRAW, includeLocation }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        longEdge = try c.decodeIfPresent(Int.self, forKey: .longEdge)
        format = try c.decodeIfPresent(Format.self, forKey: .format) ?? .jpeg
        quality = try c.decodeIfPresent(Quality.self, forKey: .quality) ?? .high
        includeRAW = try c.decodeIfPresent(Bool.self, forKey: .includeRAW) ?? false
        includeLocation = try c.decodeIfPresent(Bool.self, forKey: .includeLocation) ?? true
    }
}

extension ExportPreset {
    /// The file extension the format writes.
    public var fileExtension: String { format == .heic ? "heic" : "jpg" }

    /// Lossy compression for the format and quality: what the editor saves at for High.
    public var compression: Double {
        switch (format, quality) {
        case (.heic, .standard): return 0.75
        case (.heic, _): return 0.9
        case (_, .standard): return 0.8
        default: return 0.92
        }
    }

    /// Where this device remembers the sheet's last settings.
    public static let defaultsKey = "library.exportPreset"

    /// The settings last used on this device, else `standard`.
    public static func lastUsed(in defaults: UserDefaults = .standard) -> ExportPreset {
        guard let data = defaults.data(forKey: defaultsKey),
              let preset = try? JSONDecoder().decode(ExportPreset.self, from: data) else { return .standard }
        return preset
    }

    public func remember(in defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

public enum LibraryError: Error, Equatable, Sendable {
    /// A record or recipe from a newer app, which this one must not write.
    case readOnly
    case unknownItem(String)
    case unknownVariant(UUID)
    case unknownPreset(UUID)
    case unknownRefinedStock(UUID)
    /// Not a built-in stock a refined stock can start from.
    case unknownStock(String)
    /// A photo keeps at least one variant; delete the photo instead.
    case lastVariant
    /// The library folder can't be listed (signed out, bookmark broken, offline and not cached).
    case folderUnavailable
    case unreadableRecord(String)
    /// Find original: the picked file isn't the photo's original (its size differs).
    case notTheSameFile
    /// Shuffle: today's photo can't be skipped (the last chance, or the day is done), or
    /// there's no photo today to edit.
    case shuffleUnavailable
}

extension LibraryError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .readOnly: return "It was made by a newer version of Lightsmith, so this one can't change it."
        case .unknownItem: return "It isn't in the Lightsmith Library any more."
        case .shuffleUnavailable: return "Today's Shuffle photo can't be changed now."
        case .unknownVariant: return "That variant isn't in the library any more."
        case .unknownPreset: return "That preset isn't in the library any more."
        case .unknownRefinedStock: return "That stock isn't in the library any more."
        case .unknownStock: return "A refined stock starts from one of the app's own stocks."
        case .lastVariant: return "A photo keeps at least one variant."
        case .folderUnavailable: return "The library's folder can't be reached."
        case .unreadableRecord(let name): return "Couldn't read \(name)."
        case .notTheSameFile: return "That isn't the same file: its size is different."
        }
    }
}

/// How records are written: readable JSON, sorted keys, dates as ISO 8601 with milliseconds.
public enum LibraryCoding {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(string(from: date))
        }
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let text = try c.decode(String.self)
            guard let date = date(from: text) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not an ISO 8601 date: \(text)")
            }
            return date
        }
        return d
    }

    /// Whole milliseconds since 1970, the precision records keep.
    static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    /// `date` as it reads back from a record. Always made the same way from whole
    /// milliseconds, so a stamp in memory and the same stamp decoded are equal.
    public static func rounded(_ date: Date) -> Date { Date(millis: millis(date)) }

    // ISO8601DateFormatter is thread-safe.
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func string(from date: Date) -> String {
        let ms = millis(date)
        let seconds = ms >= 0 ? ms / 1000 : -((-ms + 999) / 1000)
        let fraction = ms - seconds * 1000
        let whole = iso.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        return String(whole.dropLast()) + String(format: ".%03dZ", Int32(fraction))
    }

    static func date(from text: String) -> Date? {
        var whole = text
        var fraction: Int64 = 0
        if let dot = text.firstIndex(of: "."), let z = text.lastIndex(of: "Z"), dot < z {
            let digits = text[text.index(after: dot)..<z].prefix(3)
            guard digits.allSatisfy(\.isNumber) else { return nil }
            fraction = Int64(String(digits).padding(toLength: 3, withPad: "0", startingAt: 0)) ?? 0
            whole = String(text[..<dot]) + "Z"
        }
        guard let date = iso.date(from: whole) else { return nil }
        return Date(millis: Int64(date.timeIntervalSince1970.rounded()) * 1000 + fraction)
    }

    /// A stable hash of a recipe: the same settings give the same hash on every device and in
    /// every launch (unlike `Hasher`). From the stored JSON, sorted keys, so it covers exactly
    /// what's saved.
    public static func hash(_ settings: EditSettings) -> String { hash((try? settings.encoded()) ?? Data()) }

    /// The first 128 bits of `data`'s SHA-256, hex.
    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// A short stable name for a string (outbox and staging entries).
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

extension Date {
    init(millis: Int64) { self.init(timeIntervalSince1970: TimeInterval(millis) / 1000) }
}
