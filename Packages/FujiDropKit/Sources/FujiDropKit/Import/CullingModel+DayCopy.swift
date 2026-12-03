import Foundation

/// Copying the open day's RAFs ahead of culling (the Mac: docs/DESKTOP-PLAN.md › Import and
/// culling). Only for the day being culled, never the whole card (cards hold old days nobody
/// will look at). Culling never waits for it:
/// - Previews come first: the copy runs only while the preview queue is idle, one RAF at a
///   time, so a preview asked for next waits at most for the RAF already on its way.
/// - A keep, compare or merge asks `rawURL` as before and shares a copy already running.
/// - The current moment and the next few go first (`prioritizeCopy`), then the rest of the day
///   in order; jumping ahead moves the copy with you.
/// - Unplugging stops it and keeps its place; it carries on when the camera is back.
/// Copies land in the RAF cache, which on the Mac keeps them until the card is ejected or for
/// a week (`ImportConfiguration.rawCacheMaxAge`).
extension CullingModel {
    /// Starts (or restarts) copying the open day's RAFs, in time order, skipping ones already
    /// here. Does nothing where the configuration doesn't copy (the phone).
    public func startDayCopy() {
        guard configuration.copiesOpenDay else { return }
        copyQueue = order.filter { shots[$0]?.isMerged == false }
        copiedIDs = Set(order.filter { cachedRawURL($0) != nil })
        startCopying()
    }

    /// Moves `ids` to the front of the copy (the moment on screen and the next few).
    public func prioritizeCopy(_ ids: [String]) {
        guard configuration.copiesOpenDay else { return }
        let wanted = ids.filter { !copiedIDs.contains($0) && shots[$0]?.isMerged == false }
        let set = Set(wanted)
        copyQueue.removeAll { set.contains($0) }
        copyQueue.insert(contentsOf: wanted, at: 0)
        startCopying()
    }

    /// The open day's RAFs here so far, and how many it has.
    public var dayCopyProgress: (copied: Int, total: Int) {
        let raws = order.filter { shots[$0]?.isMerged == false }
        return (raws.filter(copiedIDs.contains).count, raws.count)
    }

    /// Runs the copy while there's a queue and a connection.
    func startCopying() {
        guard configuration.copiesOpenDay, copyWorker == nil, connection == .connected, !copyQueue.isEmpty else { return }
        let generation = workerGeneration
        copyWorker = Task { [weak self] in
            var copied = 0
            let started = Date()
            while let self, !Task.isCancelled, self.isCurrent(generation), !self.copyQueue.isEmpty {
                // Previews first: wait while the preview queue has work.
                while self.worker != nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
                guard !Task.isCancelled, self.isCurrent(generation), !self.copyQueue.isEmpty else { break }
                let id = self.copyQueue.removeFirst()
                guard self.shots[id] != nil, !self.copiedIDs.contains(id) else { continue }
                if await self.rawURL(id) != nil {
                    self.copiedIDs.insert(id)
                    copied += 1
                } else if !self.isCurrent(generation) {
                    // Cut off by an unplug: back in line for when the camera returns.
                    self.copyQueue.insert(id, at: 0)
                }
            }
            guard let self, self.workerGeneration == generation else { return }
            if copied > 0 {
                self.camera.record(String(format: "Day copy: %d RAFs in %.0f s, %d left.", copied,
                                          Date().timeIntervalSince(started), self.copyQueue.count))
            }
            self.copyWorker = nil
        }
    }
}
