import CoreGraphics
import Foundation

/// Previews, analysis and the full RAW: everything read from the camera (or files) and
/// measured from it.
extension CullingModel {
    // MARK: Preview queue

    /// Re-queues the day collage samples (clearing earlier failures so they retry).
    public func loadDaySamples() {
        enqueue(days.flatMap(\.sampleIDs), atFront: false)
    }

    /// Queues shots that need a preview. Earlier failures are cleared so they retry.
    func enqueue(_ ids: [String], atFront: Bool) {
        for id in ids where shots[id]?.error != nil {
            shots[id]?.error = nil
            shots[id]?.previewURL = nil
        }
        let wanted = ids.filter { shots[$0]?.needsPreview == true }
        let set = Set(wanted)
        queue.removeAll { set.contains($0) }
        queue = atFront ? wanted + queue : queue + wanted
        guard connection == .connected, !queue.isEmpty, worker == nil else { return }
        camera.record("Preview queue: starting with \(queue.count) shots.")
        let generation = workerGeneration
        worker = Task { [weak self] in
            var loaded = 0, fromCache = 0, fromCamera = 0
            while let self, !Task.isCancelled, let id = self.nextQueued() {
                let waitStart = Date()
                while !self.rawDownloads.isEmpty, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                let waited = Date().timeIntervalSince(waitStart)
                if waited > 2 {
                    self.camera.record(String(format: "Preview queue: waited %.1f s for RAW downloads before %@", waited, id))
                }
                let started = Date()
                switch await self.loadPreview(id) {
                case .cache: fromCache += 1
                case .camera: fromCamera += 1
                case .none: break
                }
                loaded += 1
                if loaded <= 3 || loaded % 25 == 0 {
                    self.camera.record(String(format: "Preview queue: %@ done in %.2f s (%d so far, %d queued)",
                                              id, Date().timeIntervalSince(started), loaded, self.queue.count))
                }
            }
            guard let self, self.workerGeneration == generation else { return }
            self.camera.record("Preview queue: idle after \(loaded) shots (\(fromCache) from cache, \(fromCamera) read from camera).")
            self.worker = nil
            self.pruneCache()
            // Idle: the day copy (which waits for previews) can carry on.
            self.startCopying()
        }
    }

    private func nextQueued() -> String? {
        queue.isEmpty ? nil : queue.removeFirst()
    }

    enum PreviewSource { case cache, camera }

    /// Loads one shot's preview from the cache or its source. Returns where it came from (nil
    /// if nothing was loaded). Anything over 2 s logs how the time was spent.
    @discardableResult
    private func loadPreview(_ id: String) async -> PreviewSource? {
        guard let shot = shots[id], shot.needsPreview, let cache else { return nil }
        let key = shot.key, size = shot.size
        let generation = workerGeneration
        let t0 = Date()
        var lookup: TimeInterval = 0, store: TimeInterval = 0
        var read: CameraSession.EmbeddedPreview?
        do {
            // Cache file I/O off the main actor.
            let url: URL
            let cached = await Task.detached(priority: .userInitiated, operation: {
                cache.cachedURL(name: id, size: size)
            }).value
            lookup = Date().timeIntervalSince(t0)
            if let cached {
                url = cached
            } else {
                let preview = try await shot.source.previewJPEG(camera: camera)
                read = preview.read
                let jpeg = preview.jpeg
                // Disconnected or reset while reading: drop it (the shot is queued again on resume).
                guard isCurrent(generation) else { return nil }
                let t1 = Date()
                url = try await Task.detached(priority: .userInitiated) {
                    try cache.store(jpeg, name: id, size: size)
                }.value
                store = Date().timeIntervalSince(t1)
            }
            let total = Date().timeIntervalSince(t0)
            if total > 2 {
                if let read {
                    let other = total - lookup - read.headerSeconds - read.jpegSeconds - store
                    camera.record(String(format: "Slow preview %@: %.2f s = cache lookup %.2f, header read %.2f, JPEG read %.2f (%d KB), cache write %.2f, other %.2f",
                                         id, total, lookup, read.headerSeconds, read.jpegSeconds, read.jpeg.count / 1000, store, other))
                } else {
                    camera.record(String(format: "Slow preview %@: %.2f s, from cache (lookup %.2f)", id, total, lookup))
                }
            }
            guard update(id, key: key, { $0.previewURL = url }) else { return nil }
            analyse(id, key: key, url: url)
            return cached != nil ? .cache : .camera
        } catch {
            // A read cut short by unplugging isn't a problem with the file.
            guard isCurrent(generation) else { return nil }
            update(id, key: key) { $0.error = error.localizedDescription }
            camera.record(String(format: "Preview %@ failed after %.2f s: %@", id, Date().timeIntervalSince(t0), error.localizedDescription))
            return nil
        }
    }

