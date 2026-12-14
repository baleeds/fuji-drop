import Foundation
import OSLog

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
    /// How long downloaded RAWs stay (compare, saves, merges; about 33 MB each on the X-T1, 25–30
    /// MB on the D7200).
    public var rawCache: RawCache.Policy
    /// Bytes of full-resolution renders kept (`FullResolutionCache`, each counted at its size:
    /// ~64 MB for the X-T1's 16 MP, ~96 MB for a 24 MP Nikon): compare's,
    /// reused when keeping. Process-wide, like `visionRequestsAtOnce`.
    public var fullResolutionCacheBytes: Int
    /// Vision requests allowed at once across the app (`VisionGate`). Process-wide: the model
    /// applies it when it's created.
    public var visionRequestsAtOnce: Int
    /// Spread-out photos read first for each day's collage in the days list.
    public var daySamples: Int
    /// Where "Also keep RAW files" puts originals. On the phone, Documents/RAW, which the
    /// Files app shows.
    public var keptRAWFolder: URL
    /// Copy the open day's RAWs ahead of culling (`startDayCopy`), as the Mac does.
    public var copiesOpenDay: Bool
    /// Bytes of embedded previews kept on disk, all cameras (about 0.8 MB each).
    public var previewCacheBytes: Int64
    /// A camera plugged in replaces RAWs opened from files. On the iPhone, the camera takes over
    /// from photos picked in Files. Not on the Mac: a card in a card reader shows up both as
    /// a folder and as a camera device, and the device's catalog arriving mid-cull dropped the day.
    public var cameraReplacesFiles: Bool

    public init(thumbnailPixels: Int = 360,
                featurePrintPixels: Int = 512,
                scorePixels: Int = 1920,
                rawCache: RawCache.Policy = .recent(keep: RawCache.defaultKeep),
                fullResolutionCacheBytes: Int = 300_000_000,
                visionRequestsAtOnce: Int = 2,
                daySamples: Int = 3,
                keptRAWFolder: URL = ImportConfiguration.documentsRAWFolder,
                copiesOpenDay: Bool = false,
                previewCacheBytes: Int64 = PreviewCache.defaultMaxBytes,
                cameraReplacesFiles: Bool = true) {
        self.thumbnailPixels = thumbnailPixels
        self.featurePrintPixels = featurePrintPixels
        self.scorePixels = scorePixels
        self.rawCache = rawCache
        self.fullResolutionCacheBytes = fullResolutionCacheBytes
        self.visionRequestsAtOnce = visionRequestsAtOnce
        self.daySamples = daySamples
        self.keptRAWFolder = keptRAWFolder
        self.copiesOpenDay = copiesOpenDay
        self.previewCacheBytes = previewCacheBytes
        self.cameraReplacesFiles = cameraReplacesFiles
    }

    /// The phone's limits, as they've always been.
    public static let iPhone = ImportConfiguration()

    /// The Mac's (docs/DESKTOP-PLAN.md › Import and culling): bigger thumbnails, twice the
    /// Vision requests, the open day's RAWs copied ahead and kept for a week (no count limit:
    /// a 212-frame day is about 7 GB), about fifteen full-resolution renders, previews of a
    /// few whole cards (4 GB), and a card opened as a folder stays open when its device appears.
    public static let mac = ImportConfiguration(thumbnailPixels: 512,
                                                rawCache: .retained(maxAge: 7 * 24 * 3600),
                                                fullResolutionCacheBytes: 1_000_000_000,
                                                visionRequestsAtOnce: 4,
                                                daySamples: 4,
                                                keptRAWFolder: URL.applicationSupportDirectory
                                                    .appendingPathComponent("Kept RAW", isDirectory: true),
                                                copiesOpenDay: true,
                                                previewCacheBytes: 4_000_000_000,
                                                cameraReplacesFiles: false)

    /// Documents/RAW, the phone's "Also keep RAW files" folder.
    public static var documentsRAWFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RAW", isDirectory: true)
    }

    /// Moves the kept originals from the folder's name before Nikon (Dec 2026: "RAF" on the
    /// phone, "Kept RAF" on the Mac, beside the new one) to `keptRAWFolder`, once (at launch).
    /// A file whose name is taken is named as `keptName` names it, or dropped if the new folder
    /// already holds it; the old folder goes when emptied. Returns what couldn't move, which is
    /// logged.
    @discardableResult
    public func moveOldKeptFolder(named oldName: String) -> [String] {
        let old = keptRAWFolder.deletingLastPathComponent().appendingPathComponent(oldName, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: old.path) else { return [] }
        var failed: [String] = []
        defer { if !failed.isEmpty { Self.log.error("Kept RAW folder: couldn't move \(failed.joined(separator: "; "), privacy: .public)") } }
        if !fm.fileExists(atPath: keptRAWFolder.path) {
            do { try fm.moveItem(at: old, to: keptRAWFolder) } catch { failed.append(error.localizedDescription) }
            return failed
        }
        for name in (try? fm.contentsOfDirectory(atPath: old.path)) ?? [] {
            let source = old.appendingPathComponent(name)
            let size = (try? fm.attributesOfItem(atPath: source.path))?[.size] as? Int64 ?? -1
            do {
                if let target = Self.keptName(for: name, size: size, in: keptRAWFolder) {
                    try fm.moveItem(at: source, to: target)
                } else {
                    try fm.removeItem(at: source)
                }
            } catch { failed.append("\(name): \(error.localizedDescription)") }
        }
        if ((try? fm.contentsOfDirectory(atPath: old.path)) ?? []).isEmpty { try? fm.removeItem(at: old) }
        return failed
    }

    /// Where a RAW named `name` of `size` bytes goes in `folder`: under its own name, or, when
    /// another card's file has that name, with its size appended ("DSCF0002-51234567.RAF");
    /// nil when the folder already holds it (same name and size).
    static func keptName(for name: String, size: Int64, in folder: URL) -> URL? {
        let fm = FileManager.default
        let target = folder.appendingPathComponent(name)
        guard let existing = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? Int64 else { return target }
        if existing == size { return nil }
        let sized = folder.appendingPathComponent("\((name as NSString).deletingPathExtension)-\(size).\((name as NSString).pathExtension)")
        return fm.fileExists(atPath: sized.path) ? nil : sized
    }

    private static let log = Logger(subsystem: "LightsmithKit", category: "ImportConfiguration")
}
