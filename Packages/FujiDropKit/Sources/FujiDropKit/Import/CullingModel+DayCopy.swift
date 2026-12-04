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
/// a week (`RawCache.Policy.retained`).
extension CullingModel {
    /// How far the open day's copy has got.
    public struct DayCopyProgress: Equatable, Sendable {
        public var copied = 0
        /// RAFs that couldn't be fetched while connected (gone from the card, unreadable):
        /// out of the queue, but not counted as copied.
        public var failed = 0
        public var total = 0

        /// Nothing left to try.
        public var isFinished: Bool { copied + failed >= total }
    }

    /// Queues the open day's RAFs not here yet, in time order. Called by `select(dayID:)`.
    func startDayCopy() {
        guard configuration.copiesOpenDay else { return }
        let raws = order.filter { shots[$0]?.isMerged == false }
        copyQueue = raws.filter { !isCopied($0) }
        dayCopy = DayCopyProgress(copied: raws.count - copyQueue.count, total: raws.count)
        startCopying()
    }

    /// The shot's RAF is in the cache (checked without marking it as used).
    private func isCopied(_ id: String) -> Bool {
        shots[id].map { rawCache.contains(name: id, size: $0.size) } ?? false
    }

    /// The moment on screen, for both kinds of background work: it's scored first (instead of
    /// the last one shown), and it and `next` (the moments after it) are copied first.
    public func focus(on moment: [String], next: [[String]] = []) {
        endScoringPriority(focusedMoment)
        focusedMoment = moment
        prioritizeScoring(moment)
        let queued = Set(copyQueue)
        let wanted = (moment + next.flatMap { $0 }).filter(queued.contains)
        guard !wanted.isEmpty else { return }
        let set = Set(wanted)
        copyQueue.removeAll { set.contains($0) }
        copyQueue.insert(contentsOf: wanted, at: 0)
        startCopying()
    }

    /// Runs the copy while there's a queue and a connection. RAFs already here (fetched by a
    /// keep or compare meanwhile) count at once; the next to fetch waits until the preview queue
    /// is idle (its worker calls this again). One that can't be fetched while connected (gone
    /// from the card, unreadable) counts as done; an unplug leaves it first in line.
    func startCopying() {
        guard copyWorker == nil, connection == .connected, !copyQueue.isEmpty else { return }
        let generation = workerGeneration
        copyWorker = Task { [weak self] in
            var fetched = 0
            let started = Date()
            while !Task.isCancelled {
                guard let self, self.isCurrent(generation), let id = self.copyQueue.first else { break }
                var copied: Bool?
                if !self.isCopied(id), self.shots[id] != nil {
                    guard self.worker == nil else { break } // previews first
                    copied = await self.rawURL(id) != nil
                }
                guard self.isCurrent(generation) else { break }
                if copied == true { fetched += 1 } else if copied == false { self.dayCopy.failed += 1 }
                if self.copyQueue.first == id { self.copyQueue.removeFirst() } else { self.copyQueue.removeAll { $0 == id } }
                self.dayCopy.copied = self.dayCopy.total - self.copyQueue.count - self.dayCopy.failed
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
