import CoreImage
@testable import LightsmithKit
import XCTest

/// Probe: what one move of a brush stroke costs the editor, on an owner's edit with a Brush mask
/// added and Show Mask on: painting the dabs, the stand-in copied out, and the frame rendered
/// (the whole edit with the tint; the overlay alone once it's apart). Skipped without
/// LIGHTSMITH_BRUSH_PROBE=1; LIGHTSMITH_ONLY picks the photo.
final class BrushStrokeProbeTests: XCTestCase {
    func testStrokeMoves() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_BRUSH_PROBE"] == "1" else { throw XCTSkip("Set LIGHTSMITH_BRUSH_PROBE=1.") }
        let only = env["LIGHTSMITH_ONLY"]
        let edits = try AutoReference.newestEdits().sorted { $0.key < $1.key }
        guard let (name, pick) = edits.first(where: { only == nil ? $0.value.raf.pathExtension.uppercased() == "RAF" : $0.key == only })
        else { throw XCTSkip("No sample edit.") }
        if LibRawBacking.needsPreparing(pick.raf) { _ = try LibRawBacking.prepare(pick.raf) }
        let source = try EditRenderer.Source(url: pick.raf)
        let masks = try EditMasks.measure(source)
        var s = pick.edit
        let id = s.addMaskItem(.brush)
        s[layer: id].exposure = -1
        func overlay() -> MaskOverlay { MaskOverlay(s.maskItems.first { $0.id == id }!) }
        let clock = ContinuousClock()
        func ms(_ body: () -> Void) -> Double { clock.measure(body) / .milliseconds(1) }
        func line(_ label: String, _ f: [Double]) -> String {
            let x = f.sorted()
            return String(format: "  %@: median %.1f, max %.1f ms\n", label, x[x.count / 2], x.last!)
        }
        var report = "BRUSH STROKE \(name), masks \(s.masksInUse)\n"
        for edge in [1500.0, 3072] {
            let engine = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: edge)
            _ = engine.render(.init(settings: s, masks: masks, overlay: overlay()))
            let strokes = BrushStrokes()
            XCTAssertTrue(strokes.begin(MaskBrush(), key: name, layer: id, selection: id, decodedSize: source.size,
                                        size: MaskBrush.sizeDefault, feather: MaskBrush.featherDefault, erase: false))
            var paint: [Double] = [], frame: [Double] = [], overlayOnly: [Double] = []
            for i in 0..<24 {
                let p = CGPoint(x: 0.2 + Double(i) * 0.025, y: 0.4 + 0.1 * sin(Double(i) / 4))
                var moved: (layer: UUID, selection: UUID, brush: MaskBrush)?
                paint.append(ms { moved = strokes.paint(to: p) })
                guard let moved else { continue }
                s[brush: moved.layer, selection: moved.selection] = moved.brush
                frame.append(ms {
                    _ = engine.render(.init(settings: s, quality: .interactive, allowDecode: false, masks: masks, overlay: overlay(), scopes: false))
                })
                overlayOnly.append(ms { _ = engine.renderOverlay(.init(settings: s, quality: .interactive, allowDecode: false,
                                                                        masks: masks, overlay: overlay(), scopes: false)) })
            }
            _ = strokes.end()
            // The overlay laid over the plain picture as the editors do, against the picture with the tint in it.
            let tinted = try XCTUnwrap(engine.render(.init(settings: s, masks: masks, overlay: overlay(), scopes: false))?.image)
            let plain = try XCTUnwrap(engine.render(.init(settings: s, masks: masks, scopes: false))?.image)
            let over = try XCTUnwrap(engine.renderOverlay(.init(settings: s, masks: masks, overlay: overlay(), scopes: false)))
            XCTAssertEqual(over.width, plain.width)
            XCTAssertEqual(over.height, plain.height)
            let laid = CIImage(cgImage: over).composited(over: CIImage(cgImage: plain))
            let e = CIImage(cgImage: plain).extent
            let a = EditRenderer.rgbaFloats(laid, bounds: e, colorSpace: SRGB.space)
            let b = EditRenderer.rgbaFloats(CIImage(cgImage: tinted), bounds: e, colorSpace: SRGB.space)
            var worst: Float = 0, sum: Float = 0
            for i in stride(from: 0, to: a.count, by: 4) { for c in 0..<3 { let d = abs(a[i + c] - b[i + c]); worst = max(worst, d); sum += d } }
            let compared = String(format: "  overlay laid over vs tinted render: mean %.4f, worst %.3f\n", sum / Float(a.count / 4 * 3), worst)
            report += String(format: "preview %.0f px\n", edge) + line("paint + stand-in", paint)
                + line("frame (edit + tint)", frame) + line("overlay alone", overlayOnly) + compared
        }
        print(report)
    }
}
