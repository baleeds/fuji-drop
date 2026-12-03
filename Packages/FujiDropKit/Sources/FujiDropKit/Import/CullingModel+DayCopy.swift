import Foundation

/// Copying the open day's RAFs ahead of culling (the Mac: docs/DESKTOP-PLAN.md › Import and
/// culling), started by `select(dayID:)` when the configuration copies. Only for the day being
/// culled, never the whole card (cards hold old days nobody will look at). Culling never waits
/// for it:
/// - Previews come first: a RAF copies only while the preview queue is idle (the preview
///   worker starts the copy again when it goes idle), so a preview asked for next waits at most
///   for the RAF already on its way.
/// - A keep, compare or merge asks `rawURL` as before and shares a copy already running.
/// - The moment on screen and the next few go first (`focus`), then the rest of the day in
///   order; jumping ahead moves the copy with you.
/// - Unplugging stops it and keeps its place; it carries on when the camera is back.
/// Copies land in the RAF cache, which on the Mac keeps them until the card is ejected or for
/// a week (`ImportConfiguration.rawCacheMaxAge`).
extension CullingModel {
    /// How far the open day's copy has got.
    public struct DayCopyProgress: Equatable, Sendable {
        public var copied = 0
        public var total = 0
    }

    /// Queues the open day's RAFs in time order. Called by `select(dayID:)`.
    func startDayCopy() {
        guard configuration.copiesOpenDay else { return }
        copyQueue = order.filter { shots[$0]?.isMerged == false }
        copiedIDs = []
        dayCopy = DayCopyProgress(copied: 0, total: copyQueue.count)
        startCopying()
    }

    /// The moment on screen: it's scored first (instead of the last one shown), and it and
    /// `next` (the moments after it) are copied first.
    public func focus(on moment: [String], next: [[String]] = []) {
        endScoringPriority(focusedMoment)
        focusedMoment = moment
        prioritizeScoring(moment)
        let wanted = (moment + next.flatMap { $0 }).filter(copyQueue.contains)
        guard !wanted.isEmpty else { return }
        let set = Set(wanted)
        copyQueue.removeAll { set.contains($0) }
        copyQueue.insert(contentsOf: wanted, at: 0)
        startCopying()
    }

    /// Runs the copy while there's a queue and a connection. RAFs already here count at once;
    /// the next to fetch waits until the preview queue is idle (its worker calls this again).
    func startCopying() {
        guard copyWorker == nil, connection == .connected, !copyQueue.isEmpty else { return }
        let generation = workerGeneration
        copyWorker = Task { [weak self] in
            var fetched = 0
            let started = Date()
            while !Task.isCancelled {
                guard let self, self.isCurrent(generation), let id = self.copyQueue.first else { break }
                if self.cachedRawURL(id) == nil {
                    // Previews first: stop here; the preview worker restarts the copy when idle.
                    guard self.worker == nil else { break }
                    guard await self.rawURL(id) != nil else {
                        // Cut off by an unplug: it stays first in line for when the camera's back.
                        if self.isCurrent(generation) { self.copyQueue.removeFirst() }
                        continue
                    }
                    fetched += 1
                }
                guard self.isCurrent(generation) else { break }
                self.copyQueue.removeAll { $0 == id }
                self.copiedIDs.insert(id)
                self.dayCopy.copied = self.copiedIDs.count
            }
            guard let self, self.workerGeneration == generation else { return }
            if fetched > 0 {
                self.camera.record(String(format: "Day copy: %d RAFs in %.0f s, %d left.", fetched,
                                          Date().timeIntervalSince(started), self.copyQueue.count))
            }
            self.copyWorker = nil
        }
    }
}
