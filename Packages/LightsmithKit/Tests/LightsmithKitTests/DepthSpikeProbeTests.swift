import CoreImage
import CoreML
import CoreVideo
@testable import LightsmithKit
import XCTest

/// Depth spike (docs/depth-spike.md): Depth Anything V2 Small (Apple's Core ML conversions, in
/// DEPTH_MODELS) on RAFs as the app decodes them (LIGHTSMITH_TEST_RAF, comma-separated). Times each
/// variant on each compute unit (the first photo), and writes per photo into LIGHTSMITH_OUT, at 1500
/// px: the guide, the depth, Lens Blur's defocus map now, and a blur map from depth (the distance
/// in depth from the Subject, scaled by the defocus map's readings).
final class DepthSpikeProbeTests: XCTestCase {
    static let inputSize = (w: 518, h: 392)
    /// No colour management: the guide's values are already sRGB-encoded, the depth's plain.
    private let raw = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    func testDepth() throws {
        let env = ProcessInfo.processInfo.environment
        guard let rafs = env["LIGHTSMITH_TEST_RAF"], let models = env["DEPTH_MODELS"], let out = env["LIGHTSMITH_OUT"] else {
            throw XCTSkip("Set LIGHTSMITH_TEST_RAF, DEPTH_MODELS, LIGHTSMITH_OUT.")
        }
        let dir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let paths = rafs.split(separator: ",").map(String.init)
        let variants = (env["DEPTH_VARIANTS"] ?? "F16,F16P6,F16INT8").split(separator: ",").map(String.init)
        var compiled: [String: URL] = [:]
        for v in variants {
            let t0 = Date()
            compiled[v] = try MLModel.compileModel(at: URL(fileURLWithPath: models).appendingPathComponent("DepthAnythingV2Small\(v).mlpackage"))
            print(String(format: "DEPTH compile %@: %.2f s", v, Date().timeIntervalSince(t0)))
        }

        var timed = false
        for path in paths {
            let source = try EditRenderer.Source(url: URL(fileURLWithPath: path))
            let name = source.url.deletingPathExtension().lastPathComponent
            let s = EditSettings.unedited(source)
            let light = try EditRenderer.decodeLinear(source, settings: s)
            let full = EditRenderer.maskGuide(light)
            let k = 1500 / Double(max(full.extent.width, full.extent.height))
            let guide = shrunk(full, k).insertingIntermediate(cache: false)
            let masks = try EditMasks.measure(source)
            let input = try pixelBuffer(guide)

            if !timed {
                timed = true
                for v in variants {
                    for (unitName, units) in [("ANE", MLComputeUnits.cpuAndNeuralEngine), ("GPU", .cpuAndGPU), ("CPU", .cpuOnly)] {
                        let config = MLModelConfiguration()
                        config.computeUnits = units
                        let t0 = Date()
                        let model = try MLModel(contentsOf: compiled[v]!, configuration: config)
                        let load = Date().timeIntervalSince(t0)
                        let feature = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)])
                        let t1 = Date()
                        _ = try model.prediction(from: feature)
                        let first = Date().timeIntervalSince(t1)
                        var times: [Double] = []
                        for _ in 0..<10 {
                            let t = Date()
                            _ = try model.prediction(from: feature)
                            times.append(Date().timeIntervalSince(t))
                        }
                        times.sort()
                        print(String(format: "DEPTH %@ %@: load %.0f ms, first %.0f ms, median %.1f ms", v, unitName,
                                     load * 1000, first * 1000, times[5] * 1000))
                    }
                }
            }

            // The depth (F16 on the Neural Engine), over the guide.
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            let model = try MLModel(contentsOf: compiled[variants[0]]!, configuration: config)
            let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)]))
            let depthBuffer = try XCTUnwrap(result.featureValue(for: "depth")?.imageBufferValue)
            let small = CIImage(cvPixelBuffer: depthBuffer, options: [.colorSpace: NSNull()])
            let depth = placed(small, over: guide.extent)
            // The same depth laid over the guide along its edges, as the masks are (`upsample`).
            if env["DEPTH_EDGES"] != nil {
                var turned = small
                if guide.extent.height > guide.extent.width { turned = turned.oriented(.left) }
                let t = turned.extent
                turned = turned.transformed(by: CGAffineTransform(translationX: -t.minX, y: -t.minY))
                let followed = EditRenderer.upsample(turned, guide: guide)
                try write(followed, dir.appendingPathComponent("\(name)-5-depth-followed.png"))
                try write(depth, dir.appendingPathComponent("\(name)-5-depth-plain.png"))
            }
            let e = guide.extent
            let w = Int(e.width), h = Int(e.height)
            func values(_ i: CIImage) -> [Float] {
                let px = EditRenderer.rgbaFloats(i, bounds: e, colorSpace: nil)
                return (0..<(w * h)).map { px[$0 * 4] }
            }
            var d = values(depth)
            let lo = d.min() ?? 0, hi = d.max() ?? 1
            d = d.map { ($0 - lo) / max(hi - lo, 1e-6) }
            let sigma = values(LensBlur.defocus(masks: masks, guide: guide))
            let matte = masks.mattedSubject ?? masks.subject?.subject
            let subject = matte.map { values(shrunkTo($0, e)) }

            // The focus plane: the Subject's median depth (the nearest third without one).
            let inSubject = subject.map { m in (0..<d.count).filter { m[$0] > 0.5 }.map { d[$0] } } ?? []
            let focus = median(inSubject.isEmpty ? Array(d.sorted().suffix(d.count / 3)) : inSubject)
            let delta = d.map { abs($0 - focus) }
            // Scale: σ per unit of depth away, from the defocus map outside the subject where the
            // depth is well away from the focus plane.
            let ratios = (0..<d.count).filter { (subject?[$0] ?? 0) < 0.2 && delta[$0] > 0.15 }.map { sigma[$0] / delta[$0] }
            let scale = median(ratios)
            let fromDepth = delta.map { min($0 * scale, 1) }
            let agree = (0..<d.count).filter { (subject?[$0] ?? 0) < 0.2 }
            print(String(format: "DEPTH %@: focus %.3f (subject %d px), scale %.2f (σ px at 1500 per depth: %.1f), map vs depth: mean |diff| %.3f outside the subject",
                         name, focus, inSubject.count, scale, scale * DefocusMap.sigmaMax,
                         agree.map { abs(sigma[$0] - fromDepth[$0]) }.reduce(0, +) / Float(max(agree.count, 1))))

            let full8 = Float(LensBlur.shownFull / Double(DefocusMap.sigmaMax))
            // The app's: the depth as the bake measures it, Lens Blur's map from it, and Lens Blur
            // at 1 over the whole frame on the picture.
            if env["DEPTH_APP"] != nil {
                var withDepth = masks
                withDepth.depth = try DepthEstimation.depth(of: guide)
                let small = shrunk(light, k)
                let map = LensBlur.defocus(masks: withDepth, guide: guide)
                try write(map.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: CGFloat(1 / full8), y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: CGFloat(1 / full8), y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: CGFloat(1 / full8), y: 0, z: 0, w: 0),
                ]).applyingFilter("CIColorClamp"), dir.appendingPathComponent("\(name)-6-app-map.png"))
                var lensBlur = s
                lensBlur.lensBlur = 1
                let resolver = EditRenderer.MaskResolver(masks: withDepth, guide: guide)
                let blurred = LensBlur.apply(small, settings: lensBlur, layers: resolver, masks: withDepth, guide: guide)
                try write(EditRenderer.maskGuide(blurred), dir.appendingPathComponent("\(name)-7-lens-blur.png"))
            }

            // Pictures: shown as Show Blur Map shows them (the map at 8 px full), side by side.
            try write(guide, dir.appendingPathComponent("\(name)-1-guide.png"))
            try write(EditRenderer.lumaImage(d, width: w, height: h), dir.appendingPathComponent("\(name)-2-depth.png"))
            try write(EditRenderer.lumaImage(sigma.map { min($0 / full8, 1) }, width: w, height: h), dir.appendingPathComponent("\(name)-3-defocus-now.png"))
            try write(EditRenderer.lumaImage(fromDepth.map { min($0 / full8, 1) }, width: w, height: h), dir.appendingPathComponent("\(name)-4-from-depth.png"))
        }
    }

    private func median(_ v: [Float]) -> Float {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[s.count / 2]
    }

    private func shrunk(_ image: CIImage, _ k: Double) -> CIImage {
        let e = image.extent
        return image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            .cropped(to: CGRect(x: 0, y: 0, width: (e.width * k).rounded(), height: (e.height * k).rounded()))
    }

    /// `image` stretched over `e`.
    private func shrunkTo(_ image: CIImage, _ e: CGRect) -> CIImage {
        let m = image.extent
        return image.transformed(by: CGAffineTransform(translationX: -m.minX, y: -m.minY))
            .transformed(by: CGAffineTransform(scaleX: e.width / m.width, y: e.height / m.height))
            .clampedToExtent().cropped(to: e)
    }

    /// The guide in the model's input: turned to landscape if it's portrait, stretched to 518 × 392.
    private func pixelBuffer(_ guide: CIImage) throws -> CVPixelBuffer {
        let e = guide.extent
        var image = guide
        if e.height > e.width { image = image.oriented(.right) }
        let r = image.extent
        image = image.transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(Self.inputSize.w) / r.width, y: CGFloat(Self.inputSize.h) / r.height))
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Self.inputSize.w, Self.inputSize.h, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let b = try XCTUnwrap(buffer)
        raw.render(image, to: b, bounds: CGRect(x: 0, y: 0, width: Self.inputSize.w, height: Self.inputSize.h), colorSpace: nil)
        return b
    }

    /// The depth back over the guide: turned back if the guide's portrait, stretched over `e`.
    private func placed(_ depth: CIImage, over e: CGRect) -> CIImage {
        var image = depth
        if e.height > e.width { image = image.oriented(.left) }
        return shrunkTo(image, e)
    }

    private func write(_ image: CIImage, _ url: URL) throws {
        try raw.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }
}
