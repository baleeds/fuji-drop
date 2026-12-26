import CoreImage
import Foundation

/// The Lightsmith Library as the Library screens list it, on the iPhone and the Mac: every photo
/// with its variants and their local previews, grouped into days (newest first), each in time order. The Library shows no moments:
/// they're for culling.
public struct LibraryListing: Sendable {
    /// One photo: its main variant first among `variants` is what the Library shows.
    public struct LibraryPhoto: Identifiable, Equatable, Sendable {
        /// `Shot.key`.
        public let id: String
        public let name: String
        public let date: Date?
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
        /// The variant's small preview (`LightsmithLibrary.previewURL(for:)`), for tiles; may not
        /// be there yet. Anything bigger: `LightsmithLibrary.picture(of:…)`.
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

        /// `standIn`: shown while `previewURL` isn't there, if it is (the full preview, until the
        /// small one is made from it: `LightsmithLibrary.makeSmallPreviews`).
        public init(key: String, variant: Variant, previewURL: URL, standIn: URL? = nil, isMain: Bool) {
            id = variant.id
            self.key = key
            name = variant.name
            func modified(_ url: URL) -> Date? {
                (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            }
            var url = previewURL
            var written = modified(previewURL)
            if written == nil, let standIn, let date = modified(standIn) { (url, written) = (standIn, date) }
            self.previewURL = url
            change = Self.change(of: variant)
            let here = written != nil
            previewVersion = "\(change)|\(written?.timeIntervalSince1970 ?? 0)"
            // Read once per preview version: a reload doesn't open every file again.
            aspect = here ? Self.aspects.value(for: previewVersion) { ImageLoading.aspect(at: url) } : nil
            state = variant.exportState
            self.isMain = isMain
            isEdited = !variant.isUnedited
        }

        /// A variant as of its last change (`change`).
        public static func change(of variant: Variant) -> String {
            "\(variant.id.uuidString)|\(variant.modified.date.timeIntervalSince1970)"
        }
    }

    /// A day of photos.
    public struct Day: Identifiable, Sendable {
        /// `DayGroup.id`: the day's start in seconds, or "undated".
        public let id: String
        /// Start of the day; nil for undated photos.
        public let date: Date?
        /// "Friday, Nov 28".
        public let title: String
        /// Photo ids in time order (ties by id).
        public let libraryPhotos: [String]
        /// A few photos spread across the day (the iPhone's collage).
        public let sampleIDs: [String]
        /// "14 kept · 9:12 AM – 5:40 PM".
        public let subtitle: String

        public var count: Int { libraryPhotos.count }
    }

    public var libraryPhotos: [String: LibraryPhoto] = [:]
    public var days: [Day] = []

    public init(libraryPhotos: [String: LibraryPhoto] = [:], days: [Day] = []) {
        self.libraryPhotos = libraryPhotos
        self.days = days
    }

    /// Every photo in the library with a main variant.
    public static func libraryPhotos(in library: LightsmithLibrary) async -> [String: LibraryPhoto] {
        var found: [String: LibraryPhoto] = [:]
        for item in await library.items {
            guard let main = await library.mainVariant(of: item.key) else { continue }
            var variants: [VariantEntry] = []
            for variant in await library.variants(of: item.key) {
                let ref = VariantRef(key: item.key, id: variant.id)
                variants.append(VariantEntry(key: item.key, variant: variant, previewURL: library.previewURL(for: ref),
                                             standIn: library.fullPreviewURL(for: ref), isMain: variant.id == main.id))
            }
            found[item.key] = LibraryPhoto(id: item.key, name: item.name, date: item.captureDate,
                                     mainVariant: main.id, variants: variants,
                                     originalStatus: await library.originalStatus(of: item.key), camera: item.camera)
        }
        return found
    }

    /// Reads the library and groups it.
    public static func load(_ library: LightsmithLibrary, samples: Int = 4) async -> LibraryListing {
        let libraryPhotos = await libraryPhotos(in: library)
        return LibraryListing(libraryPhotos: libraryPhotos, days: days(libraryPhotos.values.map { $0 }, samples: samples) {
            (date: $0.date, id: $0.id)
        })
    }

    /// Days of `items` (newest first), each in time order, as both Libraries show them.
    public static func days<T>(_ items: [T], samples: Int, fields: (T) -> (date: Date?, id: String)) -> [Day] {
        DayGrouping.days(items, date: { fields($0).date }, id: { fields($0).id }, samples: samples).map { day in
            let count = day.items.count == 1 ? "1 kept" : "\(day.items.count) kept"
            return Day(id: day.id, date: day.day, title: DayGrouping.title(day.day),
                       libraryPhotos: day.items.map { fields($0).id },
                       sampleIDs: day.samples.map { fields($0).id },
                       subtitle: [count, DayGrouping.timeSpan(day.items.compactMap { fields($0).date })].compactMap { $0 }
                           .joined(separator: " · "))
        }
    }
}

/// Writing one library variant as an export file, on either device.
public enum LibraryExportRender {
    /// Writes `variant` (`ref` in `library`) to `picture`: rendered from `original` as `preset`
    /// asks, or, without the original, from its full preview (fetched if it isn't here; the
    /// small one failing that) at the preview's size, without location. `masks`: the photo's
    /// saved masks when the recipe uses them (`LightsmithLibrary.masks(for:of:original:)`).
    public static func write(_ variant: Variant, _ ref: VariantRef, in library: LightsmithLibrary, original: URL?,
                             masks: EditMasks?, to picture: URL, preset: ExportPreset) async throws {
        if let original {
            let settings = variant.isUnedited ? nil : variant.settings
            try await Background.raw { () -> Result<Void, Error> in
                Result {
                    // A RAF exports from its LibRaw backing, made now if there's none. Short of
                    // memory, its big draws go in bands (set here: task locals don't cross the queue).
                    try EditRenderer.$bandsWhenShort.withValue(true) {
                        try LibRawBacking.exporting(original) {
                            try RecipeRender.write(original: original, settings: settings, masks: masks, to: picture, preset: preset)
                        }
                    }
                }
            }.get()
        } else {
            let preview = await library.fullPreview(for: ref) ?? library.previewURL(for: ref)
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
