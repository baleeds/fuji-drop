import Foundation

/// Finds the groups of frames Merge works on (docs/STACK-PLAN.md): exposure brackets
/// (`BracketFinder`), bursts at one exposure (`BurstFinder`), and runs of them shot back to
/// back of one scene (a burst of brackets), at most `maxFrames` each.
public struct MergeGroups: Equatable, Sendable {
    public var brackets = BracketFinder()
    /// Also decides when segments (brackets, bursts) join: the frames either side are as close
    /// in time and look as alike as consecutive frames of a burst.
    public var bursts = BurstFinder()
    public var maxFrames = MergePipeline.maxFrames

    public struct Found: Equatable {
        /// Index ranges into the items, in order, not overlapping, each at least two frames.
        public var groups: [Range<Int>]
        /// The exposure brackets among them (`BracketFinder`).
        public var brackets: [Range<Int>]
    }

    public init() {}

    /// - Parameters:
    ///   - items: frames in time order.
    public func find<T>(
        _ items: [T],
        date: (T) -> Date?,
        exposure: (T) -> Exposure?,
        distance: ((T, T) -> Float?)? = nil
    ) -> Found {
        let bracketRanges = brackets.find(items, date: date, exposure: exposure, distance: distance)
        let burstRanges = bursts.find(items, date: date, exposure: exposure, distance: distance)
        // Union of overlapping segments (a burst can share a frame with a bracket), in order.
        var segments: [Range<Int>] = []
        for r in (bracketRanges + burstRanges).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = segments.last, r.lowerBound < last.upperBound {
                segments[segments.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                segments.append(r)
            }
        }
        // Runs of segments back to back.
        var runs: [[Range<Int>]] = []
        for s in segments {
            if let last = runs.last?.last, last.upperBound == s.lowerBound,
               bursts.joined(items[last.upperBound - 1], items[s.lowerBound], date: date, distance: distance) {
                runs[runs.count - 1].append(s)
            } else {
                runs.append([s])
            }
        }
        return Found(groups: runs.flatMap { pack($0) }, brackets: bracketRanges)
    }

    /// Splits a run into groups of at most `maxFrames`: whole segments where they fit (a bracket
    /// stays together), a segment longer than that into even parts.
    func pack(_ run: [Range<Int>]) -> [Range<Int>] {
        let cap = max(2, maxFrames)
        var out: [Range<Int>] = []
        var current: Range<Int>?
        for s in run {
            if s.count > cap {
                if let c = current { out.append(c); current = nil }
                let parts = (s.count + cap - 1) / cap
                for p in 0..<parts {
                    let lo = s.lowerBound + p * s.count / parts, hi = s.lowerBound + (p + 1) * s.count / parts
                    out.append(lo..<hi)
                }
            } else if let c = current, c.count + s.count <= cap {
                current = c.lowerBound..<s.upperBound
            } else {
                if let c = current { out.append(c) }
                current = s
            }
        }
        if let c = current { out.append(c) }
        return out.filter { $0.count >= 2 }
    }
}
