import Foundation
import Vision

/// The editor's Vision requests go through here, at most `limit` at a time (two on the phone).
///
/// A Vision request blocks its thread while its work runs on Vision's own queues, which need
/// threads of their own. With many requests at once (Masks, Auto and the background reading
/// side by side; or the tests reading every sample at once) the blocked requests can hold
/// every thread Dispatch will give, and the work they wait for never runs: a deadlock.
public enum VisionGate {
    private static let condition = NSCondition()
    nonisolated(unsafe) private static var running = 0
    nonisolated(unsafe) private static var width = 2

    /// How many requests may run at once. Each app sets it once at launch
    /// (`ImportConfiguration.visionRequestsAtOnce`); a Mac has threads to spare for more.
    public static var limit: Int {
        get {
            condition.lock()
            defer { condition.unlock() }
            return width
        }
        set {
            condition.lock()
            width = max(1, newValue)
            condition.broadcast()
            condition.unlock()
        }
    }

    static func perform(_ requests: [VNRequest], on handler: VNImageRequestHandler) throws {
        // Background measuring waits for the editor's renders (`EnginePriority`).
        EnginePriority.yield()
        condition.lock()
        while running >= width { condition.wait() }
        running += 1
        condition.unlock()
        defer {
            condition.lock()
            running -= 1
            condition.signal()
            condition.unlock()
        }
        try handler.perform(requests)
    }
}
