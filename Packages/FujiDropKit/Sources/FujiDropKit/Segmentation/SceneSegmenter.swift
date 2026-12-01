#if canImport(CoreML)
import CoreGraphics
import CoreML
import Foundation

/// The mask groups the scene model outputs. Order matches the model's "groups" metadata.
public enum SceneGroup: String, CaseIterable, Sendable, Identifiable {
    case sky, vegetation, flower, water, mountain, building, wall, window, ground, vehicle, animal, person
    public var id: String { rawValue }
}

/// Soft masks for one image: per group, the probability (0...1) that each cell belongs to it.
/// The grid is 1/8 of the model input (96×64 for a 3:2 landscape photo).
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

/// Runs the bundled scene model, EfficientViT-Seg B2 trained on ADE20K (Apache-2.0): sky,
/// vegetation, flowers, water, mountains (and hills), buildings, walls, windows, ground,
/// vehicles, animals and people. See tools/scene-segmentation for how the model is made.
///
/// The model is a Core ML multifunction package: one fixed-size function per aspect
/// (landscape 768×512, portrait 512×768, square 512×512) sharing one set of weights.
/// (A single model with enumerated input sizes crashed Core ML on load.)
/// Loading and predictions are synchronous: call from a background queue.
public final class SceneSegmenter: @unchecked Sendable {
    public enum SegmenterError: Error, LocalizedError {
        case modelMissing, badOutput
        /// The model returned NaN (an fp16 overflow or 0/0 on some compute unit).
        case notANumber

        public var errorDescription: String? {
            switch self {
            case .modelMissing: return "scene model missing"
            case .badOutput: return "scene model output has the wrong shape"
            case .notANumber: return "scene model returned NaN"
            }
        }
    }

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
        // Not the Neural Engine: on an iPhone 16 (A18) it returns wrong masks for this model (sky
        // 1% where the CPU and GPU, and the Mac's Neural Engine, find 35%), and it loads slower.
        // GPU: 36 ms a photo at 768×512, loaded in 0.25 s (Neural Engine 24 ms, 1.9 s). Debug builds can
        // compare the units with FUJIDROP_SCENE_PROBE (`debugProbe`).
        let s = try SceneSegmenter(computeUnits: .cpuAndGPU)
        sharedInstance = s
        return s
    }

    /// Loads the model and each of its functions in the background, so the masks don't wait on
    /// it. After an install or update, the GPU's first load compiles for this device (up to
    /// about 20 s on an iPhone 16); later loads take milliseconds.
    public static func warmUp() {
        DispatchQueue.global(qos: .utility).async {
            guard let segmenter = try? shared() else { return }
            for function in functions { _ = try? segmenter.model(for: function) }
        }
    }

    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var sharedInstance: SceneSegmenter?

    /// Loads the bundled model (`BundledModel`).
    init(computeUnits: MLComputeUnits) throws {
        do { compiledURL = try BundledModel.compiled("SceneMasksModel") } catch { throw SegmenterError.modelMissing }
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

    /// Loaded outside the lock: a first GPU load can take many seconds (`warmUp`), and a photo
    /// needing another function shouldn't wait on it. Two callers may load the same function
    /// once each; the first stored wins.
    private func model(for function: Function) throws -> MLModel {
        lock.lock()
        let cached = models[function.name]
        lock.unlock()
        if let cached { return cached }
        let m = try Self.loadFunction(function.name, at: compiledURL, computeUnits: computeUnits)
        lock.lock()
        defer { lock.unlock() }
        if let stored = models[function.name] { return stored }
        models[function.name] = m
        return m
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
        var finite = true
        array.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            for (g, group) in groups.enumerated() {
                var plane = [Float](repeating: 0, count: w * h)
                for y in 0..<h {
                    let row = g * strides[1] + y * strides[2]
                    for x in 0..<w {
                        let v = buffer[row + x * strides[3]]
                        finite = finite && v.isFinite
                        plane[y * w + x] = v
                    }
                }
                probabilities[group] = plane
            }
        }
        guard finite else { throw SegmenterError.notANumber }
        return SceneMasks(width: w, height: h, probabilities: probabilities, inferenceSeconds: seconds)
    }
}

#if DEBUG
import ImageIO
import UniformTypeIdentifiers
import os

extension SceneSegmenter {
    private static let probeLog = Logger(subsystem: "FujiDropKit", category: "scene-probe")

    /// Debug builds with FUJIDROP_SCENE_PROBE=1 in the environment: saves the picture the scene
    /// model sees to Documents/scene-input.png and logs each group's coverage per compute unit,
    /// to tell a different input from a device-specific Core ML result.
    /// With FUJIDROP_SCENE_PROBE=saved, probes the picture saved last time, at launch.
    public static func debugProbeSaved() {
        guard ProcessInfo.processInfo.environment["FUJIDROP_SCENE_PROBE"] == "saved" else { return }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("scene-input.png")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return probeLog.notice("scene probe: nothing saved") }
        DispatchQueue.global(qos: .userInitiated).async { probe(image) }
    }

    static func debugProbe(_ image: CGImage) {
        guard ProcessInfo.processInfo.environment["FUJIDROP_SCENE_PROBE"] == "1" else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("scene-input.png")
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
        probeLog.notice("scene probe: input \(image.width)x\(image.height) saved to \(url.path, privacy: .public)")
        probe(image)
    }

    private static func probe(_ image: CGImage) {
        for (name, units) in [("cpu", MLComputeUnits.cpuOnly), ("gpu", .cpuAndGPU), ("ne", .cpuAndNeuralEngine), ("all", .all)] {
            do {
                let t0 = Date()
                let segmenter = try SceneSegmenter(computeUnits: units)
                let load = Date().timeIntervalSince(t0)
                _ = try segmenter.segment(image)
                let times = try (0..<5).map { _ in try segmenter.segment(image).inferenceSeconds }.sorted()
                let masks = try segmenter.segment(image)
                let cover = masks.coverage.sorted { $0.key.rawValue < $1.key.rawValue }
                    .map { String(format: "%@ %.3f", $0.key.rawValue, $0.value) }.joined(separator: ", ")
                probeLog.notice("scene probe [\(name, privacy: .public)] load \(Int(load * 1000)) ms, median \(Int(times[2] * 1000)) ms: \(cover, privacy: .public)")
            } catch {
                probeLog.notice("scene probe [\(name, privacy: .public)] failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
#endif

/// `MLFeatureValue.ImageOption.cropAndScale` takes a `VNImageCropAndScaleOption` raw value.
/// Spelled out so this file doesn't need Vision.
private let VNImageCropAndScaleOptionScaleFill = NSNumber(value: 2)
#endif
