import CoreImage
import Foundation
import Metal

/// Spike (docs/render-spike.md): what the film finish costs, by size and by feature, rendered
/// as a screen renderer would (into a Metal texture, from a decode held on the GPU) and as the
/// editor does today (into memory). Runs the same on the Mac (`swift test`) and the iPhone
/// (the Spike app). Blocking; minutes on a phone.
public enum RenderProfile {
    /// Long edges timed: the iPhone's preview, half of near-fullscreen 4K (a drag), 4K, a
    /// full X-T1 frame.
    public static let longEdges: [Double] = [1500, 1800, 3600, 4896]

    /// Each feature on its own over the Standard stock with nothing else, then all together.
    static func features(_ base: EditSettings) -> [(String, EditSettings)] {
        func with(_ change: (inout EditSettings) -> Void) -> EditSettings { var s = base; change(&s); return s }
        let all = with {
            $0.highlights = -0.4; $0.shadows = 0.3; $0.dehaze = 0.2
            $0.texture = 0.3; $0.clarity = 0.3; $0.sharpening = 0.3
            $0.halation = 0.4; $0.grain = 0.3; $0.vignette = -0.2; $0.straighten = 2
            $0.stock = "classic"
        }
        return [
            ("Standard, nothing else", base),
            ("another stock (Classic)", with { $0.stock = "classic" }),
            ("Highlights/Shadows", with { $0.highlights = -0.4; $0.shadows = 0.3 }),
            ("Dehaze", with { $0.dehaze = 0.2 }),
            ("Texture", with { $0.texture = 0.3 }),
            ("Clarity", with { $0.clarity = 0.3 }),
            ("Sharpening", with { $0.sharpening = 0.3 }),
            ("Halation", with { $0.halation = 0.4 }),
            ("Grain", with { $0.grain = 0.3 }),
            ("Vignette", with { $0.vignette = -0.2 }),
            ("Straighten", with { $0.straighten = 2 }),
            ("all of the above", all),
        ]
    }