    /// Thumbnail first so photos appear quickly, then the Vision print (serial, slower), then
    /// best-shot scoring. Works from the cached file, so it carries on while unplugged; it
    /// never blocks reading the next preview.
    private func analyse(_ id: String, key: String, url: URL) {
        let logDetail = decodeLogCount < 3
        decodeLogCount += 1
        let cache = self.cache, size = shots[id]?.size ?? 0
        let thumbnailPixels = configuration.thumbnailPixels, printPixels = configuration.featurePrintPixels
        Task { [weak self] in
            let t0 = Date()
            // The score and feature print saved from an earlier session, if still valid.
            let hint = self?.shots[id]?.camera.make
            let (thumb, properties, savedScore, savedPrint) = await Background.decode {
                (ImageLoading.thumbnail(at: url, maxPixelSize: thumbnailPixels), ImageLoading.properties(at: url),
                 cache?.readSidecar(.score, name: id, size: size).flatMap { SavedAnalysis.score(from: $0) },
                 cache?.readSidecar(.print, name: id, size: size).flatMap { SavedAnalysis.print(from: $0) })
            }
            if logDetail {
                self?.camera.record(String(format: "Decode %@: %@ in %.2f s; saved score %@, saved print %@", id,
                                           thumb == nil ? "failed" : "ok", Date().timeIntervalSince(t0),
                                           savedScore == nil ? "no" : "yes", savedPrint == nil ? "no" : "yes"))
            }
            guard let self, self.finishThumbnail(id, key: key, thumb) else { return }
            // The preview's EXIF (a RAF's own, or what `TIFFRAWHeader` wrote into a NEF's): the
            // exposure for finding brackets, and which camera made the frame.
            let exposure = Exposure(properties: properties)
            let camera = Cameras.profile(properties: properties, hint: hint)
            self.update(id, key: key) {
                $0.exposure = exposure
                if camera.make != nil { $0.camera = camera }
            }
            if let savedScore {
                self.update(id, key: key) { $0.score = savedScore }
            } else {
                // Scoring only needs the preview, so it doesn't wait for the feature print. It
                // runs at background priority (behind grouping) unless the frame is on screen.
                self.enqueueScore(id)
            }
            let print: FeaturePrint?
            if let savedPrint {
                print = savedPrint
            } else {
                let t1 = Date()
                print = await Background.vision { () -> FeaturePrint? in
                    guard let small = ImageLoading.thumbnail(at: url, maxPixelSize: printPixels) else { return nil }
                    return try? FeaturePrinter.featurePrint(of: small)
                }
                if logDetail {
                    self.camera.record(String(format: "Vision %@: %@ in %.2f s", id, print == nil ? "failed" : "ok", Date().timeIntervalSince(t1)))
                }
                if let print, let cache {
                    Task { await Background.decode { SavedAnalysis.encode(print).map { cache.writeSidecar($0, .print, name: id, size: size) } } }
                }
            }
            guard self.update(id, key: key, { $0.print = print }) else { return }
            if self.order.contains(id) { self.scheduleRegroup() }
        }
    }

    private func enqueueScore(_ id: String) {
        guard !scoreQueue.contains(id) else { return }
        if urgentScores.contains(id) { scoreQueue.insert(id, at: 0) } else { scoreQueue.append(id) }
        guard scoreWorker == nil else { return }
        scoreWorker = Task { [weak self] in
            while let self, !self.scoreQueue.isEmpty {
                let id = self.scoreQueue.removeFirst()
                guard let shot = self.shots[id], shot.score == nil, !shot.scoreFailed,
                      let url = shot.previewURL else { continue }
                let log = self.scoreLogCount < 3
                self.scoreLogCount += 1
                await self.scoreShot(id, key: shot.key, url: url, log: log, urgent: self.urgentScores.contains(id))
            }
            self?.scoreWorker = nil
        }
    }

    /// Scores these frames (the moment on screen) before any others. Frames whose preview
    /// hasn't arrived yet go first when it does.
    public func prioritizeScoring(_ ids: [String]) {
        urgentScores = Set(ids)
        let waiting = scoreQueue.filter(urgentScores.contains)
        scoreQueue.removeAll { urgentScores.contains($0) }
        scoreQueue.insert(contentsOf: waiting, at: 0)
    }

