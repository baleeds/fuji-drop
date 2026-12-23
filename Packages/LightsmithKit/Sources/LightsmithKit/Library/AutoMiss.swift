import Foundation

/// The owner's "Auto missed this one" (Mark Auto Miss, Dec 22, `docs/AUTO-PLAN.md`): what Auto
/// set and the owner's fix at the moment of marking, not where the edit ends up (taste comes
/// after), with the changes that count ticked and a note. Kept on its variant
/// (`Variant.autoMiss`), so it syncs; one per variant, marking again replaces it. Only marked
/// edits are ever read for Auto (`LightsmithLibrary.autoMisses`, Export Auto Misses on the Mac).
public struct AutoMiss: Codable, Equatable, Sendable {
    /// What Auto set (the variant's Auto baseline when marked).
    public var auto: EditSettings
    /// The edit when marked.
    public var fixed: EditSettings
    /// The changes that count: `EditControl` names, and `AutoMiss.otherName` for the rest (masks,
    /// look, crop…). The ones left out were taste.
    public var counted: [String]
    public var note: String
    public var marked: Date
    /// The app that marked it ("1.4 (212) iPhone"), so a miss is read against the Auto of its day.
    public var app: String

    public init(auto: EditSettings, fixed: EditSettings, counted: [String], note: String, marked: Date, app: String) {
        (self.auto, self.fixed, self.counted, self.note, self.marked, self.app) = (auto, fixed, counted, note, marked, app)
    }

    /// The row for everything that isn't a slider (masks, look, crop, curves…).
    public static let otherName = "Other"

    /// One change since Auto, as the sheet lists it.
    public struct Change: Equatable, Sendable, Identifiable {
        /// The control's name (`EditControl.name`), or `AutoMiss.otherName`.
        public let name: String
        /// "Exposure +0.10 EV → −0.20 EV", "Masks, look or other changes".
        public let text: String
        public var id: String { name }
    }

    /// The changes from `auto` to `fixed` on a photo with `source`: each slider moved, in the
    /// panels' order, then one row for anything else.
    public static func changes(from auto: EditSettings, to fixed: EditSettings, source: EditRenderer.Source?) -> [Change] {
        let controls = EditControls.all(for: source)
        var rows: [Change] = []
        var rest = auto
        for c in controls {
            let (a, f) = (c.get(auto), c.get(fixed))
            // At its default on both (an Area share following its slider): not moved by hand.
            guard abs(a - f) > 0.001,
                  abs(a - c.defaultValue(auto)) > 0.001 || abs(f - c.defaultValue(fixed)) > 0.001 else { continue }
            rows.append(Change(name: c.name, text: "\(c.title) \(c.text(a)) → \(c.text(f))"))
        }
        // The sliders set as fixed: whatever still differs isn't a slider.
        for c in controls where abs(c.get(rest) - c.get(fixed)) > 0.001 { c.set(&rest, c.get(fixed)) }
        if rest.forStorage != fixed.forStorage {
            rows.append(Change(name: otherName, text: "Masks, look or other changes"))
        }
        return rows
    }

    /// This miss's counted changes (`changes`, kept to `counted`).
    public func countedChanges(source: EditRenderer.Source?) -> [Change] {
        Self.changes(from: auto, to: fixed, source: source).filter { counted.contains($0.name) }
    }

    /// The app and device, for `app`.
    public static var appDescription: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        #if os(macOS)
        let device = "Mac"
        #else
        let device = "iPhone"
        #endif
        return "\(version) (\(build)) \(device)"
    }

    private enum CodingKeys: String, CodingKey { case auto, fixed, counted, note, marked, app }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // As stored when this app can't open it (a newer app's), so it isn't lost.
        auto = try c.decode(EditSettings.self, forKey: .auto).openedOrStored
        fixed = try c.decode(EditSettings.self, forKey: .fixed).openedOrStored
        counted = try c.decode([String].self, forKey: .counted)
        note = try c.decode(String.self, forKey: .note)
        marked = try c.decode(Date.self, forKey: .marked)
        app = try c.decode(String.self, forKey: .app)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(auto.storedKeepingNewer, forKey: .auto)
        try c.encode(fixed.storedKeepingNewer, forKey: .fixed)
        try c.encode(counted, forKey: .counted)
        try c.encode(note, forKey: .note)
        try c.encode(marked, forKey: .marked)
        try c.encode(app, forKey: .app)
    }
}

