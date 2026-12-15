import CoreImage
@testable import LightsmithKit
import XCTest

/// Probe: the sharp area's draw from the whole frame held at full size (`prepareFullSize`, as the
/// Mac does on open) against from the area alone, through `renderDetail` as the editor calls it,
/// at a 16" MacBook Pro canvas (3456 × 2234 px). In the app (Dec 14) the whole frame drew 4–8×
/// slower. LIGHTSMITH_ONLY=name picks the photo. Skipped without LIGHTSMITH_ZOOM_PROBE=1.
final class WholeFrameDrawProbeTests: XCTestCase {
    func testWholeFrameDraw() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_ZOOM_PROBE"] == "1" else { throw XCTSkip("Set LIGHTSMITH_ZOOM_PROBE=1.") }
        let only = env["LIGHTSMITH_ONLY"]
        let edits = try AutoReference.newestEdits().sorted { $0.key < $1.key }
        // The photos with the most masks in use (the app's had 11–16 maps), or LIGHTSMITH_ONLY.
        let picks = only.map { o in edits.filter { $0.key == o } }
            ?? Array(edits.filter { $0.value.raf.pathExtension.uppercased() == "RAF" }
                .sorted { $0.value.edit.masksInUse.count > $1.value.edit.masksInUse.count }.prefix(3))
        var report = ""
        for (name, pick) in picks { report += try probe(name, pick) }
        print(report)
    }

    private func probe(_ name: String, _ pick: (raf: URL, edit: EditSettings)) throws -> String {
        if LibRawBacking.needsPreparing(pick.raf) { _ = try LibRawBacking.prepare(pick.raf) }
        let source = try EditRenderer.Source(url: pick.raf)
        let s = pick.edit
        let masks = try EditMasks.measure(source)
        let full = s.finishedSize(of: source.size)
        let canvas = CGSize(width: 3456, height: 2234)
        let w = min(1, canvas.width / full.width), h = min(1, canvas.height / full.height)
        let regions = (0..<5).map { i in CGRect(x: 0.1 + Double(i) * 0.04, y: 0.5 - h / 2, width: w, height: h) }
        var report = "WHOLE FRAME DRAW \(name) \(Int(full.width))×\(Int(full.height)), masks \(s.masksInUse.count)\n"
        for (label, prepare) in [("area held", false), ("whole frame held", true)] {
            let engine = PhotoEngine(source: source, baseExposure: s.baseExposure)
            let analysis = engine.analysis(for: s)
            if prepare { engine.prepareFullSize(settings: s, analysis: analysis, masks: masks, isCurrent: { true }) }
            for (i, region) in regions.enumerated() {
                var notes: [String] = []
                let clock = ContinuousClock()
                let took = clock.measure {
                    _ = engine.renderDetail(settings: s, region: region, longEdge: canvas.width, analysis: analysis, masks: masks,
                                            scopes: false, note: { notes.append($0) })
                }
                report += String(format: "%@ pan %d: %.0f ms; ", label, i, took / .milliseconds(1))
                    + notes.filter { $0.hasPrefix("draw") || $0.hasPrefix("held") || $0.hasPrefix("decoded") || $0.hasPrefix("finish") }
                        .joined(separator: ", ") + "\n"
            }
        }
        return report
    }
}