    /// The moment left the screen: its frames lose their priority.
    public func endScoringPriority(_ ids: [String]) {
        if urgentScores == Set(ids) { urgentScores = [] }
    }

    /// Whether a frame is still waiting to be scored (merged frames never are).
    private func isScoring(_ id: String) -> Bool {
        guard let shot = shots[id] else { return false }
        return shot.score == nil && shot.isRankable && !shot.isMerged
    }

    /// What's known about a frame's faces (found while scoring).
    public enum FaceStatus {
        case pending
        case measured([FaceBox])
        /// Never measured: a merged frame, or scoring failed.
        case unavailable

        public var isPending: Bool { if case .pending = self { true } else { false } }
    }

    public func faceStatus(_ id: String) -> FaceStatus {
        if let score = shots[id]?.score { return .measured(score.faces) }
        return isScoring(id) ? .pending : .unavailable
    }

    /// Each person's face across the frames: one row per person, one entry per frame (nil
    /// where they weren't found, or the frame wasn't measured).
    public func faceRows(_ ids: [String]) -> [[FaceBox?]] {
        FaceTracks.match(ids.map { if case .measured(let faces) = faceStatus($0) { faces } else { [] } })
    }

    /// Measures focus, faces and aesthetics on the full preview (1920 px on the phone).
    private func scoreShot(_ id: String, key: String, url: URL, log: Bool, urgent: Bool) async {
        let t0 = Date()
        let pixels = configuration.scorePixels
        let measured = await Background.score(urgent: urgent) { () -> (CGImage, ShotScore)? in
            guard let image = ImageLoading.thumbnail(at: url, maxPixelSize: pixels),
                  let score = try? ShotScorer.measure(image) else { return nil }
            return (image, score)
        }
        guard let measured else {
            update(id, key: key) { $0.scoreFailed = true }
            camera.record("Score \(id): failed")
            return
        }
        let image = measured.0
        var score = measured.1
        score.aesthetics = await ShotScorer.aesthetics(of: image)?.score
        if log {
            camera.record(String(format: "Score %@ in %.2f s%@: sharp %.0f, face %@, aesthetics %@",
                                 id, Date().timeIntervalSince(t0), urgent ? " (on screen)" : "", score.sharpness,
                                 score.faceQuality.map { String(format: "%.2f", $0) } ?? "none",
                                 score.aesthetics.map { String(format: "%.2f", $0) } ?? "none"))
        }
        // A score whose aesthetics request failed (e.g. under memory pressure) is used this
        // session but not saved, so the next session measures it again.
        guard update(id, key: key, { $0.score = score }), score.aesthetics != nil,
              let cache, let size = shots[id]?.size else { return }
        let saved = score
        Task { await Background.decode { SavedAnalysis.encode(saved).map { cache.writeSidecar($0, .score, name: id, size: size) } } }
    }

    /// Returns whether analysis should continue.
    private func finishThumbnail(_ id: String, key: String, _ thumbnail: CGImage?) -> Bool {
        let applied: Bool
        if let thumbnail {
            applied = update(id, key: key) { $0.thumbnail = thumbnail }
        } else {
            // A cached file that doesn't decode would fail forever: drop it so a retry reads
            // the preview from the camera again.
            let cache = self.cache
            applied = update(id, key: key) {
                cache?.remove(name: $0.id, size: $0.size)
                $0.error = "Could not decode preview"
                $0.previewURL = nil
            }
            camera.record("Preview \(id): could not decode; removed from the cache so it's read again.")
        }
        // No regroup: grouping uses dates and prints, which a thumbnail doesn't change.
        return applied && thumbnail != nil
    }

    // MARK: Full RAF

    /// The shot's RAF if it's already downloaded.
    public func cachedRawURL(_ id: String) -> URL? {
        guard let shot = shots[id] else { return nil }
        if let sources = shot.mergedFrom { return mergeEntries[mergeKey(sources)]?.dng }
        return rawCache.cachedURL(name: id, size: shot.size)
    }

