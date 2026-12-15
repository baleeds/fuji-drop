import CoreImage
@testable import LightsmithKit
import XCTest

/// Probe: what each part of the owner's edit costs in the sharp area's draw (a 16" canvas,
/// 3456 × 2234 px at full size, from the held decode and masks as the editor draws it), by
/// turning it off. LIGHTSMITH_ONLY=name (default DSCF0659, whose draw took 0.5–1.6 s).
/// Skipped without LIGHTSMITH_ZOOM_PROBE=1.
final class FinishPartsDrawProbeTests: XCTestCase {
    func testPartsOfTheDraw() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_ZOOM_PROBE"] == "1" else { throw XCTSkip("Set LIGHTSMITH_ZOOM_PROBE=1.") }
        let name = env["LIGHTSMITH_ONLY"] ?? "DSCF0659"
        guard let pick = try AutoReference.newestEdits()[name] else { throw XCTSkip("No edit for \(name).") }
        if LibRawBacking.needsPreparing(pick.raf) { _ = try LibRawBacking.prepare(pick.raf) }
        let source = try EditRenderer.Source(url: pick.raf)
        let s = pick.edit
        let masks = try EditMasks.measure(source)
        let full = s.finishedSize(of: source.size)
        let w = min(1, 3456 / full.width), h = min(1, 2234 / full.height)
        let region = CGRect(x: 0.5 - w / 2, y: 0.5 - h / 2, width: w, height: h)
        let zoomed = ZoomedRender()

        func off(_ label: String, _ change: (inout EditSettings) -> Void) -> (String, EditSettings, EditMasks?) {
            var v = s
            change(&v)
            return (label, v, masks)
        }
        let variants: [(String, EditSettings, EditMasks?)] = [
            ("everything", s, masks),
            off("no masks (layers off)") { $0.layers = [] },
            off("no Texture/Clarity/Sharpening") { $0.texture = 0; $0.clarity = 0; $0.sharpening = 0 },
            off("no masks' detail") { for i in $0.layers.indices { $0.layers[i].adjustments.texture = 0; $0.layers[i].adjustments.clarity = 0; $0.layers[i].adjustments.sharpening = 0 } },
            off("masks' detail on the first 1") { for i in $0.layers.indices.dropFirst(1) { $0.layers[i].adjustments.texture = 0; $0.layers[i].adjustments.clarity = 0; $0.layers[i].adjustments.sharpening = 0 } },
            off("masks' detail on the first 3") { for i in $0.layers.indices.dropFirst(3) { $0.layers[i].adjustments.texture = 0; $0.layers[i].adjustments.clarity = 0; $0.layers[i].adjustments.sharpening = 0 } },
            off("masks' detail on the first 6") { for i in $0.layers.indices.dropFirst(6) { $0.layers[i].adjustments.texture = 0; $0.layers[i].adjustments.clarity = 0; $0.layers[i].adjustments.sharpening = 0 } },
            off("masks' Clarity only") { for i in $0.layers.indices { $0.layers[i].adjustments.texture = 0; $0.layers[i].adjustments.sharpening = 0 } },
            off("masks' Texture only") { for i in $0.layers.indices { $0.layers[i].adjustments.clarity = 0; $0.layers[i].adjustments.sharpening = 0 } },
            off("masks' Sharpening only") { for i in $0.layers.indices { $0.layers[i].adjustments.clarity = 0; $0.layers[i].adjustments.texture = 0 } },
            off("no Lens Blur") { $0.lensBlur = 0; for i in $0.layers.indices { $0.layers[i].adjustments.lensBlur = 0 } },
            off("no grain") { $0.grain = 0 },
            off("no halation") { $0.halation = 0 },
            off("no Dehaze/Highlights/Shadows") { $0.dehaze = 0; $0.highlights = 0; $0.shadows = 0 },
            off("Standard stock") { $0.stock = StockLibrary.standardID },
        ]
        let layerDetail = s.layers.map { l in String(format: "%@ t%.2f c%.2f s%.2f", "\(l.selections.first.map { "\($0)".prefix(30) } ?? "?")", l.adjustments.texture, l.adjustments.clarity, l.adjustments.sharpening) }
        print("LAYERS " + layerDetail.joined(separator: " | "))
        var report = "PARTS OF THE DRAW \(name) \(Int(full.width))×\(Int(full.height)); layers \(s.layers.count), "
            + String(format: "lens blur %.2f, texture %.2f, clarity %.2f, sharpening %.2f, grain %.2f, halation %.2f\n",
                     s.lensBlur, s.texture, s.clarity, s.sharpening, s.grain, s.halation)
        let clock = ContinuousClock()
        let only = ProcessInfo.processInfo.environment["LIGHTSMITH_VARIANT"]
        for (label, v, m) in variants where only == nil || label == only {
            let analysis = EditAnalysis.isNeeded(for: v) ? try EditAnalysis.analyze(source, settings: v) : nil
            var times: [Double] = []
            for _ in 0..<3 {
                times.append(try clock.measure {
                    let (f, px) = try zoomed.render(source, settings: v, scale: 1, region: region, analysis: analysis, masks: m)
                    _ = EditRenderer.cgImage(f, rect: px)
                } / .milliseconds(1))
            }
            report += String(format: "%@: build+draw %.0f ms (first %.0f)\n", label, times.dropFirst().min()!, times[0])
        }
        // The detail bands' guided filters at reduced size (the interactive shortcut) against exact.
        let analysis = EditAnalysis.isNeeded(for: s) ? try EditAnalysis.analyze(source, settings: s) : nil
        var images: [CGImage] = []
        for quality in [EditRenderer.Quality.exact, .interactive] {
            var times: [Double] = []
            for _ in 0..<3 {
                let (f, px) = try EditRenderer.$quality.withValue(quality) {
                    try zoomed.render(source, settings: s, scale: 1, region: region, analysis: analysis, masks: masks)
                }
                var cg: CGImage?
                times.append(clock.measure { cg = EditRenderer.cgImage(f, rect: px) } / .milliseconds(1))
                if let cg, images.count < (quality == .exact ? 1 : 2) { images.append(cg) }
            }
            report += String(format: "quality %@: draw %.0f ms\n", "\(quality)", times.dropFirst().min()!)
        }
        if images.count == 2 {
            let (a, b) = (PhotoEngineTests.bytes(images[0]), PhotoEngineTests.bytes(images[1]))
            let d = zip(a, b).map { abs(Int($0) - Int($1)) }
            report += "interactive against exact: worst \(d.max() ?? 0)/255, \(d.filter { $0 > 2 }.count) of \(d.count) values off by more than 2\n"
        }
        print(report)
    }
}
