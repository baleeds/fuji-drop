import CoreGraphics
import Foundation

/// Decodes and caches the images the photo viewers page through (shared by the iPhone and,
/// later, the Mac app). Built for quick paging:
/// - **One decode per key:** a second request for an image already decoding waits for it.
/// - **The photo on screen first:** `.visible` requests run before `.nearby` ones (the
///   neighbours fetched ahead), a few at a time.
/// - **Neighbours that scroll away are dropped** before they decode (`cancel(keys:)`).
/// - **A cache bounded by bytes**, dropping the least recently used, and readable without
///   waiting (`cached`, `cachedFile`): a view shows a picture already decoded in its first
///   frame, rather than blank for one while it asks the actor.
///
/// Keys should say everything that changes the pixels: source, version and size.
public actor ImagePipeline {
    public enum Priority: Int, Comparable, Sendable {
        case nearby = 0, visible = 1
        public static func < (a: Priority, b: Priority) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Request: Sendable {
        public let key: String
        public let priority: Priority
        public let decode: @Sendable () -> CGImage?

        public init(key: String, priority: Priority, decode: @escaping @Sendable () -> CGImage?) {
            self.key = key
            self.priority = priority
            self.decode = decode
        }
    }

    public typealias Runner = @Sendable (@escaping @Sendable () -> CGImage?) async -> CGImage?

    /// For the iPhone's viewers: about 60 screen-size photos.
    public static let shared = ImagePipeline(costLimit: 400_000_000, concurrency: 2)

    private let concurrency: Int
    private let run: Runner
    private nonisolated let cache: Cache
    /// Orders queued requests, oldest first within a priority.
    private var clock = 0

    private final class Job {
        let decode: @Sendable () -> CGImage?
        var priority: Priority
        var waiters: [CheckedContinuation<CGImage?, Never>] = []
        let order: Int
        init(decode: @escaping @Sendable () -> CGImage?, priority: Priority, order: Int) {
            self.decode = decode
            self.priority = priority
            self.order = order
        }
    }
    private var queued: [String: Job] = [:]
    private var running: [String: Job] = [:]
    private var queueWatchers: [(Int, CheckedContinuation<Void, Never>)] = []

    /// `run` does the decode off the actor (default: `Background.decode`).
    public init(costLimit: Int, concurrency: Int, run: Runner? = nil) {
        self.cache = Cache(costLimit: costLimit)
        self.concurrency = concurrency
        self.run = run ?? { work in await Background.decode(work) }
    }

    /// The image for `request`: from the cache, the decode already under way, or a new one.
    /// Nil if it can't be decoded, or a `.nearby` request was cancelled before it started
    /// (`cancel(keys:)`, or the calling task cancelled).
    public func image(for request: Request) async -> CGImage? {
        let key = request.key
        return await withTaskCancellationHandler {
            await start(request)
        } onCancel: {
            Task { await self.cancel(keys: [key]) }
        }
    }

    private func start(_ request: Request) async -> CGImage? {
        if let hit = cache.image(request.key) { return hit }
        if let job = running[request.key] {
            return await withCheckedContinuation { job.waiters.append($0) }
        }
        if let job = queued[request.key] {
            job.priority = max(job.priority, request.priority)
            return await withCheckedContinuation { job.waiters.append($0) }
        }
        clock += 1
        let job = Job(decode: request.decode, priority: request.priority, order: clock)
        queued[request.key] = job
        return await withCheckedContinuation { continuation in
            job.waiters.append(continuation)
            notifyQueueWatchers()
            pump()
        }
    }

    /// An image file (a preview, a JPEG) decoded at `pixels` on its long side, upright. `key`
    /// names the file and its version (the size is added here).
    public func file(_ url: URL, key: String, pixels: Int, priority: Priority = .visible) async -> CGImage? {
        await image(for: Request(key: Self.fileKey(key, pixels), priority: priority) {
            ImageLoading.thumbnail(at: url, maxPixelSize: pixels)
        })
    }

    /// A cached image, marked as just used. Doesn't wait for the actor.
    public nonisolated func cached(_ key: String) -> CGImage? {
        cache.image(key)
    }

    /// `file`'s image if it's already decoded, without waiting.
    public nonisolated func cachedFile(key: String, pixels: Int) -> CGImage? {
        cache.image(Self.fileKey(key, pixels))
    }

    private static func fileKey(_ key: String, _ pixels: Int) -> String { "\(key)@\(pixels)" }

    /// Drops queued `.nearby` requests for these keys (their callers get nil). Decodes already
    /// running finish and are cached.
    public func cancel(keys: some Sequence<String>) {
        for key in keys {
            guard let job = queued[key], job.priority == .nearby else { continue }
            queued[key] = nil
            job.waiters.forEach { $0.resume(returning: nil) }
        }
    }

    public func removeAll() {
        cache.removeAll()
    }

    /// Tests: returns once `count` requests are waiting to start.
    func waitForQueued(_ count: Int) async {
        if queued.count >= count { return }
        await withCheckedContinuation { queueWatchers.append((count, $0)) }
    }

    // MARK: Work

    private func pump() {
        while running.count < concurrency, let (key, job) = next() {
            queued[key] = nil
            running[key] = job
            let run = self.run
            Task {
                let image = await run(job.decode)
                self.finish(key, image)
            }
        }
    }

    /// The highest priority queued request, oldest first within a priority.
    private func next() -> (String, Job)? {
        queued.max { a, b in
            a.value.priority != b.value.priority ? a.value.priority < b.value.priority : a.value.order > b.value.order
        }.map { ($0.key, $0.value) }
    }

    private func finish(_ key: String, _ image: CGImage?) {
        guard let job = running.removeValue(forKey: key) else { return }
        if let image { cache.store(image, for: key) }
        job.waiters.forEach { $0.resume(returning: image) }
        pump()
    }

    /// The decoded images, least recently used dropped first, behind a lock so they can be
    /// read from any thread.
    private final class Cache: @unchecked Sendable {
        private struct Entry {
            let image: CGImage
            let cost: Int
            var used: Int
        }
        private let lock = NSLock()
        private let costLimit: Int
        private var entries: [String: Entry] = [:]
        private var totalCost = 0
        private var clock = 0

        init(costLimit: Int) { self.costLimit = costLimit }

        func image(_ key: String) -> CGImage? {
            lock.withLock {
                guard var entry = entries[key] else { return nil }
                clock += 1
                entry.used = clock
                entries[key] = entry
                return entry.image
            }
        }

        func store(_ image: CGImage, for key: String) {
            let cost = image.width * image.height * 4
            guard cost <= costLimit else { return }
            lock.withLock {
                clock += 1
                if let old = entries[key] { totalCost -= old.cost }
                entries[key] = Entry(image: image, cost: cost, used: clock)
                totalCost += cost
                while totalCost > costLimit, let oldest = entries.min(by: { $0.value.used < $1.value.used }) {
                    entries[oldest.key] = nil
                    totalCost -= oldest.value.cost
                }
            }
        }

        func removeAll() {
            lock.withLock { entries = [:]; totalCost = 0 }
        }
    }

    private func notifyQueueWatchers() {
        let ready = queueWatchers.filter { queued.count >= $0.0 }
        queueWatchers.removeAll { queued.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
}
