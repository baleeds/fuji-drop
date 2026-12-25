import Foundation

/// Measures the library's photos for the index (docs/LIBRARY-INDEX-PLAN.md), a few at a time in
/// the background, newest first: photos with no row of their current edit at the current
/// version from this device, nor a good enough one from another
/// (`LibraryDatabase.dueAnalyses`). `LibrarySession` owns one; the app only says whether it may
/// run (`LibrarySessionHost.indexesLibrary`), and an open editor pauses it.
@MainActor
public final class LibraryIndexer: ObservableObject {
    /// Photos the index has up to date, of how many: "Indexing 3,200 of 10,000".
    @Published public private(set) var done = 0
    @Published public private(set) var total = 0
    /// Measuring now.
    @Published public private(set) var running = false
    /// The last run stopped with photos it couldn't measure yet, and why, by how many
    /// ("8 previews still rendering"): shown where the progress is. Empty once a run measures
    /// everything due.
    @Published public private(set) var passedOver: [Outcome: Int] = [:]

    /// What became of one photo.
    public enum Outcome: String, Sendable {
        case written
        /// Its preview isn't its edit's yet (still to render).
        case previewDue
        /// The Mac's full preview isn't here and couldn't be fetched now.
        case noFullPreview
        /// The database refused the row.
        case notWritten

        /// "8 previews still rendering", for the photos left for later.
        public func describe(_ count: Int) -> String {
            switch self {
            case .written: return "\(count) measured"
            case .previewDue: return "\(count) still rendering their preview"
            case .noFullPreview: return "\(count) with no full preview to fetch now"
            case .notWritten: return "\(count) not saved"
            }
        }
    }
    /// After a run stops with photos left for later, it tries again this long after (or at the
    /// next change).
    private static let retryAfter: Duration = .seconds(120)
    private var retry: Task<Void, Never>?
    /// Goes up as rows are written (every `revisionBatches` batches, and at the end), so
    /// filters ask again.
    @Published public private(set) var revision = 0 { didSet { written?() } }
    /// Called as `revision` goes up.
    var written: (() -> Void)?

    private var library: LightsmithLibrary?
    private var allowed = false
    private var paused = false
    /// The last run found nothing due, and nothing has changed since.
    private var caughtUp = false
    /// Goes up at each `changed()`: a run whose scan started before a change looks again.
    private var changes = 0
    private var work: Task<Void, Never>?
    /// Which run `work` is: a cancelled run still finishing its photo mustn't clear the next one's.
    private var runID = 0
    private nonisolated static let batch = 8
    private static let revisionBatches = 8
    /// Batches in a row with nothing written before a run gives up.
    private static let fruitlessBatches = 4

    public init() {}

    /// Indexes `library`, or nothing.
    func open(_ library: LightsmithLibrary?) {
        guard library !== self.library else { return }
        work?.cancel()
        work = nil
        retry?.cancel()
        running = false
        passedOver = [:]
        self.library = library
        done = 0
        total = 0
        changed()
    }

    /// Whether this device may index now (the Mac: always; the iPhone: as its host says).
    func setAllowed(_ allowed: Bool) {
        guard allowed != self.allowed else { return }
        self.allowed = allowed
        changed()
    }

    /// An editor is open, previews are being stored, or the library scrolls: indexing waits, so
    /// it never slows them. Pausing only stops the run, and resuming starts one only if there
    /// may be work (a scroll costs no scans of the database once the index is caught up).
    func setPaused(_ paused: Bool) {
        guard paused != self.paused else { return }
        self.paused = paused
        if paused {
            stop()
        } else if !caughtUp {
            resume()
        }
    }

    /// The library changed (photos came, edits): look for photos to measure.
    func changed() {
        caughtUp = false
        changes += 1
        guard library != nil, allowed, !paused else {
            stop()
            if library != nil, allowed { Task { await refreshProgress() } }
            return
        }
        resume()
    }

    private func stop() {
        work?.cancel()
        work = nil
        if running { running = false }
    }

    private func resume() {
        guard library != nil, allowed, !paused, work == nil else { return }
        runID += 1
        let id = runID
        work = Task { [weak self] in
            await self?.run(id)
            if self?.runID == id { self?.work = nil }
        }
    }

