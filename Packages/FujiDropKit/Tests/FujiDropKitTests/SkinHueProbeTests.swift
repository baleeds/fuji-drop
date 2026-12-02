@testable import FujiDropKit
import CoreImage
import XCTest

/// A4's skin-tone line on the owner's portraits (`docs/AUTO-PLAN.md`, white balance): skin hue
/// as shot and in the owner's edit, as the vectorscope shows it. Needs FUJIDROP_SAMPLES=1.
final class SkinHueProbeTests: XCTestCase {
    /// Skin hue on the vectorscope (Rec.709 CbCr, degrees from +Cb; the skin line at 123°, yellow
    /// is the larger angle): chroma-weighted median and 95th percentile toward yellow.
    static func hue(_ scene: AutoAdjust.Scene, _ v: AutoAdjust.Values) -> (median: Double, edge: Double, n: Int)? {
        let pic = AutoAdjust.Scene.picture(scene.decoded, base: scene.base, source: scene.source, analysis: scene.analysis, v)
        let (w, h) = (scene.width, scene.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(pic, toBitmap: &px, rowBytes: w * 4, bounds: scene.decoded.extent.integral, format: .RGBA8, colorSpace: SRGB.space)
        var samples: [(Double, Double)] = []
        for box in scene.faces {
            for i in AutoAdjust.Scene.skinIndices(in: box, grid: scene.skin, width: w, height: h) {
                let r = Double(px[i * 4]) / 255, g = Double(px[i * 4 + 1]) / 255, b = Double(px[i * 4 + 2]) / 255
                let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
                guard y > 0.15, y < 0.9 else { continue }
                let cb = (b - y) / 1.8556, cr = (r - y) / 1.5748
                let c = (cb * cb + cr * cr).squareRoot()
                guard c > 0.01 else { continue }
                var a = atan2(cr, cb) * 180 / .pi; if a < 0 { a += 360 }
                samples.append((a, c))
            }
        }
        guard samples.count > 30 else { return nil }
        let s = samples.sorted { $0.0 < $1.0 }; let total = s.reduce(0) { $0 + $1.1 }
        func pct(_ q: Double) -> Double { var acc = 0.0; for x in s { acc += x.1; if acc >= q * total { return x.0 } }; return s.last!.0 }
        return (pct(0.5), pct(0.95), s.count)
    }

    func testSkinHue() throws {
        let labels = try SceneRuleTests.labels()
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        let lines = try AutoReference.eachPhoto(urls) { url -> String? in
            let owner = AutoReference.edit(for: url)!
            let source = try EditRenderer.Source(url: url)
            var shot = owner; (shot.temperature, shot.tint) = (nil, nil)
            let a = try AutoAdjust.Scene(source, settings: shot), o = try AutoAdjust.Scene(source, settings: owner)
            var va = AutoAdjust.Values(owner); (va.temperature, va.tint) = (nil, nil)
            guard !o.faces.isEmpty, let hs = Self.hue(a, va), let ho = Self.hue(o, AutoAdjust.Values(owner)) else { return nil }
            let name = url.deletingPathExtension().lastPathComponent
            return String(format: "HUE %@ %-10@ as shot: median %5.1f edge %5.1f | owner: median %5.1f edge %5.1f | %d px",
                          name, (labels[name] ?? []).map(\.rawValue).joined(separator: "+") as NSString, hs.median, hs.edge, ho.median, ho.edge, ho.n)
        }
        lines.compactMap { $0 }.sorted().forEach { print($0) }
    }
}
