import CoreGraphics
import Foundation

/// A library's two sizes of preview. Every variant has a small one here, for grids and tiles,
/// and the store holds a small copy of each photo's shared preview, so a device can show the
/// whole library cheaply. The full one (~1920 px, `LibraryKeeping.previewPixels`), for the
/// gallery, viewer and export, is kept for every variant (`fullBytes` nil: the Mac) or only
/// for those looked at lately, fetched when asked for and the least recently used going past
/// `fullBytes` (the phone).
public struct PreviewTiers: Sendable {
    /// The small preview's long side: a phone grid tile (about 130 pt, 3×) filled by a 3:2
    /// picture. The same on every device: the store's small copies are shared.
    public static let smallPixels = 640
    /// The most the full previews may take together; nil: every one is kept.
    public var fullBytes: Int64?

    public init(fullBytes: Int64? = nil) {
        self.fullBytes = fullBytes
    }

    /// Full previews only for photos looked at lately, under 100 MB: the phone's.
    public static let capped = PreviewTiers(fullBytes: 100 << 20)

    /// The small preview of a full one's file data.
    public static func small(from data: Data) -> Data? { LibraryKeeping.previewHEIC(from: data, pixels: smallPixels) }

    /// The small preview of a full one's file.
    public static func small(of url: URL) -> Data? { LibraryKeeping.previewHEIC(from: url, pixels: smallPixels) }
}

extension LightsmithLibrary {
    /// The `ImagePipeline` key of a variant's preview as of `version` (the listing's
    /// `VariantEntry.previewVersion`): the small one, or the full one.
    public nonisolated static func pictureKey(_ version: String, full: Bool) -> String {
        full ? "libraryFull:\(version)" : "library:\(version)"
    }

    /// A variant's preview decoded at about `pixels` on its long side, for a viewer: the small
    /// one at once, then, for a picture bigger than it, the full one (fetched from the store
    /// first where it isn't here). `deliver` runs once or twice; nothing while the preview
    /// isn't here yet. `version`: the listing's `VariantEntry.previewVersion`.
    /// A tile that never needs more than the small one decodes `previewURL(for:)` itself.
    public nonisolated func picture(of ref: VariantRef, version: String, pixels: Int,
                                    priority: ImagePipeline.Priority = .visible,
                                    deliver: @escaping @MainActor (CGImage) -> Void) async {
        let pipeline = ImagePipeline.shared
        // Already decoded at this size: only that.
        if pixels > PreviewTiers.smallPixels, let full = pipeline.cachedFile(key: Self.pictureKey(version, full: true), pixels: pixels) {
            return await deliver(full)
        }
        if let small = await pipeline.file(previewURL(for: ref), key: Self.pictureKey(version, full: false),
                                           pixels: min(pixels, PreviewTiers.smallPixels), priority: priority) {
            await deliver(small)
        }
        guard pixels > PreviewTiers.smallPixels, let url = await fullPreview(for: ref), !Task.isCancelled,
              let full = await pipeline.file(url, key: Self.pictureKey(version, full: true), pixels: pixels, priority: priority)
        else { return }
        await deliver(full)
    }

    /// `picture(of:…)`'s sharpest image already decoded, without waiting: what a view shows in
    /// its first frame.
    public nonisolated static func cachedPicture(version: String, pixels: Int) -> CGImage? {
        let pipeline = ImagePipeline.shared
        if pixels > PreviewTiers.smallPixels, let full = pipeline.cachedFile(key: pictureKey(version, full: true), pixels: pixels) {
            return full
        }
        return pipeline.cachedFile(key: pictureKey(version, full: false), pixels: min(pixels, PreviewTiers.smallPixels))
    }
}
