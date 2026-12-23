import CoreImage
import XCTest
@testable import LightsmithKit

/// What area tone reads on the samples (Dec 21): its middle and dark areas, the depth through
/// the stock's curve and the slope it solves, beside what `tools/area-stats.py` reads on the
/// picture. LIGHTSMITH_ONLY picks photos; needs LIGHTSMITH_SAMPLES=1.
final class AreaToneProbeTests: XCTestCase {
    func testWhatItReads() throws {
        let urls = WhiteBalancePairsTests.photoURLs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.") }
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let masks = try EditMasks.measure(source)
            guard let s = try IPhoneBrightness.variants(source, masks: masks).first(where: { $0.name == "auto" })?.settings else { continue }
            let stock = try XCTUnwrap(StockLibrary.stock(s.stock) ?? StockLibrary.standard)
            let light = try EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: 1024))
            let picture = AreaTone.Picture(stock: stock, standard: StockLibrary.standard, amount: s.stockAmount,
                                           exposure: s.baseExposure + s.exposure, contrast: s.contrast)
            let g = AreaTone.grid(AreaTone.Levels(light), picture: picture, shadows: 0, solving: true)
            let out = AreaTone.outputCurve(picture)
            print(String(format: "AREA %@ stock %@ pivot %+.2f dark %+.2f light depth %.2f picture depth %.2f slope %.2f",
                         url.deletingPathExtension().lastPathComponent, s.stock, g.pivot, g.darks, g.pivot - g.darks,
                         out(g.pivot) - out(g.darks), g.slope))
        }
    }

    /// What Contrast has to work with (Dec 21): each sample's spread in light (its area map's
    /// p5 and p95 at Auto's exposure, Shadows and Highlights off) and the picture's at each
    /// Contrast, through the stock's curve. Writes build/auto-data/contrast-probe.json.
    func testSpreadByContrast() throws {
        let urls = WhiteBalancePairsTests.photoURLs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.") }
        let contrasts = stride(from: -1.0, through: 1.0, by: 0.1).map { ($0 * 10).rounded() / 10 }
        var rows: [[String: Any]] = []
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let masks = try EditMasks.measure(source)
            guard var s = try IPhoneBrightness.variants(source, masks: masks).first(where: { $0.name == "auto" })?.settings else { continue }
            (s.shadows, s.highlights, s.contrast) = (0, 0, 0)
            let stock = try XCTUnwrap(StockLibrary.stock(s.stock) ?? StockLibrary.standard)
            let light = try EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: 1024))
            let levels = AreaTone.Levels(light)
            var spreads: [Double] = [], lows: [Double] = [], highs: [Double] = []
            var g: AreaTone.Grid?
            for c in contrasts {
                let picture = AreaTone.Picture(stock: stock, standard: StockLibrary.standard, amount: s.stockAmount,
                                               exposure: s.baseExposure + s.exposure, contrast: c)
                let grid = g ?? AreaTone.grid(levels, picture: picture, shadows: 0)
                g = grid
                let out = AreaTone.outputCurve(picture)
                spreads.append(out(grid.brights) - out(grid.darks))
                lows.append(out(grid.darks) - out(grid.pivot))
                highs.append(out(grid.brights) - out(grid.pivot))
            }
            guard let grid = g else { continue }
            rows.append(["name": url.deletingPathExtension().lastPathComponent, "stock": s.stock,
                         "light": [grid.darks, grid.pivot, grid.brights], "contrasts": contrasts,
                         "spread": spreads, "low": lows, "high": highs])
        }
        let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../build/auto-data/contrast-probe.json")
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted]).write(to: out.standardizedFileURL)
        print("CONTRAST wrote \(rows.count) to \(out.standardizedFileURL.path)")
    }

    /// What push and recover decides on each sample (Dec 22): its note. LIGHTSMITH_STRETCH=1:
    /// recover, then stretch instead.
    func testPushNotes() throws {
        let urls = WhiteBalancePairsTests.photoURLs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.") }
        let lines = try AutoReference.eachPhoto(urls) { url -> String in
            let source = try EditRenderer.Source(url: url)
            let scene = try AutoAdjust.Scene(source, settings: .unedited(source))
            var t = AutoTuning.targets
            let stretch = ProcessInfo.processInfo.environment["LIGHTSMITH_STRETCH"] != nil
            t.contrastMode = stretch ? .stretch : .pushRecover
            let r = scene.solve(targets: t.adjusted(for: scene.classes), settings: .unedited(source))
                .withRegions(try EditMasks.measure(source))
            let light = scene.classes.max { $0.value < $1.value }?.key.rawValue ?? "-"
            let name = url.deletingPathExtension().lastPathComponent
            return (["PUSH \(name) \(light): " + (r.notes.first { $0.hasPrefix("push") || $0.hasPrefix("stretch") } ?? "none")]
                + r.notes.filter { $0.hasPrefix("face") || $0.hasPrefix("skin's top") }.map { "FACE \(name): " + $0 }).joined(separator: "\n")
        }
        for l in lines { print(l) }
    }
}
