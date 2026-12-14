import Foundation

/// Interactive renders before background measuring.
///
/// The editor's renders (`RenderLoop`, `PhotoEngine.renderDetail`) mark themselves as
/// interactive while they run. Background measuring (`PhotoReading.prime(_:yielding:)`, a day's
/// photos read ahead) gives way between pieces, and before each Vision request
/// (`VisionGate`), until no interactive render has run for `quiet`. A drag's renders come back
/// to back with gaps of a few milliseconds, so the background waits out the whole drag rather
/// than slipping in between frames. It never waits longer than `longestWait` at a time, so a
/// render that never ends can't starve it.
public enum EnginePriority {
    /// How long after the last interactive render the background may carry on.
    public static let quiet: TimeInterval = 0.15
    /// The longest one wait lasts.
    public static let longestWait: TimeInterval = 5

    private static let condition = NSCondition()
    nonisolated(unsafe) private static var inFlight = 0
    nonisolated(unsafe) private static var lastEnded = Date.distantPast

    /// Whether an interactive render is running, or ran within `quiet`.
    public static var interactiveInFlight: Bool {
        condition.lock()
        defer { condition.unlock() }
        return inFlight > 0 || Date().timeIntervalSince(lastEnded) < quiet
    }

    /// Runs `work` marked as interactive.
    public static func interactive<T>(_ work: () throws -> T) rethrows -> T {
        condition.lock()
        inFlight += 1
        condition.unlock()
        defer {
            condition.lock()
            inFlight -= 1
            lastEnded = Date()
            condition.broadcast()
            condition.unlock()
        }
        return try work()
    }

    /// Waits (blocking) until no interactive render is running or ran within `quiet`, for at
    /// most `longestWait`. Returns at once on a thread not marked as background
    /// (`background(_:)`) unless `always`.
    public static func yield(always: Bool = false) {
        guard always || isBackground else { return }
        let deadline = Date().addingTimeInterval(longestWait)
        condition.lock()
        defer { condition.unlock() }
        while Date() < deadline {
            if inFlight > 0 {
                _ = condition.wait(until: deadline)
                continue
            }
            let idle = Date().timeIntervalSince(lastEnded)
            guard idle < quiet else { return }
            _ = condition.wait(until: min(deadline, Date().addingTimeInterval(quiet - idle)))
        }
    }

    /// Runs `work` with this thread marked as background: `yield()` inside it waits for
    /// interactive renders.
    public static func background<T>(_ work: () throws -> T) rethrows -> T {
        let key = Self.threadKey
        let dictionary = Thread.current.threadDictionary
        let was = dictionary[key]
        dictionary[key] = true
        defer { dictionary[key] = was }
        return try work()
    }

    /// Whether this thread runs background work (`background(_:)`).
    public static var isBackground: Bool { Thread.current.threadDictionary[threadKey] as? Bool == true }

    private static let threadKey = "LightsmithKit.EnginePriority.background"
}
