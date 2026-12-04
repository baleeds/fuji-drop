import Foundation

/// Several photos' engines at once (`PhotoEngine`), one per RAW, within a memory budget: paging
/// through a day keeps the photos around the current one loaded, so going to one already loaded
/// ahead renders without decoding again. Past the budget, the least recently used engines are
/// dropped (never the one used last).
///
/// The budget is the caller's: small on the iPhone (one photo), 1–2 GB on a Mac. Thread-safe.
public final class PhotoEngines: @unchecked Sendable {
    /// Bytes the engines may hold together (`PhotoEngine.memoryCost`).
    public var memoryBudget: Int {
        get { lock.withLock { budget } }
        set {
            lock.withLock { budget = max(0, newValue) }
            trim()
        }
    }

    public init(memoryBudget: Int) {
        budget = max(0, memoryBudget)
    }

    /// The engine for `url`, if loaded; marks it used.
    public func engine(for url: URL) -> PhotoEngine? {
        lock.withLock {
            guard let i = entries.firstIndex(where: { $0.url == url }) else { return nil }
            let entry = entries.remove(at: i)
            entries.append(entry)
            return entry.engine
        }
    }

    /// The engine for `url`, loaded if it isn't (the RAW's header read: blocking).
    /// `baseExposure`: the edit's, for a new engine's reading (`PhotoEngine.init`).
    public func engine(for url: URL, baseExposure: (EditRenderer.Source) -> Double,
                       previewLongEdge: Double = EditAnalysis.decodeLongEdge) throws -> PhotoEngine {
        if let loaded = engine(for: url) { return loaded }
        let source = try EditRenderer.Source(url: url)
        let engine = PhotoEngine(source: source, baseExposure: baseExposure(source), previewLongEdge: previewLongEdge)
        return add(engine)
    }

    /// Adds `engine` as the most recently used (an engine already loaded for its RAW wins:
    /// that one is returned), then trims to the budget.
    @discardableResult
    public func add(_ engine: PhotoEngine) -> PhotoEngine {
        let url = engine.source.url
        let kept = lock.withLock { () -> PhotoEngine in
            if let i = entries.firstIndex(where: { $0.url == url }) {
                let entry = entries.remove(at: i)
                entries.append(entry)
                return entry.engine
            }
            entries.append((url, engine))
            return engine
        }
        trim()
        return kept
    }

    public func remove(_ url: URL) {
        lock.withLock { entries.removeAll { $0.url == url } }
    }

    public func removeAll() {
        lock.withLock { entries.removeAll() }
    }

    /// The RAWs loaded, least recently used first.
    public var loaded: [URL] { lock.withLock { entries.map(\.url) } }

    /// What the engines hold together, in bytes.
    public var memoryCost: Int { lock.withLock { entries.map(\.engine) }.reduce(0) { $0 + $1.memoryCost } }

    /// Drops the least recently used engines until the rest fit the budget, keeping the one used
    /// last whatever it costs. Call after an engine grows (a render, `preload`).
    public func trim() {
        let (snapshot, budget) = lock.withLock { (entries, self.budget) }
        var costs = snapshot.map { $0.engine.memoryCost }
        var total = costs.reduce(0, +)
        var dropped: Set<URL> = []
        var i = 0
        while total > budget, i < snapshot.count - 1 {
            dropped.insert(snapshot[i].url)
            total -= costs[i]
            costs[i] = 0
            i += 1
        }
        guard !dropped.isEmpty else { return }
        // Only those still least recent: one used meanwhile stays.
        lock.withLock {
            let last = entries.last?.url
            entries.removeAll { dropped.contains($0.url) && $0.url != last }
        }
    }

    private let lock = NSLock()
    private var budget: Int
    /// Least recently used first.
    private var entries: [(url: URL, engine: PhotoEngine)] = []
}
