import CoreImage
import Foundation
import XCTest
@testable import LightsmithKit

/// The photos the yellow-skin rule (Dec 20, `Targets.yellowSkinTint`) changes: Auto with the old
/// rule (temperature alone) and the new (temperature and tint), as Auto opens them (regions too),
/// and the owner's white balance on Auto's edit where they edited it. Into
/// `build/yellow-skin/index.html`. Photos as `WhiteBalancePairsTests`'. Needs LIGHTSMITH_SAMPLES=1:
///
///     tools/auto-tests.sh YellowSkinSheetTests
final class YellowSkinSheetTests: XCTestCase {
    func testYellowSkinSheet() throws {
        let urls = WhiteBalancePairsTests.photoURLs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.") }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/yellow-skin", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let rows = try AutoReference.eachPhoto(urls) { url -> (String, String)? in
            let source = try EditRenderer.Source(url: url)
            let sample = url.deletingPathExtension().lastPathComponent
            let masks = try EditMasks.measure(source)
            var old = AutoTuning.targets
            old.yellowSkinTint = false
            let before = try AutoAdjust.solve(source, settings: .unedited(source), targets: old).withRegions(masks)
            let after = try AutoAdjust.solve(source, settings: .unedited(source)).withRegions(masks)
            let wb = { (s: EditSettings) in (AutoReference.warmth(s.temperature, source: source), AutoReference.tintShift(s.tint, source: source)) }
            let (bm, bt) = wb(before.settings), (am, at) = wb(after.settings)
            guard abs(am - bm) >= 1 || abs(at - bt) >= 1 else { return nil }
            var shown = [("Before (temperature alone)", before.settings, bm, bt), ("After (temperature and tint)", after.settings, am, at)]
            if let owner = AutoReference.edit(for: url) {
                var s = after.settings
                (s.temperature, s.tint) = (owner.temperature, owner.tint)
                let (om, ot) = wb(s)
                shown.append(("Your edit's white balance", s, om, ot))
            }
            let scale = source.scale(forLongEdge: WhiteBalancePairsTests.longEdge)
            var cells = ""
            for (i, (title, s, m, t)) in shown.enumerated() {
                let analysis = EditAnalysis.isNeeded(for: s) ? try EditAnalysis.analyze(source, settings: s) : nil
                let image = try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
                let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: SRGB.space))
                let file = "\(sample)-\(i).jpg"
                try AutoSheetTests.write(cg, to: out.appendingPathComponent(file))
                cells += String(format: "<figure><img src=\"%@\"><figcaption>%@<br>%+.0f mireds, tint %+.0f</figcaption></figure>",
                                file, AutoReference.esc(title), m, t)
            }
            let note = after.notes.first { $0.hasPrefix("white balance") } ?? ""
            return (sample, "<section><h2>\(sample)</h2><div class=row>\(cells)</div><p>\(AutoReference.esc(note))</p></section>")
        }.compactMap { $0 }.sorted { $0.0 < $1.0 }
        let body = "<p>\(rows.count) of \(urls.count) photos changed. Warmer and more magenta are +.</p>" + rows.map(\.1).joined()
        let style = "<style>.row{display:flex;gap:8px;flex-wrap:wrap}figure{margin:0;flex:1;min-width:280px}img{width:100%}figcaption{font-size:13px}</style>"
        try AutoReference.page(title: "Yellow skin: before and after", body: style + body)
            .write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print("Yellow skin sheet: \(out.path)/index.html (\(rows.count) of \(urls.count) changed)")
    }
}
