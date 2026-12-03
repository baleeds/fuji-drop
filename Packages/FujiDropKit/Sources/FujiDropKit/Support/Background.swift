import Foundation

/// Runs blocking work (ImageIO decodes, Vision requests) on dedicated GCD queues rather than
/// Swift's cooperative thread pool. That pool has only a few threads; filling it with
/// synchronous work stalls every other task in the app. Shared by both apps and the import
/// model in this package, so all of it queues in one place.
public enum Background {
    private static let decodeQueue = DispatchQueue(
        label: "FujiDrop.decode", qos: .userInitiated, attributes: .concurrent)
    /// Vision runs one request at a time.
    private static let visionQueue = DispatchQueue(label: "FujiDrop.vision", qos: .utility)
    /// Best-shot scoring: lowest priority, so it never holds up feature prints (grouping).
    private static let scoreQueue = DispatchQueue(label: "FujiDrop.score", qos: .background)
    /// Full-resolution RAW decodes: one at a time (each needs a few hundred MB while it runs).
    private static let rawQueue = DispatchQueue(label: "FujiDrop.raw", qos: .userInitiated)

    public static func decode<T>(_ work: @escaping @Sendable () -> T) async -> T { await run(on: decodeQueue, work) }
    public static func vision<T>(_ work: @escaping @Sendable () -> T) async -> T { await run(on: visionQueue, work) }
    /// `urgent`: a frame of the moment on screen, raised to user-initiated priority.
    public static func score<T>(urgent: Bool = false, _ work: @escaping @Sendable () -> T) async -> T {
        guard urgent else { return await run(on: scoreQueue, work) }
        return await withCheckedContinuation { cont in
            scoreQueue.async(qos: .userInitiated, flags: .enforceQoS) { cont.resume(returning: work()) }
        }
    }
    public static func raw<T>(_ work: @escaping @Sendable () -> T) async -> T { await run(on: rawQueue, work) }
    /// Measuring ahead of need (`PhotoReading.prime`): below anything on screen.
    private static let primeQueue = DispatchQueue(label: "FujiDrop.prime", qos: .utility)
    public static func prime<T>(_ work: @escaping @Sendable () -> T) async -> T { await run(on: primeQueue, work) }

    private static func run<T>(on queue: DispatchQueue, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: work()) }
        }
    }
}

extension FileManager {
    /// Hard-links `source` to `destination` (instant, no extra space), or copies it if linking
    /// isn't possible (another volume).
    public func linkOrCopy(_ source: URL, to destination: URL) throws {
        do {
            try linkItem(at: source, to: destination)
        } catch {
            try copyItem(at: source, to: destination)
        }
    }
}
