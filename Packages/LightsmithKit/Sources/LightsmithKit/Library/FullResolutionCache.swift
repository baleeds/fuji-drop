import CoreGraphics
import Foundation

/// RAFs (or merged DNGs) rendered at full resolution, as the editor opens them (`RAWRenderer`:
/// Standard stock, DR200/DR400 brightened by their DR stops), for compare at 100 % and reused
/// when keeping. Each counted at its size (about 64 MB for the X-T1's 16 MP, 96 MB for a 24 MP
/// Nikon), so the cache is bounded by bytes, whatever the camera;
/// two callers asking for the same file share one render. Not an `ImagePipeline`: keeping
/// looks a render up synchronously (`cached`), which the pipeline's actor can't offer.
public final class FullResolutionCache: @unchecked Sendable {
    public static let shared = FullResolutionCache()

    private let cache = NSCache<NSString, CGImage>()
    private let lock = NSLock()
    private var running: [NSString: Render] = [:]

    /// A render under way and how many callers still wait for it. When the last one is
    /// cancelled (compare moved on, `waiters` 0) a render not yet started is dropped, so the
    /// frame on screen doesn't queue behind frames passed over.
    private final class Render: @unchecked Sendable {
        var task: Task<CGImage?, Never>!
        var waiters = 1
        var dropped: Bool { waiters == 0 }
    }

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
    /// under way. Nil if it can't be decoded, or if the caller is cancelled.
    public func load(raw: URL) async -> CGImage? {
        let key = Self.key(raw)
        if let hit = cache.object(forKey: key) { return hit }
        guard !Task.isCancelled else { return nil }
        let render: Render = lock.withLock {
            if let render = running[key], !render.dropped { render.waiters += 1; return render }
            let render = Render()
            render.task = Task { [lock] in
                await Background.raw {
                    guard !lock.withLock({ render.dropped }) else { return nil }
                    return try? RAWRenderer.renderImage(from: raw)
                }
            }
            running[key] = render
            return render
        }
        let image = await withTaskCancellationHandler {
            await render.task.value
        } onCancel: {
            lock.withLock {
                render.waiters -= 1
            }
        }
        lock.withLock {
            if let image { cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
            // Only this render's entry: a newer render of the same file may have replaced it.
            if running[key] === render { running[key] = nil }
        }
        return Task.isCancelled ? nil : image
    }

    /// Empties the cache (the session ended: its RAFs are gone too).
    public func removeAll() {
        cache.removeAllObjects()
    }

    /// Keyed by the cache folder too (`DSCF1234-<size>/DSCF1234.RAF`): the file name alone is
    /// shared by a different photo with the same number on another card or camera.
    private static func key(_ raw: URL) -> NSString {
        "\(raw.deletingLastPathComponent().lastPathComponent)/\(raw.lastPathComponent)@full" as NSString
    }
}
