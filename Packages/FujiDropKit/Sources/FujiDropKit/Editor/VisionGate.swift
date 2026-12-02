import Dispatch
import Vision

/// The editor's Vision requests go through here, at most two at a time.
///
/// A Vision request blocks its thread while its work runs on Vision's own queues, which need
/// threads of their own. With many requests at once (Masks, Auto and the background reading
/// side by side; or the tests reading every sample at once) the blocked requests can hold
/// every thread Dispatch will give, and the work they wait for never runs: a deadlock.
enum VisionGate {
    private static let slots = DispatchSemaphore(value: 2)

    static func perform(_ requests: [VNRequest], on handler: VNImageRequestHandler) throws {
        slots.wait()
        defer { slots.signal() }
        try handler.perform(requests)
    }
}
