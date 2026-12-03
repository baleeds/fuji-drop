import FujiDropKit
import SwiftUI
import UIKit

/// Decodes cached 1920 px previews at the size they're shown (through `ImagePipeline`, shared
/// with the Library's previews), downloaded RAFs at full resolution (~64 MB each, for compare;
/// `FullResolutionCache`, shared with the Mac), and face close-ups in a cache of their own.
final class PreviewImageLoader: @unchecked Sendable {
    static let shared = PreviewImageLoader()

    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.totalCostLimit = 300_000_000 // bytes of decoded bitmaps
    }

    /// Round requested sizes up to a few buckets so scrolling reuses decoded images.
    static func bucket(_ pixels: Int) -> Int {
        [480, 800, 1200, 1920].first { $0 >= pixels } ?? 1920
    }

    /// `priority`: `.nearby` for a pager's neighbours, dropped if they scroll away first.
    func load(url: URL, maxPixelSize: Int, priority: ImagePipeline.Priority = .visible) async -> UIImage? {
        // The full path: merged frames share names across merges (`DSCF2729-merged.JPG`).
        await ImagePipeline.shared.file(url, key: "preview:\(url.path)", pixels: maxPixelSize, priority: priority)
            .map { UIImage(cgImage: $0) }
    }

    private static func previewKey(_ url: URL, _ pixels: Int) -> String { "preview:\(url.path)@\(pixels)" }

    /// Square close-ups of faces (`rects`: normalized, top-left origin; nil entries give nil)
    /// from one frame's 1920 px preview, with room for hair and chin. The preview is decoded
    /// once for all its faces and not kept: each close-up is redrawn small and cached alone.
    func faceCrops(url: URL, rects: [CGRect?], pixels: Int) async -> [UIImage?] {
        let keys = rects.map { $0.map { String(format: "%@@face %.4f %.4f %.4f %d", url.path, $0.minX, $0.minY, $0.width, pixels) as NSString } }
        var crops = keys.map { $0.flatMap { cache.object(forKey: $0) } }
        let missing = rects.indices.filter { rects[$0] != nil && crops[$0] == nil }
        guard !missing.isEmpty else { return crops }
        let wanted = missing.compactMap { rects[$0] }
        let decoded = await ImagePipeline.shared.cached(Self.previewKey(url, 1920))
        let made = await Background.decode { () -> [UIImage?] in
            guard let preview = decoded ?? ImageLoading.thumbnail(at: url, maxPixelSize: 1920) else {
                return wanted.map { _ in nil }
            }
            return wanted.map { Self.crop(preview, to: $0, pixels: pixels) }
        }
        for (i, image) in zip(missing, made) {
            crops[i] = image
            if let image, let key = keys[i] {
                cache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * 4))
            }
        }
        return crops
    }

    private static func crop(_ image: CGImage, to rect: CGRect, pixels: Int) -> UIImage? {
        let crop = FaceBox(rect: rect).cropRect(width: image.width, height: image.height)
        guard !crop.isEmpty, let cut = image.cropping(to: crop) else { return nil }
        let scale = min(CGFloat(pixels), max(crop.width, crop.height)) / max(crop.width, crop.height)
        let size = CGSize(width: crop.width * scale, height: crop.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard // 8 bits a channel, as the cache's cost assumes
        return UIGraphicsImageRenderer(size: size, format: format)
            .image { _ in UIImage(cgImage: cut).draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// A RAF already decoded at full resolution, without waiting (`FullResolutionCache`, shared
    /// with the Mac).
    func cachedFullResolution(raw: URL) -> UIImage? {
        FullResolutionCache.shared.cached(raw: raw).map { UIImage(cgImage: $0) }
    }

    /// Renders a downloaded RAF at full resolution (about 1.5 s) as the editor opens it
    /// (`RAWRenderer`: Standard stock, DR200/DR400 brightened by their DR stops).
    func loadFullResolution(raw: URL) async -> UIImage? {
        await FullResolutionCache.shared.load(raw: raw).map { UIImage(cgImage: $0) }
    }
}

extension Color {
    /// Behind a photo tile until its image arrives.
    static let tilePlaceholder = Color(white: 0.12)
}

extension View {
    /// Dims a merged frame whose files were cleared, while it waits for Merge again.
    func dimmedIfMergeMissing(_ shot: CullingModel.Shot?) -> some View {
        opacity(shot?.mergeMissing == true ? 0.4 : 1)
    }
}
