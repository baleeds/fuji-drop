import Foundation

/// Finds bursts: runs of frames of one scene, shot within seconds of each other at the same
/// exposure, that the merge (`FrameMerger`) can average to lower the noise.
///
/// The opposite of `BracketFinder`: a bracket changes exposure on purpose, a burst keeps it.
/// Auto ISO and shutter may drift a little mid-burst; the merge measures and corrects that,
/// and drops a frame that drifted too far.
public struct BurstFinder: Equatable, Sendable {
    /// Consecutive frames at most this far apart (the grouping's burst gap).
    public var maxGap: TimeInterval = MomentGrouper().burstGap
    /// Captured exposure within this many stops of the run's first frame.
    public var maxStops: Double = 0.4
    /// Exposure compensation within this of the first frame's (a different value means a bracket).
    public var maxBiasDifference: Double = 0.3
    /// Consecutive frames must look like one scene (feature-print distance, the grouping's
    /// split distance), when known.
    public var maxDistance: Float = MomentGrouper().splitDistance
    public init() {}

    /// Every burst in `items` (frames in time order): runs of at least two frames, each joined
    /// to the next and at the exposure of the run's first frame.
    public func find<T>(
        _ items: [T],
        date: (T) -> Date?,
        exposure: (T) -> Exposure?,
        distance: ((T, T) -> Float?)? = nil
    ) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var start = 0
        while start < items.count {
            var end = start + 1
            if let e = exposure(items[start]) {
                while end < items.count, joined(items[end - 1], items[end], date: date, distance: distance),
                      let o = exposure(items[end]), matches(o, e) { end += 1 }
            }
            if end - start >= 2 { found.append(start..<end) }
            start = end
        }
        return found
    }

    private func matches(_ o: Exposure, _ e: Exposure) -> Bool {
        abs(o.ev - e.ev) <= maxStops && abs(o.bias - e.bias) <= maxBiasDifference
    }

    /// Consecutive frames close enough in time and alike enough to be one scene.
    func joined<T>(_ a: T, _ b: T, date: (T) -> Date?, distance: ((T, T) -> Float?)?) -> Bool {
        guard let da = date(a), let db = date(b), abs(db.timeIntervalSince(da)) <= maxGap else { return false }
        return distance?(a, b).map { $0 <= maxDistance } ?? true
    }
}
