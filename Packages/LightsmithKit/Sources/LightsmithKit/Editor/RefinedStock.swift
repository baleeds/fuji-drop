import Foundation
import Synchronization

// Refined stocks (docs/STOCK-REFINERY-PLAN.md, "Stock versions"): a built-in stock refined with
// the colour editor, saved as a stock of its own. A refined stock is its settings, not a bake.
// Each saved change makes a `StockVersion` that never changes, named by a hash of its settings;
// the stock's name (`RefinedStock`) points at its latest. An edit stores only the version it
// uses, as its stock: "refined:<version id>" (`RefinedStocks.stockID`). An app from before
// refined stocks doesn't have that stock, so it opens the edit read-only, as a newer app's.

/// One version of a refined stock: its base stock, the base's own Intensity, its tone curves, the
/// colour editor's settings and the Shadows, Midtones and Highlights wheels. Never changes once made; its `id` is
/// a hash of everything else.
public struct StockVersion: Codable, Equatable, Sendable, Identifiable {
    /// Bumped when what a version holds changes meaning; a version from a newer format can't be
    /// rendered here, and edits on it open read-only. Format 2 added the wheels (`grading`) and
    /// tone curves (`tones`); a version without either is still written as format 1, so it reads
    /// (and hashes) as before. Format 3 added film tone (`film`) and starting effects (`effects`); a
    /// version without them is written as format 2 or 1.
    public static let currentFormat = 3

    public let format: Int
    /// A hash of the rest: the same settings make the same version on every device.
    public private(set) var id: String
    /// The refined stock (`RefinedStock.id`) it's a version of.
    public let stock: UUID
    /// The built-in stock it starts from (`StockLibrary`).
    public let base: String
    /// The base stock's own Intensity, 0…1: part of the refined stock, under the photo's.
    public let baseAmount: Double
    /// The colour editor's settings: ranges, curves, warp, Density and the Offset wheel.
    public let studio: ColorStudio
    /// The Shadows, Midtones and Highlights wheels and Balance, before the editor (as a photo's).
    public let grading: ColorGrading
    /// Luma and the channels' curves, first after the base stock.
    public let tones: ToneCurves
    /// Film tone (`FilmTone`): Contrast about a pivot on the base stock's codes; Toe, Shoulder,
    /// Fade and White point with the tone curves, before the Luma curve.
    public let film: FilmTone
    /// The grain, grain size and halation a photo starts with when the stock is picked (each
    /// photo can change them); nil: its base stock's.
    public let effects: FilmEffects?

    /// A new version: its id is worked out from its settings. `studio` keeps its curves and warp.
    public init(stock: UUID, base: String, baseAmount: Double, studio: ColorStudio, grading: ColorGrading = ColorGrading(),
                tones: ToneCurves = ToneCurves(), film: FilmTone = FilmTone(), effects: FilmEffects? = nil) {
        let amount = min(max(baseAmount.isFinite ? baseAmount : 1, 0), 1)
        let film = film.clamped
        // The oldest format that holds what's set, so a version without the newer parts reads
        // (and hashes) as before them.
        format = !film.isIdentity || effects != nil ? Self.currentFormat : grading.isIdentity && tones.isIdentity ? 1 : 2
        self.stock = stock
        self.base = base
        self.baseAmount = amount
        var studio = studio
        studio.showing = nil
        self.studio = studio
        self.grading = grading
        self.tones = tones.isIdentity ? ToneCurves() : tones
        self.film = film.isIdentity ? FilmTone() : film
        self.effects = effects?.clamped
        // The hash of everything else, as stored (sorted keys), with the id blank.
        id = ""
        id = LibraryCoding.hash((try? LibraryCoding.encoder().encode(self)) ?? Data())
    }

    /// The built-in stock it starts from, if this app has it.
    public var baseStock: FilmStock? { StockLibrary.stock(base) }

    /// The effects a photo starts with on it: its own, else its base's (nil: none).
    public var startingEffects: FilmEffects? { effects ?? baseStock?.header.effects }

    /// The version can be rendered here: its format is known and its base stock is in the app.
    public var isReadable: Bool { format <= Self.currentFormat && baseStock != nil }

    /// Its colour settings in words, for a line under the stock ("3 ranges", "curves", "wheels",
    /// …): empty when it changes no colour of its base's.
    public var parts: [String] {
        (film.isIdentity ? [] : ["film tone"]) + (tones.isIdentity ? [] : ["tone curves"]) + studio.parts + (grading.isNeutral ? [] : ["wheels"])
            + (effects == nil ? [] : ["effects"])
    }

    private enum CodingKeys: String, CodingKey { case format, id, stock, base, baseAmount, studio, grading, tones, film, effects }

