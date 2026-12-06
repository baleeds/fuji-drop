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

    /// Vision's semantic segmentations (`VNGeneratePersonSegmentationRequest`) one at a time:
    /// two loading their model at once crash inside Vision, in
    /// `+[VNGenerateSemanticSegmentationCompoundRequest detectorTypeForSemanticSegmentationRequest]`
    /// (EXC_BAD_ACCESS in `objc_release`; the Auto-sheet tests, Dec 4 twice and Dec 6, each time
    /// with two `PeopleMask.segment` passes in flight).
    private static let segmentation = NSLock()

    static func perform(_ requests: [VNRequest], on handler: VNImageRequestHandler) throws {
        guard requests.contains(where: { $0 is VNGeneratePersonSegmentationRequest }) else { return try gated(requests, on: handler) }
        segmentation.lock()
        defer { segmentation.unlock() }
        try gated(requests, on: handler)
    }

    private static func gated(_ requests: [VNRequest], on handler: VNImageRequestHandler) throws {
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
