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
    /// How long downloaded RAFs stay (compare, saves, merges; about 33 MB each on the X-T1).
    public var rawCache: RawCache.Policy
    /// Bytes of full-resolution renders kept (`FullResolutionCache`, ~64 MB each): compare's,
    /// reused when keeping. Process-wide, like `visionRequestsAtOnce`.
    public var fullResolutionCacheBytes: Int
    /// Vision requests allowed at once across the app (`VisionGate`). Process-wide: the model
    /// applies it when it's created.
    public var visionRequestsAtOnce: Int
    /// Spread-out photos read first for each day's collage in the days list.
    public var daySamples: Int
    /// Where "Also keep RAF files" puts originals. On the phone, Documents/RAF, which the
    /// Files app shows.
    public var keptRAFFolder: URL
    /// Copy the open day's RAFs ahead of culling (`startDayCopy`), as the Mac does.
    public var copiesOpenDay: Bool

    public init(thumbnailPixels: Int = 360,
                featurePrintPixels: Int = 512,
                scorePixels: Int = 1920,
                rawCache: RawCache.Policy = .recent(keep: RawCache.defaultKeep),
                fullResolutionCacheBytes: Int = 300_000_000,
                visionRequestsAtOnce: Int = 2,
                daySamples: Int = 3,
                keptRAFFolder: URL = ImportConfiguration.documentsRAFFolder,
                copiesOpenDay: Bool = false) {
        self.thumbnailPixels = thumbnailPixels
        self.featurePrintPixels = featurePrintPixels
        self.scorePixels = scorePixels
        self.rawCache = rawCache
        self.fullResolutionCacheBytes = fullResolutionCacheBytes
        self.visionRequestsAtOnce = visionRequestsAtOnce
        self.daySamples = daySamples
        self.keptRAFFolder = keptRAFFolder
        self.copiesOpenDay = copiesOpenDay
    }

    /// The phone's limits, as they've always been.
    public static let iPhone = ImportConfiguration()

    /// The Mac's (docs/DESKTOP-PLAN.md › Import and culling): bigger thumbnails, twice the
    /// Vision requests, the open day's RAFs copied ahead and kept for a week (no count limit:
    /// a 212-frame day is about 7 GB), and about fifteen full-resolution renders.
    public static let mac = ImportConfiguration(thumbnailPixels: 512,
                                                rawCache: .retained(maxAge: 7 * 24 * 3600),
                                                fullResolutionCacheBytes: 1_000_000_000,
                                                visionRequestsAtOnce: 4,
                                                daySamples: 4,
                                                keptRAFFolder: URL.applicationSupportDirectory
                                                    .appendingPathComponent("Kept RAF", isDirectory: true),
                                                copiesOpenDay: true)

    /// Documents/RAF, the phone's "Also keep RAF files" folder.
    public static var documentsRAFFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RAF", isDirectory: true)
    }
}
