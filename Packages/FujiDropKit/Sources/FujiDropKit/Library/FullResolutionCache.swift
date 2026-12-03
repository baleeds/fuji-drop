import CoreGraphics
import Foundation

/// RAFs (or merged DNGs) rendered at full resolution, as the editor opens them (`RAWRenderer`:
/// Standard stock, DR200/DR400 brightened by their DR stops), for compare at 100 % and reused
/// when keeping. About 64 MB each for the X-T1's 16 MP, so the cache is bounded by bytes;
/// two callers asking for the same file share one render. Not an `ImagePipeline`: keeping
/// looks a render up synchronously (`cached`), which the pipeline's actor can't offer.
public final class FullResolutionCache: @unchecked Sendable {
    public static let shared = FullResolutionCache()

    private let cache = NSCache<NSString, CGImage>()
    private let lock = NSLock()
    private var running: [NSString: Task<CGImage?, Never>] = [:]

    /// Bytes of decoded bitmaps to keep (`ImportConfiguration.fullResolutionCacheBytes`, set by
    /// the culling model): the phone's 300 MB holds about four, the Mac's 1 GB about fifteen.
    public var costLimit: Int {
        get { cache.totalCostLimit }
        set { cache.totalCostLimit = newValue }
    }

    public init(costLimit: Int = 300_000_000) {
        cache.totalCostLimit = costLimit
    }

    /// The render of `raw` if it's already made, without waiting.
    public func cached(raw: URL) -> CGImage? {
        cache.object(forKey: Self.key(raw))
    }

    /// Renders `raw` at full resolution (about 1.5 s), or returns the render already made or
    /// under way. Nil if it can't be decoded.
    public func load(raw: URL) async -> CGImage? {
        let key = Self.key(raw)
        if let hit = cache.object(forKey: key) { return hit }
        let task: Task<CGImage?, Never> = lock.withLock {
            if let running = running[key] { return running }
            let task = Task { await Background.raw { try? RAWRenderer.renderImage(from: raw) } }
            running[key] = task
            return task
        }
        let image = await task.value
        lock.withLock {
            if let image { cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
            running[key] = nil
        }
        return image
    }

    /// Keyed by the cache folder too (`DSCF1234-<size>/DSCF1234.RAF`): the file name alone is
    /// shared by a different photo with the same number on another card or camera.
    private static func key(_ raw: URL) -> NSString {
        "\(raw.deletingLastPathComponent().lastPathComponent)/\(raw.lastPathComponent)@full" as NSString
    }
}
