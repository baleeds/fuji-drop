import CoreGraphics
import CoreML
import Foundation

/// A Core ML model shipped in the kit's Resources. Xcode compiles `<name>.mlpackage` to
/// `<name>.mlmodelc` at build time; command-line SwiftPM copies the raw `.mlpackage`, which is
/// compiled once on first use and cached in Caches.
enum BundledModel {
    enum ModelError: Error { case missing(String) }

    /// The compiled model's URL.
    static func compiled(_ name: String) throws -> URL {
        if let prebuilt = Bundle.module.url(forResource: name, withExtension: "mlmodelc") { return prebuilt }
        guard let source = Bundle.module.url(forResource: name, withExtension: "mlpackage") else {
            throw ModelError.missing(name)
        }
        let fm = FileManager.default
        // Key the cache on the manifest, which gets new item IDs on every conversion.
        let manifest = (try? Data(contentsOf: source.appendingPathComponent("Manifest.json"))) ?? Data()
        let key = manifest.reduce(UInt64(5381)) { ($0 &* 33) ^ UInt64($1) }
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let cached = caches.appendingPathComponent("\(name)-\(String(key, radix: 16)).mlmodelc")
        if fm.fileExists(atPath: cached.path) { return cached }
        let temp = try MLModel.compileModel(at: source)
        try? fm.removeItem(at: cached)
        try fm.createDirectory(at: caches, withIntermediateDirectories: true)
        try fm.moveItem(at: temp, to: cached)
        return cached
    }

    /// A fingerprint of the bundled model `name` (its manifest, or a compiled model's metadata):
    /// changes when the model is replaced, for keying saved measurements (`MeasurementKey`).
    static func fingerprint(_ name: String) -> String {
        var files: [URL] = []
        if let compiled = Bundle.module.url(forResource: name, withExtension: "mlmodelc") {
            files = ["coremldata.bin", "metadata.json", "model.mil"].map { compiled.appendingPathComponent($0) }
        } else if let package = Bundle.module.url(forResource: name, withExtension: "mlpackage") {
            files = [package.appendingPathComponent("Manifest.json")]
        }
        let key = files.compactMap { try? Data(contentsOf: $0) }.reduce(UInt64(5381)) { h, data in
            data.reduce(h) { ($0 &* 33) ^ UInt64($1) }
        }
        return "\(name)-\(String(key, radix: 16))"
    }

    static func load(_ name: String, computeUnits: MLComputeUnits = .all, function: String? = nil) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        if let function { config.functionName = function }
        return try MLModel(contentsOf: compiled(name), configuration: config)
    }

    /// `image` as the model's "image" input, scaled to its size.
    static func input(_ image: CGImage, for model: MLModel) throws -> MLFeatureProvider {
        guard let constraint = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint else {
            throw ModelError.missing("image input")
        }
        let value = try MLFeatureValue(cgImage: image, constraint: constraint, options: nil)
        return try MLDictionaryFeatureProvider(dictionary: ["image": value])
    }
}
