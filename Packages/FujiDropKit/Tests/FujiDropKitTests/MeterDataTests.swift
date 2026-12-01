import CoreImage
@testable import FujiDropKit
import Vision
import XCTest

/// Data for designing Auto's matrix meter (`docs/AUTO-PLAN.md`): per owner's edit, a coarse
/// grid (`cells` on the long edge) of the linear decode's log luminance (stops from 0.18, at the
/// edit's base exposure and white balance: what a meter reads; exposure adds to it exactly) with
/// the masks on the same grid, Vision's scene labels, and the owner's exposure. Weightings are
/// then tried offline. Writes `build/auto-sheets/meter-data.json`. Needs FUJIDROP_SAMPLES=1.
final class MeterDataTests: XCTestCase {
    static let cells = 96

    func testDumpMeterData() throws {
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits and FUJIDROP_SAMPLES=1.") }
        var rows: [[String: Any]] = []
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let owner = try XCTUnwrap(AutoReference.edit(for: url))
            var base = EditSettings()
            base.baseExposure = owner.baseExposure
            (base.temperature, base.tint, base.noise) = (owner.temperature, owner.tint, owner.noise)
            let decoded = try EditRenderer.decode(source, settings: base, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
            let e = decoded.extent.integral
            let w = Int(e.width), h = Int(e.height)
            let k = Double(Self.cells) / Double(max(w, h))
            let gw = max(1, Int((Double(w) * k).rounded())), gh = max(1, Int((Double(h) * k).rounded()))
            func cell(_ x: Int, _ y: Int) -> Int { min(gh - 1, y * gh / h) * gw + min(gw - 1, x * gw / w) }

            let rgba = EditRenderer.rgbaFloats(decoded, bounds: e, colorSpace: EditRenderer.linearSRGB)
            var sum = [Double](repeating: 0, count: gw * gh), top = [Double](repeating: -12, count: gw * gh)
            var count = [Double](repeating: 0, count: gw * gh)
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let lum = 0.2126 * Double(rgba[i]) + 0.7152 * Double(rgba[i + 1]) + 0.0722 * Double(rgba[i + 2])
                    let stops = log2(max(lum, 0.18 / 4096) / 0.18)
                    let c = cell(x, y)
                    sum[c] += stops; count[c] += 1; top[c] = max(top[c], stops)
                }
            }
            let masks = try EditMasks.measure(source, baseExposure: owner.baseExposure)
            func grid(_ m: CIImage?) -> [Double] {
                guard let m else { return [Double](repeating: 0, count: gw * gh) }
                var px = [Float](repeating: 0, count: w * h)
                EditRenderer.context.render(m, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
                var g = [Double](repeating: 0, count: gw * gh)
                for y in 0..<h { for x in 0..<w { g[cell(x, y)] += Double(px[y * w + x]) } }
                return zip(g, count).map { $0 / max($1, 1) }
            }
            // Vision's scene labels, for the scene's key (snow, beach, night…).
            var labels: [String: Double] = [:]
            if let cg = EditRenderer.context.createCGImage(decoded, from: e, format: .RGBA8, colorSpace: SRGB.space) {
                let request = VNClassifyImageRequest()
                try? VNImageRequestHandler(cgImage: cg).perform([request])
                for o in request.results ?? [] where o.confidence > 0.1 { labels[o.identifier] = Double(o.confidence) }
            }
            rows.append([
                "sample": url.deletingPathExtension().lastPathComponent, "gw": gw, "gh": gh,
                "logY": zip(sum, count).map { $0 / max($1, 1) }, "maxLogY": top,
                "subject": grid(masks.subject?.subject), "person": grid(masks.people?.person),
                "skin": grid(masks.faces?.mask(.skin)), "sky": grid(masks.scene?.maps[.sky]),
                "labels": labels, "ownerExposure": owner.exposure,
                "ownerHighlights": owner.highlights, "ownerShadows": owner.shadows,
                "dr": source.dynamicRangeStops, "iso": source.iso ?? 0,
            ])
            print("\(url.lastPathComponent): \(gw)×\(gh), subject \(masks.subject != nil), sky \(masks.scene?.maps[.sky] != nil)")
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
            .write(to: FilmPathProbeTests.repoRoot.appendingPathComponent("build/auto-sheets/meter-data.json"))
    }
}
