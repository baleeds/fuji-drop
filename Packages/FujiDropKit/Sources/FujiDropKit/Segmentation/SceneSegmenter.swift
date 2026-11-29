#if canImport(CoreML)
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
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

    /// The low-resolution mask as an 8-bit grayscale image (white = group).
    public func cgMask(_ group: SceneGroup) -> CGImage? {
        guard let p = probabilities[group] else { return nil }
        let bytes = p.map { UInt8(max(0, min(1, $0)) * 255 + 0.5) }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The mask scaled to `guide`'s size with plain bilinear interpolation (soft edges).
    public func bilinearMask(_ group: SceneGroup, fitting guide: CIImage) -> CIImage? {
        guard let cg = cgMask(group) else { return nil }
        let small = CIImage(cgImage: cg)
        let e = guide.extent
        return small.samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: e.width / CGFloat(width), y: e.height / CGFloat(height)))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            .cropped(to: e)
    }

    /// The mask upsampled to `guide`'s size, following the photo's edges
    /// (`CIEdgePreserveUpsampleFilter`), so tree lines and rooftops stay crisp.
    public func refinedMask(_ group: SceneGroup, guide: CIImage,
                            spatialSigma: Float = 5, lumaSigma: Float = 0.15) -> CIImage? {
        guard let cg = cgMask(group) else { return nil }
        let filter = CIFilter.edgePreserveUpsample()
        filter.inputImage = guide
        filter.smallImage = CIImage(cgImage: cg)
        filter.spatialSigma = spatialSigma
        filter.lumaSigma = lumaSigma
        return filter.outputImage?.cropped(to: guide.extent)
    }
}

/// Runs the bundled SegFormer-B0 (ADE20K) scene model: sky, vegetation, water, terrain,
/// buildings, ground and people. See tools/scene-segmentation for how the model is made.
///
/// The model is a Core ML multifunction package: one fixed-size function per aspect
/// (landscape 768×512, portrait 512×768, square 512×512) sharing one set of weights.
/// (A single model with enumerated input sizes crashed Core ML on load.)
/// Predictions are synchronous: call from a background queue.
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
    /// Compile (first run only) plus loading the landscape function.
    public let loadSeconds: Double

    private let compiledURL: URL
    private let computeUnits: MLComputeUnits
    private let lock = NSLock()
    private var models: [String: MLModel] = [:]

    /// The landscape function's model.
    public var model: MLModel { models["landscape"]! }

    /// Optional step log (tests set it to see where a load fails).
    nonisolated(unsafe) public static var trace: ((String) -> Void)?

    private init(compiledURL: URL, computeUnits: MLComputeUnits, t0: Date) throws {
        self.compiledURL = compiledURL
        self.computeUnits = computeUnits
        let landscape = try Self.loadFunction("landscape", at: compiledURL, computeUnits: computeUnits)
        models["landscape"] = landscape
        loadSeconds = Date().timeIntervalSince(t0)
        let meta = landscape.modelDescription.metadata[.creatorDefinedKey] as? [String: String]
        if let json = meta?["groups"]?.data(using: .utf8),
           let names = try? JSONDecoder().decode([String].self, from: json) {
            groups = names.compactMap(SceneGroup.init(rawValue:))
            guard groups.count == names.count else { throw SegmenterError.badOutput }
        } else {
            groups = SceneGroup.allCases
        }
    }

    /// Loads the bundled model. Xcode compiles the package to `SceneMasksModel.mlmodelc` at build
    /// time; command-line SwiftPM copies the raw `.mlpackage`, which is compiled once on first use
    /// and cached in Caches. Runs on its own thread, off the cooperative pool.
    public static func load(computeUnits: MLComputeUnits = .all) async throws -> SceneSegmenter {
        try await onLargeStack { try loadSync(computeUnits: computeUnits) }
    }

    /// One segmenter for the app, loaded on first use. Blocking: call from a background queue.
    public static func shared() throws -> SceneSegmenter {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        if let sharedInstance { return sharedInstance }
        let s = try loadSync(computeUnits: .all)
        sharedInstance = s
        return s
    }

    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var sharedInstance: SceneSegmenter?

    private static func loadSync(computeUnits: MLComputeUnits) throws -> SceneSegmenter {
        let t0 = Date()
        let compiled: URL
        if let prebuilt = Bundle.module.url(forResource: "SceneMasksModel", withExtension: "mlmodelc") {
            trace?("using prebuilt \(prebuilt.lastPathComponent)")
            compiled = prebuilt
        } else if let source = Bundle.module.url(forResource: "SceneMasksModel", withExtension: "mlpackage") {
            compiled = try compiledModel(source)
        } else {
            throw SegmenterError.modelMissing
        }
        return try SceneSegmenter(compiledURL: compiled, computeUnits: computeUnits, t0: t0)
    }

    private static func loadFunction(_ name: String, at url: URL, computeUnits: MLComputeUnits) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        config.functionName = name
        trace?("loading function \(name)")
        let model = try MLModel(contentsOf: url, configuration: config)
        trace?("loaded function \(name)")
        return model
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
        if fm.fileExists(atPath: cached.path) {
            trace?("using cached \(cached.lastPathComponent)")
            return cached
        }
        trace?("compiling \(source.lastPathComponent)")
        let temp = try MLModel.compileModel(at: source)
        try? fm.removeItem(at: cached)
        try fm.createDirectory(at: caches, withIntermediateDirectories: true)
        try fm.moveItem(at: temp, to: cached)
        return cached
    }

    /// Runs `work` on a new thread with a 16 MB stack.
    static func onLargeStack<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            let thread = Thread { cont.resume(with: Result { try work() }) }
            thread.stackSize = 16 << 20
            thread.start()
        }
    }

    /// The function closest in aspect to an image.
    public static func function(for width: Int, _ height: Int) -> Function {
        let aspect = Double(width) / Double(max(height, 1))
        if aspect >= 1.25 { return functions[0] }
        if aspect <= 0.8 { return functions[1] }
        return functions[2]
    }

    /// Model input size for an image: 768×512, 512×768 or 512×512, closest in aspect.
    public static func inputSize(for width: Int, _ height: Int) -> (width: Int, height: Int) {
        let f = function(for: width, height)
        return (f.width, f.height)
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