    /// A shot's RAF: the cached copy, or a download (about 1.4 s for 33 MB). While the camera
    /// is unplugged this waits for it to come back (a download cut off by unplugging is
    /// retried), so callers never need to check the connection. Nil only if the download
    /// fails, the file is no longer on the card, the session ends, or the caller is cancelled.
    public func rawURL(_ id: String) async -> URL? {
        guard let key = shots[id]?.key else { return nil }
        // A merged frame's RAW is its DNG (nil if the merge was cleared: never re-merged here).
        if let sources = shots[id]?.mergedFrom { return await mergedEntry(sources)?.dng }
        while !Task.isCancelled {
            guard shots[id]?.key == key else { return nil }
            if let cached = cachedRawURL(id) { return cached }
            switch connection {
            case .none:
                return nil
            case .reconnecting:
                for await state in $connection.values where state != .reconnecting { break }
            case .connected:
                if let url = await download(id) { return url }
                // From files there's nothing to wait for.
                if source != .camera { return nil }
                // A read can fail a moment before the unplug is reported: let it settle, then
                // a failure while still connected is real. Otherwise loop and wait.
                try? await Task.sleep(for: .seconds(1))
                if connection == .connected, camera.catalogComplete { return nil }
            }
        }
        return nil
    }

    /// The shot's RAW rendered at full resolution if it's already made (compare's), without
    /// waiting.
    public func cachedFullResolution(of id: String) -> CGImage? {
        cachedRawURL(id).flatMap { FullResolutionCache.shared.cached(raw: $0) }
    }

    /// The shot's RAW rendered at full resolution as the editor opens it (`FullResolutionCache`,
    /// reused when keeping): its RAF from the cache or fetched now (as `rawURL`), then rendered.
    public func fullResolution(of id: String) async -> CGImage? {
        guard let raw = await rawURL(id) else { return nil }
        return await FullResolutionCache.shared.load(raw: raw)
    }

    /// One RAF download, shared by concurrent callers.
    private func download(_ id: String) async -> URL? {
        guard let shot = shots[id] else { return nil }
        if let running = rawDownloads[id] { return await running.value }
        let cache = rawCache, policy = configuration.rawCache
        let task = Task { [weak self] () -> URL? in
            guard let self else { return nil }
            let started = Date()
            do {
                let downloaded = try await shot.source.download(camera: self.camera, into: cache.incoming)
                try Task.checkCancellation()
                let url = try await Task.detached(priority: .userInitiated) {
                    let url = try cache.adopt(downloaded, name: shot.id, size: shot.size)
                    cache.trim(policy)
                    return url
                }.value
                self.camera.record(String(format: "RAW %@: %.1f MB in %.2f s", shot.id,
                                          Double(shot.size) / 1_000_000, Date().timeIntervalSince(started)))
                return url
            } catch {
                if !Task.isCancelled {
                    self.camera.record("RAW \(shot.id) failed: \(error.localizedDescription)")
                }
                return nil
            }
        }
        rawDownloads[id] = task
        let url = await task.value
        // Only clear our own entry: a reset may have replaced it with a newer download.
        if rawDownloads[id] == task { rawDownloads[id] = nil }
        return url
    }

    /// Empties the RAF cache now (a rename on this thread, so downloads that start right after
    /// get a fresh folder) and deletes the old files in the background, along with any left
    /// over from a session that ended before its deletion finished.
    func clearRawCache() {
        _ = rawCache.detach()
        FullResolutionCache.shared.removeAll() // rendered from these RAFs
        let parent = rawCache.directory.deletingLastPathComponent()
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            for url in (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
            where url.lastPathComponent.hasPrefix("RAF-old-") {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: Preview cache

    /// Trims the cache (30 days unused, `previewCacheBytes`, all cameras) off the main actor, then
    /// refreshes usage. Runs at launch and whenever the preview queue goes idle.
    public func pruneCache() {
        let cache = cacheRoot, maxBytes = configuration.previewCacheBytes
        Task {
            let started = Date()
            let result = await Task.detached(priority: .utility) { cache.prune(maxBytes: maxBytes) }.value
            camera.record(String(format: "Preview cache: %d previews, %lld of %lld MB; trimmed %d (%lld MB) in %.2f s.",
                                 result.remaining.files, result.remaining.bytes / 1_000_000,
                                 maxBytes / 1_000_000, result.removed.files,
                                 result.removed.bytes / 1_000_000, Date().timeIntervalSince(started)))
            cacheUsage = result.remaining
        }
    }

    public func clearCache() {
        let cache = cacheRoot
        Task {
            _ = await Task.detached(priority: .utility) { cache.clear() }.value
            cacheUsage = await Task.detached { cache.usage() }.value
        }
    }
}
