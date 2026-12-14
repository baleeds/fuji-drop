import CoreML
import Foundation

/// Every Core ML model call goes through here (docs/MASKS-PLAN.md M4bM), by way of `GatedModel`:
/// - Heavy calls (large working memory while they run, as matting has) take turns, with Core
///   Image's caches cleared first; light ones (the face models, the scene models) run beside them.
/// - Each call's memory (`MemoryMeter`) goes to `log` (the app's `render.log`) and to `stats`
///   (the timing report's line per model).
/// - Kept models are let go on memory pressure and load again when next needed; the watch starts
///   with the first kept model.
public enum ModelGate {
    public enum Weight: Sendable { case light, heavy }

    /// Where each call's line goes; the app sets it to its render log. Any thread.
    nonisolated(unsafe) public static var log: (@Sendable (String) -> Void)?

    /// What one model's calls took.
    public struct Stats: Sendable, CustomStringConvertible {
        public var calls = 0
        public var seconds = 0.0
        /// The most a call added to the footprint, from its start to its peak.
        public var mostAdded = 0
        /// The least memory left during any call (iOS only).
        public var leastLeft: Int?

        public var description: String {
            var text = String(format: "%d calls, %.0f ms, most added %@", calls, seconds * 1000, MemoryMeter.mb(mostAdded))
            if let leastLeft { text += ", least left \(MemoryMeter.mb(leastLeft))" }
            return text
        }
    }

    /// Runs `body`, a load or prediction labelled `label`: a heavy one waits for any other heavy one.
    /// One inside a heavy turn already (a removal's fill around its model call) is metered on its
    /// own but doesn't wait again: the turn is its caller's.
    static func run<T>(_ label: String, _ weight: Weight, _ body: () throws -> T) rethrows -> T {
        let takesTurn = weight == .heavy && !inHeavyTurn
        if takesTurn {
            heavyTurn.lock()
            EditRenderer.context.clearCaches()
        }
        defer { if takesTurn { heavyTurn.unlock() } }
        let meter = MemoryMeter.start()
        defer { record(label, weight, meter.stop()) }
        return try takesTurn ? $inHeavyTurn.withValue(true, operation: body) : body()
    }

    /// Set while a heavy turn is held, for the calls made inside it.
    @TaskLocal private static var inHeavyTurn = false

    /// Each model's calls since the last `resetStats`.
    public static var stats: [String: Stats] { lock.withLock { stats_ } }
    public static func resetStats() { lock.withLock { stats_ = [:] } }

    /// Lets every kept model go; each loads again when next needed.
    public static func releaseKept(because reason: String) {
        let kept = lock.withLock { kept_.compactMap(\.value) }
        let released = kept.filter { $0.release() }.map(\.label)
        if !released.isEmpty { log?("models let go (\(reason)): \(released.joined(separator: ", "))") }
    }

    // MARK: Private

    private static let heavyTurn = NSLock()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stats_: [String: Stats] = [:]
    nonisolated(unsafe) private static var kept_: [Weak] = []
    /// Lets kept models go on memory pressure (warning or critical); started by the first kept model.
    private static let pressure: DispatchSourceMemoryPressure = {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { releaseKept(because: "memory pressure") }
        source.resume()
        return source
    }()

    private struct Weak { weak var value: GatedModel? }

    fileprivate static func keep(_ model: GatedModel) {
        _ = pressure
        lock.withLock {
            kept_.removeAll { $0.value == nil }
            kept_.append(Weak(value: model))
        }
    }

    private static func record(_ label: String, _ weight: Weight, _ reading: MemoryMeter.Reading) {
        lock.withLock {
            var s = stats_[label, default: Stats()]
            s.calls += 1
            s.seconds += reading.seconds
            s.mostAdded = max(s.mostAdded, reading.peakFootprint - reading.startFootprint)
            if let least = reading.leastAvailable { s.leastLeft = min(s.leastLeft ?? least, least) }
            stats_[label] = s
        }
        log?("model \(label)\(weight == .heavy ? " (heavy)" : ""): \(reading)")
    }
}

/// A bundled model (`BundledModel`), loaded and called only through the gate (`ModelGate`).
/// Kept models load on first use and stay loaded until memory pressure lets them go; their load
/// is metered on its own ("<label> load"), so the log shows what keeping them holds. Models not
/// kept (matting) load for each call, inside its metering, and are let go after it.
final class GatedModel: @unchecked Sendable {
    /// The model couldn't load. When it isn't in the app, that's remembered and it isn't tried
    /// again; any other failure (low memory, a GPU compile) is tried again at the next call.
    struct LoadFailed: Error { let label: String }

    let name: String
    let function: String?
    let computeUnits: MLComputeUnits
    let kept: Bool
    let weight: ModelGate.Weight
    /// The model's name in the log and the stats: with its function, if it has one.
    var label: String { function.map { "\(name) \($0)" } ?? name }

    private let lock = NSLock()
    private var model: MLModel?
    /// The model isn't in the app.
    private var missing = false

    init(_ name: String, computeUnits: MLComputeUnits = .all, function: String? = nil, kept: Bool = true,
         weight: ModelGate.Weight = .light) {
        (self.name, self.computeUnits, self.function, self.kept, self.weight) = (name, computeUnits, function, kept, weight)
        if kept { ModelGate.keep(self) }
    }

    /// The prediction for the features `input` makes for the model: through the gate, the model
    /// loaded first if it isn't kept or not yet loaded.
    func predict(_ input: (MLModel) throws -> MLFeatureProvider) throws -> MLFeatureProvider {
        try checkLoads()
        if kept {
            let m = try loaded()
            let features = try input(m)
            return try ModelGate.run(label, weight) { try m.prediction(from: features) }
        }
        return try ModelGate.run(label, weight) {
            try autoreleasepool {
                let m = try load()
                return try m.prediction(from: input(m))
            }
        }
    }

    /// Loads the model ahead of its first call, after an install or update (when the GPU's first
    /// load compiles for the device: seconds). One not kept is let go again.
    func warmUp() {
        if kept { _ = try? loaded(); return }
        guard (try? checkLoads()) != nil else { return }
        ModelGate.run("\(label) load", weight) { autoreleasepool { _ = try? load() } }
    }

    /// The kept model, loaded if it isn't. Loaded outside the lock (a first GPU load can take
    /// seconds); two callers may load it once each, and the first stored wins.
    func loaded() throws -> MLModel {
        if let model = lock.withLock({ model }) { return model }
        try checkLoads()
        let m = try ModelGate.run("\(label) load", weight) { try load() }
        return lock.withLock {
            if let model { return model }
            model = m
            return m
        }
    }

    /// Lets the kept model go; true if it was loaded.
    @discardableResult
    func release() -> Bool {
        lock.withLock {
            defer { model = nil }
            return model != nil
        }
    }

    /// Throws if the model is missing (found before), without going through the gate again.
    private func checkLoads() throws {
        if lock.withLock({ missing }) { throw LoadFailed(label: label) }
    }

    private func load() throws -> MLModel {
        do {
            let config = MLModelConfiguration()
            config.computeUnits = computeUnits
            if let function { config.functionName = function }
            return try MLModel(contentsOf: BundledModel.compiled(name), configuration: config)
        } catch {
            if error is BundledModel.ModelError { lock.withLock { missing = true } }
            throw LoadFailed(label: label)
        }
    }
}
