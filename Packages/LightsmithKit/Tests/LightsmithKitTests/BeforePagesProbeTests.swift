import CoreImage
@testable import LightsmithKit
import XCTest

/// Probe: what Before costs per page on the Mac (each page's Before is the edit as its Reset
/// would leave it, `resetting(scope)`; the whole photo's is `EditSettings.before`), as the editor
/// renders it: the preview (3072 px) and the sharp area at 100 %, Before then back to the edit,
/// holding one RAW decode (Before on its own, `\`) and two (the split). On a RAF on LibRaw with the
/// owner's newest edit; LIGHTSMITH_ONLY=name picks the photo. Skipped without
/// LIGHTSMITH_BEFORE_PROBE=1.
final class BeforePagesProbeTests: XCTestCase {
    func testBeforePages() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_BEFORE_PROBE"] == "1" else { throw XCTSkip("Set LIGHTSMITH_BEFORE_PROBE=1.") }
        let only = env["LIGHTSMITH_ONLY"]
        let edits = try AutoReference.newestEdits().sorted { $0.key < $1.key }
        guard let (name, pick) = edits.first(where: { only == nil ? $0.value.raf.pathExtension.uppercased() == "RAF" : $0.key == only })
        else { throw XCTSkip("No sample edit.") }
        if LibRawBacking.needsPreparing(pick.raf) { _ = try LibRawBacking.prepare(pick.raf) }
        let source = try EditRenderer.Source(url: pick.raf)
        let s = pick.edit
        let masks = try EditMasks.measure(source)
        // As the Mac editor's `fresh`.
        var fresh = s.cleared
        fresh.noise = source.tunedNoise

        let clock = ContinuousClock()
        func ms(_ body: () throws -> Void) rethrows -> Double { try clock.measure { try body() } / .milliseconds(1) }

        var pages: [(String, EditSettings)] = []
        for tool in EditTool.allCases where tool != .crop && tool != .color {
            pages.append((tool.rawValue, s.resetting(.tool(tool), fresh: fresh)))
        }
        for page in ColorPage.allCases { pages.append(("Color › \(page.rawValue)", s.resetting(.color(page), fresh: fresh))) }
        if let item = s.listedMaskItems.first { pages.append(("Mask \(item.title)", s.resetting(.mask(item.id), fresh: fresh))) }
        pages.append(("Whole photo", s.before))

        let full = s.finishedSize(of: source.size)
        let w = min(1, 3000 / full.width), h = min(1, 2000 / full.height)
        let centre = CGRect(x: 0.5 - w / 2, y: 0.5 - h / 2, width: w, height: h)

        var report = "BEFORE PAGES \(name) \(Int(source.size.width))×\(Int(source.size.height)), masks \(s.masksInUse)\n"
        for held in [1, 2] {
            let engine = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 3072)
            engine.heldDecodes = held
            var result = engine.render(.init(settings: s, masks: masks))
            _ = engine.renderDetail(settings: s, region: centre, longEdge: 3000, analysis: result?.analysis, masks: masks)
            report += held == 1 ? "\nBEFORE ON ITS OWN (\\: one decode held)\n" : "\nSPLIT (two decodes held)\n"
            report += "edit again: preview \(Int(ms { result = engine.render(.init(settings: s, masks: masks)) }))\n"
            for (label, b) in pages {
                guard b != s else { report += "\(label): unchanged (shows the whole photo)\n"; continue }
                var line = label + ":"
                for run in 0..<2 {
                    var r: PhotoEngine.RenderResult?
                    let before = ms { r = engine.render(.init(settings: b, masks: masks, scopes: false)) }
                    let ba = r?.analysis ?? engine.analysis(for: b)
                    let beforeArea = ms { _ = engine.renderDetail(settings: b, region: centre, longEdge: 3000, analysis: ba, masks: masks, scopes: false) }
                    let back = ms { result = engine.render(.init(settings: s, masks: masks)) }
                    let backArea = ms { _ = engine.renderDetail(settings: s, region: centre, longEdge: 3000, analysis: result?.analysis, masks: masks) }
                    line += String(format: " | run %d: Before %.0f, its area %.0f; back %.0f, its area %.0f", run, before, beforeArea, back, backArea)
                }
                report += line + "\n"
            }
        }
        print(report)
    }
}
