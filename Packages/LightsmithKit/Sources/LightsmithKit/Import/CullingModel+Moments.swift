import CoreGraphics
import Foundation

/// Moments, brackets, merges and best-shot ranking of the open day.
extension CullingModel {
    // MARK: Moments

    /// Regroups once for a burst of new feature prints (saved ones arrive hundreds at a time)
    /// instead of once per print.
    func scheduleRegroup() {
        guard pendingRegroup == nil else { return }
        pendingRegroup = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.pendingRegroup = nil
            self.regroup()
        }
    }

    func regroup() {
        // Undated shots (camera clock never set) have no time to group by: keep each one on
        // its own, spaced far apart, instead of collapsing them all into one moment.
        let items = order.enumerated().compactMap { index, id in
            shots[id].map { ($0, $0.date ?? Date(timeIntervalSinceReferenceDate: -1e9 + Double(index) * 86400)) }
        }
        var grouped = grouper
            .group(items, date: { $0.1 }, distance: { [self] a, b in distance(a.0, b.0) })
            .map { $0.map { $0.0.id } }

        // Brackets (for ranking) and merge groups (brackets, bursts and runs of them), groups
        // kept within one moment, each followed by its merged frame once merged.
        let date = { (item: (Shot, Date)) in item.0.date }, exposure = { (item: (Shot, Date)) in item.0.exposure }
        let similarity = { [self] (a: (Shot, Date), b: (Shot, Date)) in self.distance(a.0, b.0) }
        let found = mergeGroups.find(items, date: date, exposure: exposure, distance: similarity)
        brackets = found.brackets.map { r in items[r].map { $0.0.id } }
        bracketOf = [:]
        for (i, ids) in brackets.enumerated() { for id in ids { bracketOf[id] = i } }
        groups = found.groups.map { r in items[r].map { $0.0.id } }
        groupOf = [:]
        for (i, ids) in groups.enumerated() { for id in ids { groupOf[id] = i } }
        grouped = BracketFinder.keepTogether(grouped, brackets: groups)
        // Merged groups, and brackets merged before groups existed whose bracket is now part of
        // a bigger group (their merged frame and any pending save keep the bracket's key).
        let earlier = brackets.filter { !groups.contains($0) && knownMerges.contains(mergeKey($0)) }
        for ids in groups.filter({ knownMerges.contains(mergeKey($0)) }) + earlier {
            let merged = addMergedShot(ids)
            if let m = grouped.firstIndex(where: { $0.contains(ids.last!) }),
               let i = grouped[m].firstIndex(of: ids.last!) {
                grouped[m].insert(merged, at: i + 1)
            }
        }
        moments = grouped
    }

    // MARK: Brackets, groups and merges

    /// The bracket a frame belongs to (frame ids in time order), if any.
    public func bracket(of id: String) -> [String]? {
        if let sources = shots[id]?.mergedFrom { return sources }
        return bracketOf[id].map { brackets[$0] }
    }

    /// The merge group a frame belongs to (frame ids in time order), if any; a merged frame's
    /// is its sources.
    public func group(of id: String) -> [String]? {
        if let sources = shots[id]?.mergedFrom { return sources }
        return groupOf[id].map { groups[$0] }
    }

    /// Stable key of a group's merge: its frames' exact files.
    public func mergeKey(_ ids: [String]) -> String {
        MergeCache.key(for: ids.map { shots[$0]?.key ?? $0 })
    }

    /// The merged frame's id for a group, e.g. `DSCF2729-merged`; `-HDR` for a bracket merged
    /// before groups existed that's now inside a bigger group (as it was named then).
    public func mergedID(_ ids: [String]) -> String { "\(ids.first ?? "")-\(groups.contains(ids) ? "merged" : "HDR")" }

    public func isMerged(_ ids: [String]) -> Bool { knownMerges.contains(mergeKey(ids)) }

    /// Whether Merge is offered for a group: every frame's camera takes the LibRaw path (the
    /// merge is LibRaw with X-Trans demosaicing; `XTransDecoder` refuses anything else).
    public func canMerge(_ ids: [String]) -> Bool {
        !ids.isEmpty && ids.allSatisfy { shots[$0].map { $0.mergedFrom != nil || $0.camera.linearProcessing != nil } ?? false }
    }

    /// Whether a group's frames are large enough that merging them may run the phone out of
    /// memory, and the camera to name in the warning.
    public func largeFrames(_ ids: [String]) -> CameraProfile? {
        ids.lazy.compactMap { self.shots[$0]?.camera }.first { $0.isHighResolution }
    }

    /// The reference frame of a bracket or group: the middle exposure of its bracket (the one
    /// around the group's middle frame, for a burst of brackets), else the middle frame in time
    /// (a burst). The others are aligned to it, and it shows wherever something moved.
    public func referenceFrame(_ ids: [String]) -> String? {
        guard !ids.isEmpty else { return nil }
        let middle = ids[ids.count / 2]
        let inside = brackets.filter { b in b.allSatisfy(ids.contains) }
        if let bracket = inside.first(where: { $0.contains(middle) }) ?? inside.first {
            let exposures = bracket.compactMap { shots[$0]?.exposure }
            if exposures.count == bracket.count { return bracket[BracketFinder.referenceIndex(exposures)] }
        }
        return middle
    }

    /// Adds (or refreshes) the synthetic merged frame for a merged group and returns its id.
    @discardableResult
    private func addMergedShot(_ ids: [String]) -> String {
        let id = mergedID(ids)
        let key = Shot.mergeKey(camera: cameraID ?? "", merge: mergeKey(ids))
        guard let first = ids.first.flatMap({ shots[$0] }) else { return id }
        let entry = mergeEntries[mergeKey(ids)]
        if entry == nil { lookUpMerge(ids) }
        if var existing = shots[id], existing.key == key {
            if existing.previewURL != entry?.jpeg {
                existing.previewURL = entry?.jpeg
                if entry != nil { existing.mergeMissing = false }
                shots[id] = existing
                if let jpeg = entry?.jpeg { loadMergedThumbnail(id, key: key, url: jpeg) }
                // Merged again after being cleared: a selection waiting on it can save now.
                if entry != nil, book.isWaiting(key) { saves.save([id]) }
            }
            return id
        }
        let reference = referenceFrame(ids).flatMap { shots[$0] }
        var shot = Shot(id: id, source: first.source, size: first.size, date: first.date, key: key)
        shot.camera = first.camera
        shot.mergedFrom = ids
        shot.previewURL = entry?.jpeg
        // The reference frame's thumbnail stands in until the merged one decodes (or while
        // a pruned merge is rebuilt).
        shot.thumbnail = reference?.thumbnail
        shot.exposure = reference?.exposure
        shots[id] = shot
        if let jpeg = entry?.jpeg { loadMergedThumbnail(id, key: key, url: jpeg) }
        // Selected but not yet saved (e.g. cut off by an unplug): carry on, if the merge is
        // still on disk (otherwise once it's merged again).
        if entry != nil, book.isWaiting(key) { saves.save([id]) }
        return id
    }

    /// Finds a finished merge on disk off the main actor (once per bracket), then shows it.
    /// If it's gone (pruned, the system cleared the cache, or made by an older version of the
    /// merge), the merged frame is shown dimmed with Merge again: merges are never started
    /// automatically.
    private func lookUpMerge(_ ids: [String]) {
        let key = mergeKey(ids), name = mergedID(ids), cache = mergeCache
        guard mergeLookups.insert(key).inserted else { return }
        Task {
            if let entry = await Background.decode({ cache.entry(key: key, name: name) }) {
                mergeEntries[key] = entry
                if order.contains(ids[0]) { regroup() }
            } else if mergeTasks[key] == nil, let shot = shots[name], shot.mergedFrom != nil {
                update(name, key: shot.key) { $0.mergeMissing = true }
                camera.record("Merge \(name): merged files were cleared from storage; tap Merge again to rebuild.")
            }
        }
    }

    private func loadMergedThumbnail(_ id: String, key: String, url: URL) {
        let pixels = configuration.thumbnailPixels
        Task {
            let thumb = await Background.decode { ImageLoading.thumbnail(at: url, maxPixelSize: pixels) }
            if let thumb { update(id, key: key) { $0.thumbnail = thumb } }
        }
    }

    /// Merges a bracket: the Merge and Merge again buttons, and nothing else (a merge is a
    /// minute or more of full CPU on the phone). Progress and failures are in `merging`;
    /// when done the merged frame appears in its moment.
    public func merge(_ ids: [String]) {
        camera.record("Merge \(mergedID(ids)): requested.")
        Task { _ = await mergedEntry(ids, mergingIfMissing: true) }
    }

    /// The bracket's merged DNG and JPEG if they're on disk, or a merge already running.
    /// Only `merge` passes `mergingIfMissing`: downloads the RAFs (waiting out an unplug),
    /// then decodes and merges them on the RAW queue (shared by concurrent callers).
    public func mergedEntry(_ ids: [String], mergingIfMissing: Bool = false) async -> MergeCache.Entry? {
        let key = mergeKey(ids), name = mergedID(ids)
        let cache = mergeCache
        if let entry = mergeEntries[key] { return entry }
        if let entry = await Background.decode({ cache.entry(key: key, name: name) }) {
            mergeEntries[key] = entry
            return entry
        }
        if let running = mergeTasks[key] { return await running.value }
        guard mergingIfMissing else { return nil }
        let task = Task { [weak self] () -> MergeCache.Entry? in
            guard let self else { return nil }
            return await self.runMerge(ids, key: key, name: name)
        }
        mergeTasks[key] = task
        let entry = await task.value
        if mergeTasks[key] == task { mergeTasks[key] = nil }
        return entry
    }

    private func runMerge(_ ids: [String], key: String, name: String) async -> MergeCache.Entry? {
        let started = Date()
        func fail(_ reason: String) -> MergeCache.Entry? {
            merging[key] = .failed(reason)
            camera.record("Merge \(name) failed: \(reason)")
            return nil
        }
        // Work from hard links in our own folder: the RAF cache keeps only a few files and
        // other downloads may prune these mid-merge.
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("Merge-\(key)", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var raws: [URL] = []
        for (i, id) in ids.enumerated() {
            merging[key] = .running("Downloading \(i + 1) of \(ids.count)")
            guard let cached = await rawURL(id) else {
                return Task.isCancelled ? nil : fail("Couldn't download \(id)")
            }
            let link = work.appendingPathComponent(cached.lastPathComponent)
            guard (try? FileManager.default.linkOrCopy(cached, to: link)) != nil else { return fail("Couldn't copy \(id)") }
            raws.append(link)
        }
        let previews = ids.map { shots[$0]?.previewURL }
        let folder = mergeCache.folder(key: key)
        let sources = raws
        merging[key] = .running("Merging")
        let report: @Sendable (String) -> Void = { [weak self] step in
            Task { @MainActor in
                if case .running = self?.merging[key] { self?.merging[key] = .running(step) }
            }
        }
        let reference = referenceFrame(ids).flatMap { ids.firstIndex(of: $0) } ?? 0
        let result = await Background.raw { () -> Result<MergePipeline.Output, Error> in
            Result {
                try MergePipeline.run(raws: sources, reference: reference, previews: previews, name: name, into: folder,
                                      progress: report)
            }
        }
        switch result {
        case .failure(let error):
            try? FileManager.default.removeItem(at: folder)
            return fail(error.localizedDescription)
        case .success(let output):
            merging[key] = nil
            output.report.forEach { camera.record("Merge \(name): \($0)") }
            camera.record(String(format: "Merge %@: %@, done in %.1f s", name, output.summary,
                                 Date().timeIntervalSince(started)))
            knownMerges.insert(key)
            let entry = MergeCache.Entry(dng: output.dng, jpeg: output.jpeg)
            mergeEntries[key] = entry
            let cache = mergeCache
            Task {
                await Background.decode { cache.prune() }
                // Some may be gone now: forget them all and look them up again.
                mergeEntries = mergeEntries.filter { $0.key == key }
                mergeLookups = [key]
            }
            // The shot picks up the new files (or appears, for a first merge).
            if order.contains(ids[0]) { regroup() }
            return entry
        }
    }

    func distance(_ a: Shot, _ b: Shot) -> Float? {
        let key = "\(a.key)|\(b.key)"
        if let cached = distanceCache[key] { return cached }
        guard let pa = a.print, let pb = b.print, let d = pa.distance(to: pb) else { return nil }
        distanceCache[key] = d
        return d
    }

    /// The moment as it is now: a viewer keeps the ids it was opened with, but merging adds
    /// a merged frame (and regrouping may change it). Falls back to `ids`.
    public func liveMoment(_ ids: [String]) -> [String] {
        guard let first = ids.first else { return ids }
        return moments.first { $0.contains(first) } ?? ids
    }

    /// "Merged" for a moment with a merged frame, "Bracket" or "Burst" for one with a group to
    /// merge.
    public func bracketLabel(of ids: [String]) -> String? {
        if ids.contains(where: { shots[$0]?.isMerged == true }) { return "Merged" }
        if ids.contains(where: { bracketOf[$0] != nil }) { return "Bracket" }
        return ids.contains { groupOf[$0] != nil } ? "Burst" : nil
    }

    /// A moment's label: its time, or the first file name for undated shots.
    public func timeLabel(of ids: [String]) -> String {
        guard let first = ids.first else { return "" }
        return shots[first]?.date?.formatted(date: .omitted, time: .shortened) ?? first
    }

    /// A moment's best-shot ranking: each frame's breakdown (score parts and flaws such as
    /// "Soft focus") and the suggested frame (nil for single frames).
    public struct Ranking {
        public let breakdowns: [String: BestShot.Breakdown]
        public let suggested: String?
    }

    /// Ranks a moment once every frame that can be scored is scored. Frames that failed
    /// (unreadable preview, scoring error) are left out rather than holding up the rest.
    /// Compute it once per render and read everything from it.
    public func ranking(of ids: [String]) -> Ranking? {
        // Brackets skip ranking: their dark and bright frames would be flagged as flawed.
        let candidates = ids.filter { shots[$0]?.isRankable == true && bracket(of: $0) == nil }
        let scores = candidates.compactMap { shots[$0]?.score }
        guard !candidates.isEmpty, scores.count == candidates.count else { return nil }
        let ranked = BestShot.rank(scores)
        let best = candidates.count > 1 ? BestShot.bestIndex(ranked).map { candidates[$0] } : nil
        return Ranking(breakdowns: Dictionary(uniqueKeysWithValues: zip(candidates, ranked)), suggested: best)
    }

    /// The frame that stands for a moment: the first selected, else the suggestion, else the
    /// middle frame that loaded (so the feed doesn't flicker or lead with a failed frame).
    public func hero(of ids: [String], ranking: Ranking? = nil) -> String {
        if let pick = selected(in: ids).first ?? (ranking ?? self.ranking(of: ids))?.suggested { return pick }
        // A bracket's merged frame, else its middle exposure.
        if let merged = ids.first(where: { shots[$0]?.isMerged == true }) { return merged }
        if let bracket = ids.lazy.compactMap({ self.bracket(of: $0) }).first,
           let reference = referenceFrame(bracket) { return reference }
        let usable = ids.filter { shots[$0]?.error == nil }
        let pool = usable.isEmpty ? ids : usable
        return pool[pool.count / 2]
    }

    /// The frame to compare `top` against: the best-ranked other frame, else the next one in
    /// time. Nil for single frames.
    public func challenger(for top: String, in ids: [String], ranking: Ranking?) -> String? {
        let others = ids.filter { $0 != top }
        guard !others.isEmpty else { return nil }
        if let totals = ranking?.breakdowns.mapValues(\.total),
           let best = others.max(by: { (totals[$0] ?? -1) < (totals[$1] ?? -1) }) {
            return best
        }
        let i = ids.firstIndex(of: top) ?? 0
        return i + 1 < ids.count ? ids[i + 1] : ids[i - 1]
    }

    /// Time gap and visual distance from the previous frame in time order, for calibration.
    public func stepFromPrevious(_ id: String) -> (gap: TimeInterval?, distance: Float?) {
        guard let i = order.firstIndex(of: id), i > 0,
              let current = shots[id], let previous = shots[order[i - 1]] else { return (nil, nil) }
        var gap: TimeInterval?
        if let c = current.date, let p = previous.date { gap = c.timeIntervalSince(p) }
        return (gap, distance(previous, current))
    }
}