/// A Mark Auto Miss under way (both editors' sheet): the edit as it was when asked (what the mark
/// records, whatever happens to the edit while the sheet is up), and the variant's mark already there.
public struct AutoMissRequest: Identifiable, Sendable {
    public let ref: VariantRef
    public let auto: EditSettings
    public let fixed: EditSettings
    /// What changed since Auto, in the panels' order.
    public let changes: [AutoMiss.Change]
    /// The mark already on the variant, if any: its ticks and note to start from.
    public let existing: AutoMiss?
    public var id: VariantRef { ref }

    /// For the variant `ref` with Auto's `auto` and the edit `fixed`, reading its mark from
    /// `library`; nil when nothing changed since Auto.
    public static func make(_ ref: VariantRef, auto: EditSettings, fixed: EditSettings, source: EditRenderer.Source?,
                            library: LightsmithLibrary) async -> AutoMissRequest? {
        let changes = AutoMiss.changes(from: auto, to: fixed, source: source)
        guard !changes.isEmpty else { return nil }
        let existing = await library.variant(ref.id, of: ref.key)?.autoMiss
        return AutoMissRequest(ref: ref, auto: auto, fixed: fixed, changes: changes, existing: existing)
    }

    /// Writes the mark (nil `counted`: removes it); returns what to tell the owner.
    public func write(counted: [String]?, note: String, library: LightsmithLibrary) async throws -> String {
        let miss = counted.map { AutoMiss(auto: auto, fixed: fixed, counted: $0, note: note, marked: Date(), app: AutoMiss.appDescription) }
        try await library.updateVariant(ref.id, of: ref.key, autoMiss: .some(miss))
        return miss == nil ? "Auto miss mark removed" : "Marked as an Auto miss"
    }
}

/// Export Auto Misses (the Mac's File menu): every marked variant to a folder Auto's report reads
/// (`AutoMissReportTests`): `misses.json` and each original it can fetch, in
/// `originals/`. The app's own container is closed to anything else, so the owner picks the folder.
public enum AutoMissExport {
    /// One line of `misses.json`.
    public struct Entry: Codable, Sendable {
        public let key: String
        public let photo: String
        public let variant: UUID
        public let variantName: String
        /// The original's file name in `originals/`, nil when it wasn't on this device.
        public let original: String?
        public let miss: AutoMiss
    }

    public static let fileName = "misses.json"
    public static let originalsFolder = "originals"

    /// Writes the library's misses to `folder` (made if needed; `misses.json` replaced, originals
    /// already there kept), each photo's original from `original` (nil: not to be had here).
    /// Returns how many misses, and how many had no original.
    @discardableResult
    public static func write(_ library: LightsmithLibrary, original: (String) async -> URL?,
                             to folder: URL) async throws -> (misses: Int, withoutOriginal: Int) {
        let originals = folder.appendingPathComponent(originalsFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        var entries: [Entry] = []
        for (item, variant, miss) in await library.autoMisses() {
            var name: String?
            if let url = await original(item.key) {
                // The key's digest keeps two photos with one file name apart, the same each export.
                let file = "\(LibraryCoding.digest(item.key).prefix(8))-\(url.lastPathComponent)"
                let to = originals.appendingPathComponent(file)
                // The copy (a RAW, tens of MB) off the caller's actor; a photo's second variant finds it there.
                let copied = await Task.detached {
                    let fm = FileManager.default
                    return fm.fileExists(atPath: to.path) || (try? fm.copyItem(at: url, to: to)) != nil
                }.value
                if copied { name = file }
            }
            entries.append(Entry(key: item.key, photo: item.name, variant: variant.id, variantName: variant.name,
                                 original: name, miss: miss))
        }
        try LibraryCoding.encoder().encode(entries).write(to: folder.appendingPathComponent(fileName), options: .atomic)
        return (entries.count, entries.filter { $0.original == nil }.count)
    }
}
