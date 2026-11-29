#if canImport(CoreML)
import CoreGraphics
import CoreML
import Foundation

/// The mask groups the scene model outputs. Order matches the model's "groups" metadata.
public enum SceneGroup: String, CaseIterable, Sendable, Identifiable {
    case sky, vegetation, water, terrain, building, ground, person
    public var id: String { rawValue }
}

/// Soft masks for one image: per group, the probability (0...1) that each cell belongs to it.
/// The grid is 1/4 of the model input (192×128 for a 3:2 landscape photo).
public struct SceneMasks: Sendable {
    public let width: Int
    public let height: Int
    /// Row-major, top row first.
    public let probabilities: [SceneGroup: [Float]]
    public let inferenceSeconds: Double

    /// Fraction of the image covered by each group (mean probability).
    public var coverage: [SceneGroup: Float] {
        probabilities.mapValues { $0.reduce(0, +) / Float(max($0.count, 1)) }
    }
}

/// Runs the bundled SegFormer-B0 (ADE20K) scene model: sky, vegetation, water, terrain,
/// buildings, ground and people. See tools/scene-segmentation for how the model is made.
///
/// The model is a Core ML multifunction package: one fixed-size function per aspect
/// (landscape 768×512, portrait 512×768, square 512×512) sharing one set of weights.
/// (A single model with enumerated input sizes crashed Core ML on load.)
/// Loading and predictions are synchronous: call from a background queue.
public final class SceneSegmenter: @unchecked Sendable {
    public enum SegmenterError: Error { case modelMissing, badOutput }

    public struct Function: Equatable, Sendable {
        public let name: String
        public let width: Int
        public let height: Int
    }

    public static let functions = [
        Function(name: "landscape", width: 768, height: 512),
        Function(name: "portrait", width: 512, height: 768),
        Function(name: "square", width: 512, height: 512),
    ]

    public let groups: [SceneGroup]

    private let compiledURL: URL
    private let computeUnits: MLComputeUnits
    private let lock = NSLock()
    /// Loaded functions by name; portrait and square load when first needed.
    private var models: [String: MLModel] = [:]

    /// One segmenter for the app, loaded on first use.
    public static func shared() throws -> SceneSegmenter {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        if let sharedInstance { return sharedInstance }
        let s = try SceneSegmenter(computeUnits: .all)
        sharedInstance = s
        return s
    }

    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var sharedInstance: SceneSegmenter?

    /// Loads the bundled model. Xcode compiles the package to `SceneMasksModel.mlmodelc` at build
    /// time; command-line SwiftPM copies the raw `.mlpackage`, which is compiled once on first use
    /// and cached in Caches.
    init(computeUnits: MLComputeUnits) throws {
        if let prebuilt = Bundle.module.url(forResource: "SceneMasksModel", withExtension: "mlmodelc") {
            compiledURL = prebuilt
        } else if let source = Bundle.module.url(forResource: "SceneMasksModel", withExtension: "mlpackage") {
            compiledURL = try Self.compiledModel(source)
        } else {
            throw SegmenterError.modelMissing
        }
        self.computeUnits = computeUnits
        let landscape = try Self.loadFunction("landscape", at: compiledURL, computeUnits: computeUnits)
        models["landscape"] = landscape
        let meta = landscape.modelDescription.metadata[.creatorDefinedKey] as? [String: String]
        if let json = meta?["groups"]?.data(using: .utf8),
           let names = try? JSONDecoder().decode([String].self, from: json) {
            groups = names.compactMap(SceneGroup.init(rawValue:))
            guard groups.count == names.count else { throw SegmenterError.badOutput }
        } else {
            groups = SceneGroup.allCases
        }
    }

    private static func loadFunction(_ name: String, at url: URL, computeUnits: MLComputeUnits) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        config.functionName = name
        return try MLModel(contentsOf: url, configuration: config)
    }

    private func model(for function: Function) throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let m = models[function.name] { return m }
        let m = try Self.loadFunction(function.name, at: compiledURL, computeUnits: computeUnits)
        models[function.name] = m
        return m
    }

    private static func compiledModel(_ source: URL) throws -> URL {
        let fm = FileManager.default
        // Key the cache on the manifest, which gets new item IDs on every conversion.
        let manifest = (try? Data(contentsOf: source.appendingPathComponent("Manifest.json"))) ?? Data()
        let key = manifest.reduce(UInt64(5381)) { ($0 &* 33) ^ UInt64($1) }
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let cached = caches.appendingPathComponent("SceneMasksModel-\(String(key, radix: 16)).mlmodelc")
        if fm.fileExists(atPath: cached.path) { return cached }
        let temp = try MLModel.compileModel(at: source)
        try? fm.removeItem(at: cached)
        try fm.createDirectory(at: caches, withIntermediateDirectories: true)
        try fm.moveItem(at: temp, to: cached)
        return cached
    }

    /// The function closest in aspect to an image.
    public static func function(for width: Int, _ height: Int) -> Function {
        let aspect = Double(width) / Double(max(height, 1))
        if aspect >= 1.25 { return functions[0] }
        if aspect <= 0.8 { return functions[1] }
        return functions[2]
    }

    public func segment(_ image: CGImage) throws -> SceneMasks {
        let function = Self.function(for: image.width, image.height)
        let model = try model(for: function)
        let input = try MLFeatureValue(cgImage: image, pixelsWide: function.width, pixelsHigh: function.height,
                                       pixelFormatType: kCVPixelFormatType_32BGRA,
                                       options: [.cropAndScale: VNImageCropAndScaleOptionScaleFill])
        let t0 = Date()
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": input]))
        let seconds = Date().timeIntervalSince(t0)
        guard let array = output.featureValue(for: "masks")?.multiArrayValue,
              array.shape.count == 4, array.dataType == .float32,
              array.shape[1].intValue == groups.count else { throw SegmenterError.badOutput }
        let h = array.shape[2].intValue, w = array.shape[3].intValue
        let strides = array.strides.map(\.intValue)
        var probabilities: [SceneGroup: [Float]] = [:]
        array.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            for (g, group) in groups.enumerated() {
                var plane = [Float](repeating: 0, count: w * h)
                for y in 0..<h {
                    let row = g * strides[1] + y * strides[2]
                    for x in 0..<w { plane[y * w + x] = buffer[row + x * strides[3]] }
                }
                probabilities[group] = plane
            }
        }
        return SceneMasks(width: w, height: h, probabilities: probabilities, inferenceSeconds: seconds)
    }
}

/// `MLFeatureValue.ImageOption.cropAndScale` takes a `VNImageCropAndScaleOption` raw value.
/// Spelled out so this file doesn't need Vision.
private let VNImageCropAndScaleOptionScaleFill = NSNumber(value: 2)
#endif
