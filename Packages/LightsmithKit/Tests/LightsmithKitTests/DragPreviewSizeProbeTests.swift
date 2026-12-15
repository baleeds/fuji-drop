import CoreImage
@testable import LightsmithKit
import XCTest

/// Probe: an iPhone slider drag while zoomed in with the preview over half size (2560 px on an
/// X-T1): its frames at that size, against the held decode resampled to 1500 px for the drag,
/// against a 1500 px engine; and the release back at full preview size. Skipped without
/// LIGHTSMITH_ZOOM_PROBE=1.
final class DragPreviewSizeProbeTests: XCTestCase {
    func testDragFrames() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_ZOOM_PROBE"] == "1" else { throw XCTSkip("Set LIGHTSMITH_ZOOM_PROBE=1.") }
        let only = env["LIGHTSMITH_ONLY"]
        let edits = try AutoReference.newestEdits().sorted { $0.key < $1.key }
        guard let (name, pick) = edits.first(where: { only == nil ? $0.value.raf.pathExtension.uppercased() == "RAF" : $0.key == only })
        else { throw XCTSkip("No sample edit.") }
        if LibRawBacking.needsPreparing(pick.raf) { _ = try LibRawBacking.prepare(pick.raf) }
        let source = try EditRenderer.Source(url: pick.raf)
        let s = pick.edit
        let masks = try EditMasks.measure(source)
        let clock = ContinuousClock()
        func ms(_ body: () -> Void) -> Double { clock.measure(body) / .milliseconds(1) }
        let half = source.zoomedPreviewLongEdge, standard = EditAnalysis.decodeLongEdge
        var report = "DRAG PREVIEW \(name), masks \(s.masksInUse), half \(Int(half)) px\n"

        func frames(_ engine: PhotoEngine) -> [Double] {
            (1...12).map { i in
                var d = s
                d.saturation += Double(i) * 0.01
                return ms { _ = engine.render(.init(settings: d, quality: .interactive, allowDecode: false, masks: masks, scopes: true)) }
            }
        }
        func line(_ f: [Double]) -> String {
            let x = f.sorted()
            return String(format: "first %.0f, median %.0f, max %.0f ms", f[0], x[x.count / 2], x.last!)
        }

        // A Mac's preview sizes: each size's drag frames with masks (Saturation), after opening there.
        for edge in [1500.0, 2560, 3072, 3584, 4096] {
            let engine = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: edge)
            _ = engine.render(.init(settings: s, masks: masks))
            _ = frames(engine)
            report += String(format: "size %.0f: ", edge) + line(frames(engine)) + "\n"
        }
        if env["LIGHTSMITH_SIZES_ONLY"] == "1" { print(report); return }
        for run in 0..<2 {
            // Opened at 1500 px, then zoomed in.
            let big = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: standard)
            _ = big.render(.init(settings: s, masks: masks))
            big.previewLongEdge = half
            let open = ms { _ = big.render(.init(settings: s, masks: masks)) }
            let atHalf = frames(big)
            big.previewLongEdge = standard
            let resampled = frames(big)
            var ex = s
            let exposure = (1...12).map { i in
                ex.exposure = s.exposure + Double(i) * 0.02
                return ms { _ = big.render(.init(settings: ex, quality: .interactive, allowDecode: false, masks: masks, scopes: true)) }
            }
            big.previewLongEdge = half
            var r = ex
            r.saturation += 0.12
            let release = ms { _ = big.render(.init(settings: r, masks: masks)) }

            let small = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: standard)
            _ = small.render(.init(settings: s, masks: masks))
            let native = frames(small)
            report += String(format: "run %d: open at half %.0f ms\n", run, open)
                + "  drag at half: \(line(atHalf))\n  drag at 1500 (held): \(line(resampled))\n  Exposure drag at 1500: \(line(exposure))\n"
                + "  drag on a 1500 engine: \(line(native))\n" + String(format: "  release at half %.0f ms\n", release)
        }
        print(report)
    }
}
