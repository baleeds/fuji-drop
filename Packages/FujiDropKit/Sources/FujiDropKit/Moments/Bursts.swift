import Foundation

/// Finds the burst around a frame: neighbours of one scene, shot within seconds of each other
/// at the same exposure, that `BurstStacker` can average to lower the noise.
///
/// The opposite of `BracketFinder`: a bracket changes exposure on purpose, a burst keeps it.
/// Auto ISO and shutter may drift a little mid-burst; the stacker measures and corrects that,
/// and drops a frame that drifted too far.
public struct BurstFinder: Equatable, Sendable {
    /// Consecutive frames at most this far apart (the grouping's burst gap).
    public var maxGap: TimeInterval = MomentGrouper().burstGap
    /// Captured exposure within this many stops of the target frame's.
    public var maxStops: Double = 0.4
    /// Exposure compensation within this of the target's (a different value means a bracket).
    public var maxBiasDifference: Double = 0.3
    /// Consecutive frames must look like one scene (feature-print distance, the grouping's
    /// split distance), when known.
    public var maxDistance: Float = MomentGrouper().splitDistance
    /// The most frames returned, the target included: the nearest ones in time.
    public var maxFrames = StackPipeline.maxFrames

    public init() {}

    /// - Parameters:
    ///   - target: index in `items` of the frame being edited.
    ///   - items: frames in time order.
    /// - Returns: indices into `items` in time order, `target` included, or nil if no other
    ///   frame qualifies.
    public func frames<T>(
        around target: Int,
        in items: [T],
        date: (T) -> Date?,
        exposure: (T) -> Exposure?,
        distance: ((T, T) -> Float?)? = nil
    ) -> [Int]? {
        guard items.indices.contains(target), let e = exposure(items[target]), let when = date(items[target]) else { return nil }
        func matches(_ i: Int) -> Bool {
            guard let o = exposure(items[i]) else { return false }
            return abs(o.ev - e.ev) <= maxStops && abs(o.bias - e.bias) <= maxBiasDifference
        }
        func joined(_ a: Int, _ b: Int) -> Bool {
            guard let da = date(items[a]), let db = date(items[b]), abs(db.timeIntervalSince(da)) <= maxGap else { return false }
            return distance?(items[a], items[b]).map { $0 <= maxDistance } ?? true
        }
        var lo = target, hi = target
        while lo > 0, joined(lo - 1, lo), matches(lo - 1) { lo -= 1 }
        while hi < items.count - 1, joined(hi, hi + 1), matches(hi + 1) { hi += 1 }
        guard hi > lo else { return nil }

        // The nearest frames in time, the target first.
        let chosen = (lo...hi).sorted { a, b in
            let da = abs(date(items[a])!.timeIntervalSince(when)), db = abs(date(items[b])!.timeIntervalSince(when))
            return da == db ? abs(a - target) < abs(b - target) : da < db
        }
        return Array(chosen.prefix(max(2, maxFrames))).sorted()
    }
}