    private func run(_ id: Int) async {
        running = true
        defer { if runID == id { running = false } }
        let device = library?.device.id.uuidString ?? ""
        var batches = 0
        // Photos this run couldn't measure (preview not ready or not fetchable): passed over, so
        // a few stuck newest photos don't hold back every older one.
        var skipped: Set<String> = []
        var reasons: [Outcome: Int] = [:]
        var fruitless = 0
        await refreshProgress()
        while let library, allowed, !paused, !Task.isCancelled {
            let pixels = library.keepsEveryFullPreview ? LibraryKeeping.previewPixels : PreviewTiers.smallPixels
            let seen = changes
            let limit = Self.batch + skipped.count, passedOver = skipped
            let due = (await Task.detached { try? library.database.dueAnalyses(limit: limit, device: device, pixels: pixels) }.value ?? [])
                .filter { !passedOver.contains($0.key) }
            if due.isEmpty {
                // The library changed while it looked (the change found this run going): again.
                if changes != seen { continue }
                // Nothing left until the library changes again (photos passed over: the next
                // change tries them again).
                if runID == id, skipped.isEmpty { caughtUp = true }
                break
            }
            var progressed = false
            for item in due {
                guard self.library === library, allowed, !paused, !Task.isCancelled else { break }
                let outcome = await Self.index(item, in: library, device: device)
                if outcome == .written {
                    progressed = true
                } else {
                    skipped.insert(item.key)
                    reasons[outcome, default: 0] += 1
                }
            }
            // Nothing written this batch: the next one looks past these photos, but a few such
            // batches in a row end the run (offline with many previews missing, or the database
            // refusing writes); the next change tries again.
            if !progressed {
                fruitless += 1
                if fruitless >= Self.fruitlessBatches { break }
                continue
            }
            fruitless = 0
            batches += 1
            if batches % Self.revisionBatches == 0 {
                await refreshProgress()
                revision += 1
            }
        }
        await refreshProgress()
        if batches % Self.revisionBatches != 0 { revision += 1 }
        guard runID == id else { return }
        if passedOver != reasons { passedOver = reasons }
        // Photos left for later (a preview to render or fetch): tried again in a while, as
        // nothing may change meanwhile to start a run.
        retry?.cancel()
        if !skipped.isEmpty {
            retry = Task { [weak self] in
                try? await Task.sleep(for: Self.retryAfter)
                guard !Task.isCancelled else { return }
                self?.changed()
            }
        }
    }

    /// Measures one photo's main variant from its biggest preview here (the Mac fetches the full
    /// one if it isn't here; the iPhone uses the small one unless the full one is).
    /// Off the main actor. A photo that can't be measured is recorded (`recordFailure`), so it
    /// isn't tried again until it changes. One whose preview isn't ready (still to render for
    /// its edit; on the Mac, a full preview that can't be fetched now) is left for a later run:
    /// measuring the picture there would file it as done. Returns what became of it (`written`
    /// for a row or a failure recorded).
    private nonisolated static func index(_ item: LibraryDatabase.DueAnalysis, in library: LightsmithLibrary, device: String) async -> Outcome {
        let ref = VariantRef(key: item.key, id: item.variant)
        guard await !library.previewsDue.contains(ref) else { return .previewDue }
        let full = library.fullPreviewURL(for: ref)
        let url: URL
        if FileManager.default.fileExists(atPath: full.path) {
            url = full
        } else if library.keepsEveryFullPreview {
            guard let fetched = await library.fullPreview(for: ref) else { return .noFullPreview }
            url = fetched
        } else {
            url = library.previewURL(for: ref)
        }
        do {
            guard let image = await Background.decode({ ImageLoading.thumbnail(at: url, maxPixelSize: LibraryKeeping.previewPixels) }) else {
                try library.database.recordFailure(item.key, change: item.change)
                return .written
            }
            // This device's seed (culling's measurements, kept with the frame), if still at this change.
            let seed = try library.database.analysis(of: item.key, by: device)
            let analysis = await PhotoAnalyser.analyse(image, key: item.key, change: item.change, device: device,
                                                       seed: seed?.version == 0 ? seed : nil)
            try library.database.write(analysis)
            return .written
        } catch {
            LightsmithLibrary.log.error("Index row not written: \(error.localizedDescription, privacy: .public)")
            return .notWritten
        }
    }

    private func refreshProgress() async {
        guard let library else { return }
        guard let progress = await Task.detached(operation: { try? library.database.indexProgress() }).value,
              library === self.library else { return }
        if done != progress.done { done = progress.done }
        if total != progress.total { total = progress.total }
    }
}