    /// Runs the profile on `raw`, reporting each line as it's measured. `longEdges` bigger than
    /// the photo are skipped.
    public static func run(raw: URL, longEdges: [Double] = longEdges, featureEdges: Set<Double> = [1500, 3600],
                           log: (String) -> Void) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            log("No Metal device"); return
        }
        let context = EditRenderer.context
        let source = try EditRenderer.Source(url: raw)
        var base = EditSettings.unedited(source)
        if base.needsBaseExposure { base.baseExposure = source.filmBaseExposure; base.needsBaseExposure = false }
        log("\(raw.lastPathComponent): \(Int(source.size.width))×\(Int(source.size.height))")

        var t0 = Date()
        let analysis = try EditAnalysis.analyze(source, settings: base)
        log(ms("analysis (decode at \(Int(EditAnalysis.decodeLongEdge)) px + measure)", since: t0))

        /// Renders `image` into `texture` and waits for the GPU.
        func draw(_ image: CIImage, into texture: MTLTexture) throws {
            guard let buffer = queue.makeCommandBuffer() else { return }
            let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: buffer)
            destination.colorSpace = EditRenderer.displayP3
            try context.startTask(toRender: image, to: destination)
            buffer.commit()
            buffer.waitUntilCompleted()
        }
        func texture(_ format: MTLPixelFormat, _ size: CGSize) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: Int(size.width),
                                                             height: Int(size.height), mipmapped: false)
            d.usage = [.renderTarget, .shaderRead, .shaderWrite]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }

        let long = max(source.size.width, source.size.height)
        for edge in longEdges where edge <= long + 1 {
            let scale = source.scale(forLongEdge: edge)
            // The decode, held on the GPU as a screen renderer would hold it.
            t0 = Date()
            let decoded = try EditRenderer.decode(source, settings: base, scale: scale)
            guard let held = texture(.rgba16Float, decoded.extent.size), let out = texture(.bgra8Unorm, decoded.extent.size)
            else { log("No texture at \(Int(edge))"); continue }
            let buffer = queue.makeCommandBuffer()!
            let destination = CIRenderDestination(mtlTexture: held, commandBuffer: buffer)
            destination.colorSpace = EditRenderer.linearSRGB
            try context.startTask(toRender: decoded.transformed(by: .init(translationX: -decoded.extent.minX, y: -decoded.extent.minY)),
                                  to: destination)
            buffer.commit()
            buffer.waitUntilCompleted()
            let mp = decoded.extent.width * decoded.extent.height / 1e6
            log(String(format: "— %d px (%.1f MP) —", Int(edge), mp))
            log(ms("decode, into a GPU texture", since: t0))
            guard let image = CIImage(mtlTexture: held, options: [.colorSpace: EditRenderer.linearSRGB]) else { continue }

            let cases = featureEdges.contains(edge) ? features(base) : features(base).filter { $0.0.hasPrefix("Standard") || $0.0.hasPrefix("all") }
            for (label, settings) in cases {
                // Contrast nudged each time, so each pass is a change, as a slider's would be.
                var nudge = 0.0
                func next() -> CIImage {
                    nudge += 0.001
                    var s = settings
                    s.contrast += nudge
                    return EditRenderer.finish(image, settings: s, analysis: analysis, noiseISO: source.noiseISO)
                }
                let toTexture = try best { try draw(next(), into: out) }
                var line = String(format: "%@: %.0f ms to a texture", label, toTexture)
                if label.hasPrefix("Standard") || label.hasPrefix("all") {
                    // Today's path: the finished picture read back into memory.
                    let w = Int(image.extent.width), h = Int(image.extent.height)
                    var bitmap = [UInt8](repeating: 0, count: w * h * 4)
                    let toMemory = best {
                        let finished = next()
                        context.render(finished, toBitmap: &bitmap, rowBytes: w * 4, bounds: finished.extent,
                                       format: .RGBA8, colorSpace: EditRenderer.displayP3)
                    }
                    line += String(format: ", %.0f ms into memory", toMemory)
                }
                log(line)
            }
        }
    }

    /// Texture, Clarity and Sharpening under each option (`DetailTuning.holdPicture`, `.guidedStep`,
    /// the context's `memoryTarget`), GPU render time only, middle of five. Restores the tuning.
    public static func sweepDetail(raw: URL, longEdges: [Double] = [1500, 3600], log: (String) -> Void) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return log("No Metal device") }
        let source = try EditRenderer.Source(url: raw)
        var base = EditSettings.unedited(source)
        if base.needsBaseExposure { base.baseExposure = source.filmBaseExposure; base.needsBaseExposure = false }
        let (savedHold, savedStep) = (DetailTuning.holdPicture, DetailTuning.guidedStep)
        defer { (DetailTuning.holdPicture, DetailTuning.guidedStep) = (savedHold, savedStep) }
        func context(_ target: Int?) -> CIContext {
            var options: [CIContextOption: Any] = [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh]
            if let target { options[.memoryTarget] = target }
            return CIContext(mtlDevice: device, options: options)
        }
        let plain = context(nil), mb256 = context(256_000_000), mb512 = context(512_000_000), gb = context(1_000_000_000)
        let options: [(String, CIContext, Double?, Bool)] = [
            ("today", plain, nil, false), ("hold", plain, nil, true), ("hold+step4", plain, 4, true),
            ("256MB+hold+step4", mb256, 4, true), ("512MB+hold+step4", mb512, 4, true), ("1GB+hold+step4", gb, 4, true),
        ]
        let cases: [(String, (inout EditSettings) -> Void)] = [
            ("Standard", { _ in }), ("Sharpening", { $0.sharpening = 0.6 }), ("Texture", { $0.texture = 0.6 }),
            ("Clarity", { $0.clarity = 0.6 }), ("Tex+Cla+Sharp", { $0.texture = 0.3; $0.clarity = 0.3; $0.sharpening = 0.3 }),
        ]
        let long = max(source.size.width, source.size.height)
        for edge in longEdges where edge <= long + 1 {
            let d = try EditRenderer.decode(source, settings: base, scale: source.scale(forLongEdge: edge))
            guard let cg = EditRenderer.context.createCGImage(d, from: d.extent, format: .RGBAh, colorSpace: EditRenderer.linearSRGB)
            else { continue }
            let held = CIImage(cgImage: cg)
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(held.extent.width),
                                                                height: Int(held.extent.height), mipmapped: false)
            desc.usage = [.renderTarget, .shaderWrite]
            desc.storageMode = .private
            guard let texture = device.makeTexture(descriptor: desc) else { continue }
            log(String(format: "— %d px —", Int(edge)))
            for (name, change) in cases {
                var s = base
                change(&s)
                var line = name
                for (label, ctx, step, hold) in options {
                    (DetailTuning.guidedStep, DetailTuning.holdPicture) = (step, hold)
                    var nudge = 0.0
                    func once() throws -> Double {
                        nudge += 0.001
                        var v = s
                        v.contrast += nudge
                        let image = EditRenderer.finish(held, settings: v, noiseISO: source.noiseISO)
                        let t0 = Date()
                        guard let buffer = queue.makeCommandBuffer() else { return .nan }
                        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: buffer)
                        destination.colorSpace = EditRenderer.displayP3
                        try ctx.startTask(toRender: image, to: destination)
                        buffer.commit()
                        buffer.waitUntilCompleted()
                        return Date().timeIntervalSince(t0) * 1000
                    }
                    _ = try once()
                    _ = try once()
                    let times = try (0..<5).map { _ in try once() }.sorted()
                    line += String(format: " | %@ %.1f", label, times[2])
                }
                log(line)
            }
        }
    }

    /// The fastest of three timed runs, after one to warm up.
    private static func best(_ work: () throws -> Void) rethrows -> Double {
        try work()
        var fastest = Double.infinity
        for _ in 0..<3 {
            let t0 = Date()
            try work()
            fastest = min(fastest, Date().timeIntervalSince(t0))
        }
        return fastest * 1000
    }

    private static func ms(_ label: String, since t0: Date) -> String {
        String(format: "%@: %.0f ms", label, Date().timeIntervalSince(t0) * 1000)
    }
}