    /// The id is read as stored (the file's name), not worked out again: a newer format's
    /// settings may not survive this app's reading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 1
        id = try c.decode(String.self, forKey: .id)
        stock = try c.decode(UUID.self, forKey: .stock)
        base = try c.decode(String.self, forKey: .base)
        let amount = (try? c.decodeIfPresent(Double.self, forKey: .baseAmount)) ?? 1
        baseAmount = amount.isFinite ? min(max(amount, 0), 1) : 1
        studio = (try? c.decodeIfPresent(ColorStudio.self, forKey: .studio)) ?? ColorStudio()
        grading = (try? c.decodeIfPresent(ColorGrading.self, forKey: .grading)) ?? ColorGrading()
        tones = (try? c.decodeIfPresent(ToneCurves.self, forKey: .tones)) ?? ToneCurves()
        film = ((try? c.decodeIfPresent(FilmTone.self, forKey: .film)) ?? FilmTone()).clamped
        effects = try? c.decodeIfPresent(FilmEffects.self, forKey: .effects)
    }

    /// The wheels, tone curves, film tone and effects only when set: a version without them is stored as before they existed.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(format, forKey: .format)
        try c.encode(id, forKey: .id)
        try c.encode(stock, forKey: .stock)
        try c.encode(base, forKey: .base)
        try c.encode(baseAmount, forKey: .baseAmount)
        try c.encode(studio, forKey: .studio)
        if !grading.isIdentity { try c.encode(grading, forKey: .grading) }
        if !tones.isIdentity { try c.encode(tones, forKey: .tones) }
        if !film.isIdentity { try c.encode(film, forKey: .film) }
        try c.encodeIfPresent(effects, forKey: .effects)
    }
}

/// A refined stock's name: what the stock grid shows, pointing at its latest version. Synced like
/// a preset: the newest `Stamp` wins, deleting leaves a marker (its versions stay, for the photos
/// and presets on them), and one from a newer app is shown but never written back.
public struct RefinedStock: Codable, Equatable, Sendable, Identifiable, StampedRecord {
    public static let currentFormat = 1

    public var format = RefinedStock.currentFormat
    public let id: UUID
    public var name: String
    /// Its latest version (`StockVersion.id`).
    public var version: String
    public var created: Date
    /// A marker, so a sync doesn't bring a deleted stock back.
    public var deleted: Bool
    public var modified: Stamp
    /// From a newer app: shown, never renamed or written back. Not stored.
    public private(set) var isReadOnly = false

    public init(id: UUID = UUID(), name: String, version: String, deleted: Bool = false, created: Date? = nil,
                modified: Stamp) {
        self.id = id
        self.name = name
        self.version = version
        self.deleted = deleted
        self.created = LibraryCoding.rounded(created ?? modified.date)
        self.modified = modified
    }

    public var record: SharedRecord { .refinedStock(id) }

    /// Its name, or "Untitled Stock" when it has none.
    public var displayName: String { name.isEmpty ? "Untitled Stock" : name }

    private enum CodingKeys: String, CodingKey { case format, id, name, version, created, deleted, modified }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 1
        id = try c.decode(UUID.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        version = try c.decode(String.self, forKey: .version)
        modified = try c.decode(Stamp.self, forKey: .modified)
        created = (try? c.decodeIfPresent(Date.self, forKey: .created)) ?? modified.date
        deleted = (try? c.decodeIfPresent(Bool.self, forKey: .deleted)) ?? false
        isReadOnly = format > Self.currentFormat
    }

    public func encode(to encoder: Encoder) throws {
        guard !isReadOnly else { throw LibraryError.readOnly }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(format, forKey: .format)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(version, forKey: .version)
        try c.encode(created, forKey: .created)
        try c.encode(deleted, forKey: .deleted)
        try c.encode(modified, forKey: .modified)
    }
}

/// The refined stocks this app knows, for the renderer and the pickers: every version and name
/// the library has read (`LightsmithLibrary` registers them as it reads its catalog and the
/// store's changes). Versions never change and are named by their settings, so one registry
/// serves every library in the app.
public final class RefinedStocks: Sendable {
    public static let shared = RefinedStocks()

    /// What an edit stores as its stock for a version: "refined:<id>".
    public static func stockID(forVersion id: String) -> String { prefix + id }

    /// The version an edit's stock names, if it's a refined stock's.
    public static func versionID(inStock stock: String) -> String? {
        stock.hasPrefix(prefix) ? String(stock.dropFirst(prefix.count)) : nil
    }

    static let prefix = "refined:"

    private struct State {
        var versions: [String: StockVersion] = [:]
        var stocks: [UUID: RefinedStock] = [:]
    }
    private let state = Mutex(State())

    public init() {}

    public func register(_ version: StockVersion) { state.withLock { $0.versions[version.id] = version } }

    public func register(_ stock: RefinedStock) { state.withLock { $0.stocks[stock.id] = stock } }

    public func version(_ id: String) -> StockVersion? { state.withLock { $0.versions[id] } }

    func stock(_ id: UUID) -> RefinedStock? { state.withLock { $0.stocks[id] } }

    /// What a version is called: its stock's name (even once deleted), else its base's.
    public func name(ofVersion id: String) -> String? {
        guard let version = version(id) else { return nil }
        return stock(version.stock)?.displayName ?? version.baseStock.map { "\($0.name) Refined" }
    }

    /// Tests: forget everything.
    func removeAll() { state.withLock { $0 = State() } }
}
