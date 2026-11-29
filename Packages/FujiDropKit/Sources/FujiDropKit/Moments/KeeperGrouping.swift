import Foundation

/// Groups kept photos into moments for the library. Photos saved with a moment (the moment they
/// were picked from) stay together however far apart they were taken; photos saved before
/// moments were remembered group by time alone, bursts only.
public enum KeeperGrouping {
    /// - Parameters:
    ///   - items: kept photos in any order; sorted by `date` (undated first, stably).
    ///   - moment: the moment the photo was picked from, if remembered.
    ///   - burstGap: photos without a moment join the previous one within this gap.
    /// - Returns: moments in the order of their first photo, each in time order.
    public static func moments<T>(
        _ items: [T],
        date: (T) -> Date?,
        moment: (T) -> String?,
        burstGap: TimeInterval = 3
    ) -> [[T]] {
        let sorted = items.enumerated()
            .sorted { (date($0.element) ?? .distantPast, $0.offset) < (date($1.element) ?? .distantPast, $1.offset) }
            .map(\.element)
        var groups: [[T]] = []
        var byMoment: [String: Int] = [:]
        /// Whether the last group is a burst of photos without a moment, which the next such photo may join.
        var lastIsLoose = false
        for item in sorted {
            if let key = moment(item) {
                if let i = byMoment[key] {
                    groups[i].append(item)
                } else {
                    byMoment[key] = groups.count
                    groups.append([item])
                }
                lastIsLoose = false
            } else if lastIsLoose, let a = groups[groups.count - 1].last.flatMap(date), let b = date(item),
                      b.timeIntervalSince(a) <= burstGap {
                groups[groups.count - 1].append(item)
            } else {
                groups.append([item])
                lastIsLoose = true
            }
        }
        return groups
    }
}
