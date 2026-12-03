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
    /// How long downloaded RAFs stay. Nil (the phone): cleared at launch and when a session
    /// ends. Set (the Mac): they outlive a launch, so a half-culled day picks up where it was,
    /// and go when the card is ejected (`endSession`) or once they're this old.
    public var rawCacheMaxAge: TimeInterval?
    /// Copy the open day's RAFs ahead of culling (`startDayCopy`), as the Mac does.
    public var copiesOpenDay: Bool

    public init(thumbnailPixels: Int = 360,
                featurePrintPixels: Int = 512,
                scorePixels: Int = 1920,
                rawCacheKeep: Int = RawCache.defaultKeep,
                visionRequestsAtOnce: Int = 2,
                daySamples: Int = 3,
                keptRAFFolder: URL = ImportConfiguration.documentsRAFFolder,
                rawCacheMaxAge: TimeInterval? = nil,
                copiesOpenDay: Bool = false) {
        self.thumbnailPixels = thumbnailPixels
        self.featurePrintPixels = featurePrintPixels
        self.scorePixels = scorePixels
        self.rawCacheKeep = rawCacheKeep
        self.visionRequestsAtOnce = visionRequestsAtOnce
        self.daySamples = daySamples
        self.keptRAFFolder = keptRAFFolder
        self.rawCacheMaxAge = rawCacheMaxAge
        self.copiesOpenDay = copiesOpenDay
    }

    /// The phone's limits, as they've always been.
    public static let iPhone = ImportConfiguration()

    /// The Mac's (docs/DESKTOP-PLAN.md › Import and culling): bigger thumbnails, twice the
    /// Vision requests, and the open day's RAFs copied ahead and kept for a week (no count
    /// limit: a 212-frame day is about 7 GB).
    public static let mac = ImportConfiguration(thumbnailPixels: 512,
                                                rawCacheKeep: .max,
                                                visionRequestsAtOnce: 4,
                                                daySamples: 4,
                                                keptRAFFolder: URL.applicationSupportDirectory
                                                    .appendingPathComponent("Kept RAF", isDirectory: true),
                                                rawCacheMaxAge: 7 * 24 * 3600,
                                                copiesOpenDay: true)

    /// Documents/RAF, the phone's "Also keep RAF files" folder.
    public static var documentsRAFFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RAF", isDirectory: true)
    }
}
