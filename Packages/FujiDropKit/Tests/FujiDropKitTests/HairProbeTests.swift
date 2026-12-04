import CoreImage
@testable import FujiDropKit
import XCTest

/// Face Enhance's Hair on the samples: how bright the hair is without and with it, and which of
/// its parts (Texture, Clarity, Sharpening, Saturation) moves it, into `build/hair-probe/`.
/// Needs FUJIDROP_SAMPLES=1.
final class HairProbeTests: XCTestCase {
    static let longEdge = 1800.0

    func testHairBrightness() throws {
        var urls = AutoReference.rafs
        if let only = ProcessInfo.processInfo.environment["FUJIDROP_ONLY"] {
            let names = Set(only.split(separator: ",").map(String.init))
            urls = urls.filter { names.contains($0.deletingPathExtension().lastPathComponent) }
        }
        guard !urls.isEmpty else { throw XCTSkip("Set FUJIDROP_SAMPLES=1.") }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/hair-probe", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let lines = try AutoReference.eachPhoto(urls) { url -> String? in
            let source = try EditRenderer.Source(url: url)
            let name = url.deletingPathExtension().lastPathComponent
            let opened = EditSettings.unedited(source)
            let masks = try EditMasks.measure(source, baseExposure: opened.baseExposure)
            guard let faces = masks.faces, faces.mask(.hair) != nil else { return nil }
            var s = try AutoAdjust.solve(source, settings: opened).withRegions(masks).settings
            let scale = source.scale(forLongEdge: Self.longEdge)
            let decoded = try EditRenderer.decode(source, settings: s, scale: scale)
            let analysis = try EditAnalysis.analyze(source, settings: s)
            func render(_ hair: Double) -> (CIImage, CIImage) {
                s.faceHair = hair
                return EditRenderer.finishWithGuide(decoded, settings: s, analysis: analysis, masks: masks,
                                                    noiseISO: source.noiseISO, keepGuide: true)
            }
            let (p0, guide) = render(0)
            let e = p0.extent.integral
            let (w, h) = (Int(e.width), Int(e.height))
            guard let small = faces.mask(.hair) else { return nil }
            let maskImage = EditRenderer.upsample(small, guide: guide)
            var m = [Float](repeating: 0, count: w * h)
            EditRenderer.context.render(maskImage, toBitmap: &m, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
            let inside = m.indices.filter { m[$0] > 0.5 }
            guard inside.count > 200 else { return nil }
            func pixels(_ image: CIImage) -> [UInt8] {
                var px = [UInt8](repeating: 0, count: w * h * 4)
                EditRenderer.context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
                return px
            }
            let base = pixels(p0)
            let lumas0 = inside.map { AutoAdjust.Scene.luma(base, $0) }
            let median0 = percentile(lumas0, 0.5)
            /// Mean luma (0–100) and mean linear light (as luma 0–100) in the hair, and the
            /// share of hair pixels with a channel at 255.
            func stats(_ px: [UInt8]) -> String {
                let l = inside.map { Double(AutoAdjust.Scene.luma(px, $0)) }
                let lin = inside.map { i -> Double in
                    let c = (0..<3).map { SRGB.decode(Double(px[i * 4 + $0]) / 255) }
                    return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
                }
                let mean = l.reduce(0, +) / Double(l.count)
                let linMean = 100 * SRGB.encode(lin.reduce(0, +) / Double(lin.count))
                let clipped = inside.filter { i in (0..<3).contains { px[i * 4 + $0] == 255 } }.count
                // The change from off: in the hair's inside and along its edge, and on its light
                // and dark pixels (luma over / under 45 when off).
                func delta(_ pick: (Int) -> Bool) -> String {
                    let d = inside.filter(pick).map { Double(AutoAdjust.Scene.luma(px, $0)) - Double(AutoAdjust.Scene.luma(base, $0)) }
                    guard !d.isEmpty else { return "-" }
                    return String(format: "%+.1f (%.0f%% down >3, %.0f%% up >3)", d.reduce(0, +) / Double(d.count),
                                  100 * Double(d.filter { $0 < -3 }.count) / Double(d.count), 100 * Double(d.filter { $0 > 3 }.count) / Double(d.count))
                }
                return String(format: "mean %.1f, light %.1f, clipped %.1f%%", mean, linMean, 100 * Double(clipped) / Double(inside.count))
                    + "\n      inside " + delta { m[$0] > 0.97 } + ", edge " + delta { m[$0] <= 0.97 }
                    + "\n      light " + delta { AutoAdjust.Scene.luma(base, $0) >= 45 } + ", dark " + delta { AutoAdjust.Scene.luma(base, $0) < 45 }
            }
            var line = String(format: "%@: hair %.1f%% of frame, median luma %.0f, faceHair (Auto) %.2f\n  off: %@", name,
                              100 * Double(inside.count) / Double(w * h), median0, AutoRegionTuning.faceHair, stats(base))
            var images: [(String, CIImage)] = [("off", p0)]
            for v in [0.3, 1.0] {
                let p = render(v).0
                images.append((String(format: "hair%.0f", v * 100), p))
                line += String(format: "\n  hair %.0f: %@", v * 100, stats(pixels(p)))
            }
            // Each part alone at full, on the finished picture (an approximation of where Face
            // Enhance applies it).
            let t = DetailTuning.self
            let parts: [(String, EditSettings.MaskAdjustments, Double)] = [
                ("texture", .init(texture: t.hairTexture), 0), ("clarity", .init(clarity: t.hairClarity), 0),
                ("sharpening", .init(sharpening: t.hairSharpening), 0), ("saturation", .init(), t.hairSaturation),
            ]
            for (label, a, saturation) in parts {
                let linear = p0
                var adjusted = linear
                if a.usesDetail, let bands = EditRenderer.DetailBands(linear, using: [a], noiseLimit: 1) { adjusted = bands.apply(a, darkShare: t.hairDarkShare) }
                if saturation > 0 { adjusted = EditRenderer.colour(adjusted, warmth: 0, saturation: saturation, hue: 0) }
                let p = EditRenderer.blend(adjusted, over: linear, mask: maskImage)
                line += "\n  \(label) alone: \(stats(pixels(p)))"
            }
            // Crops of the hair, side by side.
            var box = CGRect.null
            for i in inside { box = box.union(CGRect(x: i % w, y: i / w, width: 1, height: 1)) }
            box = box.insetBy(dx: -box.width * 0.1, dy: -box.height * 0.1).intersection(CGRect(x: 0, y: 0, width: w, height: h))
            let crop = CGRect(x: e.minX + box.minX, y: e.maxY - box.maxY, width: box.width, height: box.height)
            var strip = CIImage.empty()
            for (k, (_, img)) in images.enumerated() {
                strip = img.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX + CGFloat(k) * (crop.width + 8),
                                                                                  y: -crop.minY)).composited(over: strip)
            }
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(strip, from: strip.extent, format: .RGBA8, colorSpace: SRGB.space))
            try AutoSheetTests.write(cg, to: out.appendingPathComponent("\(name)-hair-off-30-100.jpg"))
            return line
        }
        print(lines.compactMap { $0 }.joined(separator: "\n"))
    }
}
