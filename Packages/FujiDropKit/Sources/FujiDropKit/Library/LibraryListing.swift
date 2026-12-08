import CoreImage
import Foundation

/// The Keepers library as the Library screens list it, on the iPhone and the Mac: every keeper
/// with its variants and their local previews, grouped into days (newest first) and moments.
public struct LibraryListing: Sendable {
    /// One keeper: its main variant first among `variants` is what the Library shows.
    public struct Keeper: Identifiable, Equatable, Sendable {
        /// `Shot.key`.
        public let id: String
        public let name: String
        public let date: Date?
        public let moment: String?
        public let mainVariant: UUID
        /// Live variants, oldest first.
        public let variants: [VariantEntry]
        public let originalStatus: OriginalStatus
        public let camera: CameraInfo?

        public var main: VariantEntry? { variants.first { $0.isMain } }
        /// The main variant has been edited.
        public var isEdited: Bool { main?.isEdited ?? false }
    }

    /// One variant, for the viewer's strip and the export dots.
    public struct VariantEntry: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let key: String
        public let name: String
        /// The local preview (~1920 px); may not be there yet.
        public let previewURL: URL
        /// Changes whenever the preview does (the variant changed, or the file was written:
        /// fetched, or rewritten by an editor or for another device's change): keys decoded
        /// images, so a newer preview always loads, never the one before it.
        public let previewVersion: String
        /// The variant as of its last change, whatever its preview file (an editor's picture
        /// stands in for the preview of exactly this change while its file is written).
        public let change: String
        public let state: ExportState
        public let isMain: Bool
        public let isEdited: Bool
        /// The preview's width over height, read from its header; nil until it's here.
        public let aspect: Double?

        public var ref: VariantRef { VariantRef(key: key, id: id) }

        private static let aspects = AspectCache()

        public init(key: String, variant: Variant, previewURL: URL, isMain: Bool) {
            id = variant.id
            self.key = key
            name = variant.name
            self.previewURL = previewURL
            change = Self.change(of: variant)
            let written = (try? FileManager.default.attributesOfItem(atPath: previewURL.path))?[.modificationDate] as? Date
            let here = written != nil
            previewVersion = "\(change)|\(written?.timeIntervalSince1970 ?? 0)"
            // Read once per preview version: a reload doesn't open every file again.
            aspect = here ? Self.aspects.value(for: previewVersion) { ImageLoading.aspect(at: previewURL) } : nil
            state = variant.exportState
            self.isMain = isMain
            isEdited = !variant.isUnedited
        }

        /// A variant as of its last change (`change`).
        public static func change(of variant: Variant) -> String {
            "\(variant.id.uuidString)|\(variant.modified.date.timeIntervalSince1970)"
        }
    }

    /// A day of keepers.
    public struct Day: Identifiable, Sendable {
        /// `DayGroup.id`: the day's start in seconds, or "undated".
        public let id: String
        /// Start of the day; nil for undated keepers.
        public let date: Date?
        /// "Friday, Nov 28".
        public let title: String
        /// Keeper ids, moment by moment, each moment in time order.
        public let moments: [[String]]
        /// A few keepers spread across the day (the iPhone's collage).
        public let sampleIDs: [String]
        /// "14 kept · 9:12 AM – 5:40 PM".
        public let subtitle: String

        public var count: Int { moments.reduce(0) { $0 + $1.count } }
    }

    public var keepers: [String: Keeper] = [:]
    public var days: [Day] = []

    public init(keepers: [String: Keeper] = [:], days: [Day] = []) {
        self.keepers = keepers
        self.days = days
    }

    /// Every keeper in the library with a main variant.
    public static func keepers(in library: KeepersLibrary) async -> [String: Keeper] {
        var found: [String: Keeper] = [:]
        for item in await library.items {
            guard let main = await library.mainVariant(of: item.key) else { continue }
            var variants: [VariantEntry] = []
            for variant in await library.variants(of: item.key) {
                let url = await library.previewURL(for: VariantRef(key: item.key, id: variant.id))
                variants.append(VariantEntry(key: item.key, variant: variant, previewURL: url, isMain: variant.id == main.id))
            }
            found[item.key] = Keeper(id: item.key, name: item.name, date: item.captureDate, moment: item.moment,
                                     mainVariant: main.id, variants: variants,
                                     originalStatus: await library.originalStatus(of: item.key), camera: item.camera)
        }
        return found
    }

    /// Reads the library and groups it.
    public static func load(_ library: KeepersLibrary, burstGap: TimeInterval = 3, samples: Int = 4) async -> LibraryListing {
        let keepers = await keepers(in: library)
        return LibraryListing(keepers: keepers, days: days(keepers.values.map { $0 }, burstGap: burstGap, samples: samples) {
            (date: $0.date, id: $0.id, moment: $0.moment)
        })
    }

    /// Days of `items` (newest first), each split into moments, as both Libraries group them.
    public static func days<T>(_ items: [T], burstGap: TimeInterval = 3, samples: Int,
                               fields: (T) -> (date: Date?, id: String, moment: String?)) -> [Day] {
        DayGrouping.days(items, date: { fields($0).date }, id: { fields($0).id }, samples: samples).map { day in
            let moments = KeeperGrouping.moments(day.items, date: { fields($0).date }, id: { fields($0).id },
                                                 moment: { fields($0).moment }, burstGap: burstGap)
            let count = day.items.count == 1 ? "1 kept" : "\(day.items.count) kept"
            return Day(id: day.id, date: day.day, title: DayGrouping.title(day.day),
                       moments: moments.map { $0.map { fields($0).id } },
                       sampleIDs: day.samples.map { fields($0).id },
                       subtitle: [count, DayGrouping.timeSpan(day.items.compactMap { fields($0).date })].compactMap { $0 }
                           .joined(separator: " · "))
        }
    }
}

/// Writing one library variant as an export file, on either device.
public enum LibraryExportRender {
    /// Writes `variant` to `picture`: rendered from `original` as `preset` asks, or, without the
    /// original, from its preview at the preview's size (without location). `masks`: the
    /// keeper's saved masks when the recipe uses them (`KeepersLibrary.masks(for:of:original:)`).
    public static func write(_ variant: Variant, original: URL?, masks: EditMasks?, preview: URL, to picture: URL,
                             preset: ExportPreset) async throws {
        if let original {
            let settings = variant.isUnedited ? nil : variant.settings
            try await Background.raw { () -> Result<Void, Error> in
                Result { try RecipeRender.write(original: original, settings: settings, masks: masks, to: picture, preset: preset) }
            }.get()
        } else {
            try await Background.decode { () -> Result<Void, Error> in
                Result {
                    guard let image = CIImage(contentsOf: preview) else { throw LibraryOriginalError.originalMissing }
                    try EditRenderer.writeExport(image, metadataFrom: preview, to: picture, format: preset.format,
                                                 quality: preset.compression, keepLocation: false)
                }
            }.get()
        }
    }
}

/// Preview shapes already read, by preview version (a version never changes shape).
private final class AspectCache: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [String: Double] = [:]

    func value(for version: String, read: () -> Double?) -> Double? {
        if let hit = lock.withLock({ known[version] }) { return hit }
        guard let value = read() else { return nil }
        lock.withLock { known[version] = value }
        return value
    }
}
