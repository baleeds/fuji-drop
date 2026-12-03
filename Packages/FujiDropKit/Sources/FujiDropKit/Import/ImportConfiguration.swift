import Foundation

/// The limits import and culling work within. Today's numbers are the iPhone's: a phone has
/// little memory and few cores to spare. The Mac app picks its own (larger thumbnails, more
/// RAFs kept, more Vision requests at once) without touching the culling code.
public struct ImportConfiguration: Sendable {
    /// Long side of the thumbnails shown in feeds and strips (from the embedded preview).
    public var thumbnailPixels: Int
    /// Long side of the image a Vision feature print is made from (grouping into moments).
    public var featurePrintPixels: Int
    /// Long side of the image best-shot scoring measures: the whole 1920 px preview.
    public var scorePixels: Int
    /// Downloaded RAFs kept at once (compare, saves, merges). About 33 MB each on the X-T1.
    public var rawCacheKeep: Int
    /// Vision requests allowed at once across the app (`VisionGate`). Process-wide: the model
    /// applies it when it's created.
    public var visionRequestsAtOnce: Int
    /// Spread-out photos read first for each day's collage in the days list.
    public var daySamples: Int
    /// Where "Also keep RAF files" puts originals. On the phone, Documents/RAF, which the
    /// Files app shows.
    public var keptRAFFolder: URL

    public init(thumbnailPixels: Int = 360,
                featurePrintPixels: Int = 512,
                scorePixels: Int = 1920,
                rawCacheKeep: Int = RawCache.defaultKeep,
                visionRequestsAtOnce: Int = 2,
                daySamples: Int = 3,
                keptRAFFolder: URL = ImportConfiguration.documentsRAFFolder) {
        self.thumbnailPixels = thumbnailPixels
        self.featurePrintPixels = featurePrintPixels
        self.scorePixels = scorePixels
        self.rawCacheKeep = rawCacheKeep
        self.visionRequestsAtOnce = visionRequestsAtOnce
        self.daySamples = daySamples
        self.keptRAFFolder = keptRAFFolder
    }

    /// The phone's limits, as they've always been.
    public static let iPhone = ImportConfiguration()

    /// Documents/RAF, the phone's "Also keep RAF files" folder.
    public static var documentsRAFFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RAF", isDirectory: true)
    }
}
