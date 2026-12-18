import CoreImage
@testable import LightsmithKit
import XCTest

/// Probe: a brush's edge at Feather 1, Size 6.4 %: three overlapping strokes laid on each other
/// as now (screen) or by their larger value; shown in Show Mask's tint and in a painting tint
/// (the mask's colour at half strength, nothing dimmed); and on the picture at +1 EV. Sheets in
/// LIGHTSMITH_PROBE_OUT. Skipped without it.
final class BrushEdgeProbeTests: XCTestCase {
    func testEdgeSheets() throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["LIGHTSMITH_PROBE_OUT"] else { throw XCTSkip("Set LIGHTSMITH_PROBE_OUT.") }
        let edits = try AutoReference.newestEdits()
        let pick = try XCTUnwrap(edits[env["LIGHTSMITH_ONLY"] ?? "DSCF0003"])
        let source = try EditRenderer.Source(url: pick.raf)
        let (w, h) = MaskBrush.pixelSize(for: source.size)
        // Three strokes back and forth over the same band.
        let paths: [[CGPoint]] = [
            (0...12).map { CGPoint(x: 0.25 + Double($0) * 0.04, y: 0.45) },
            (0...12).map { CGPoint(x: 0.73 - Double($0) * 0.04, y: 0.48) },
            (0...12).map { CGPoint(x: 0.25 + Double($0) * 0.04, y: 0.51) },
        ]
        let strokes = paths.map { path -> [UInt8] in
            let c = BrushCanvas(width: w, height: h)
            c.begin(size: 0.064, feather: 1, erase: false)
            for p in path { c.paint(to: p) }
            return [UInt8](c.plane.data)
        }
        func combined(_ op: (Int, Int) -> Int) -> CIImage {
            var acc = [UInt8](repeating: 0, count: w * h)
            for s in strokes { for i in 0..<acc.count { acc[i] = UInt8(op(Int(acc[i]), Int(s[i]))) } }
            return EditRenderer.maskImage(Data(acc), width: w, height: h)
        }
        let engine = PhotoEngine(source: source, baseExposure: pick.edit.baseExposure, previewLongEdge: 1500)
        let masks = try EditMasks.measure(source)
        let screen = combined { $0 + ((255 - $0) * $1 + 127) / 255 }, larger = combined { max($0, $1) }

        // A linear gradient and Show Blur Map, in the overlay as the editors lay it.
        do {
            var s = pick.edit
            let id = s.addMaskItem(.linearGradient)
            let item = try XCTUnwrap(s.maskItems.first { $0.id == id })
            let plain = try XCTUnwrap(engine.render(.init(settings: pick.edit, masks: masks, scopes: false))?.image)
            for (shot, overlay) in [("gradient", MaskOverlay(item)), ("blurmap", MaskOverlay.blurMap)] {
                let over = try XCTUnwrap(engine.renderOverlay(.init(settings: s, masks: masks, overlay: overlay, scopes: false)))
                let url = URL(fileURLWithPath: out).appendingPathComponent("overlay-\(shot).png")
                try EditRenderer.context.writePNGRepresentation(of: CIImage(cgImage: over).composited(over: CIImage(cgImage: plain)),
                                                                to: url, format: .RGBA8, colorSpace: SRGB.space)
            }
        }
        for (name, mask) in [("screen", screen), ("max", larger)] {
            let drawn = DrawnMasks.shared
            guard let (file, png) = drawn.keep(try XCTUnwrap(MaskPlane.eightBit(mask))) else { return XCTFail() }
            if let png { drawn.add(file, png: png) }
            var s = pick.edit
            let id = s.addMaskItem(.brush)
            s[brush: id, selection: id] = MaskBrush(file: file)
            let item = try XCTUnwrap(s.maskItems.first { $0.id == id })
            let plain = try XCTUnwrap(engine.render(.init(settings: pick.edit, masks: masks, scopes: false))?.image)
            let over = try XCTUnwrap(engine.renderOverlay(.init(settings: s, masks: masks, overlay: MaskOverlay(item), scopes: false)))
            var lifted = s
            lifted[layer: id].exposure = 1
            let picture = try XCTUnwrap(engine.render(.init(settings: lifted, masks: masks, scopes: false))?.image)
            let pa = EditRenderer.rgbaFloats(CIImage(cgImage: picture), bounds: CGRect(x: 0, y: 0, width: plain.width, height: plain.height), colorSpace: SRGB.space)
            let pb = EditRenderer.rgbaFloats(CIImage(cgImage: plain), bounds: CGRect(x: 0, y: 0, width: plain.width, height: plain.height), colorSpace: SRGB.space)
            print("DIFF \(name): max \(zip(pa, pb).map { abs($0 - $1) }.max()!), active \(lifted.activeLayers.map(\.region)), usesMasks \(lifted.usesMasks), drawnFiles \(lifted.activeDrawnFiles.count), has \(DrawnMasks.shared.has(file))")
            // The painting tint: the mask's colour at half its strength, the photo as it is.
            let c = MaskRegion.brush.tint
            let enlarged = EditRenderer.enlarged(mask, guide: CIImage(cgImage: plain).cropped(to: CGRect(x: 0, y: 0, width: plain.width, height: plain.height)))
            let alpha = EditRenderer.maskOverlay(enlarged, red: 1, green: 1, blue: 1, alpha: 0.5)
            let paintTint = CIImage(color: CIColor(red: c.red, green: c.green, blue: c.blue)).cropped(to: alpha.extent)
                .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: alpha])
            let shots: [(String, CIImage)] = [
                ("tint-now", CIImage(cgImage: over).composited(over: CIImage(cgImage: plain))),
                ("tint-painting", paintTint.composited(over: CIImage(cgImage: plain))),
                ("picture-plus1", CIImage(cgImage: picture)),
                ("diff", CIImage(cgImage: picture).applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: CIImage(cgImage: plain)])
                    .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1]).applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 2])),
            ]
            for (shot, image) in shots {
                let url = URL(fileURLWithPath: out).appendingPathComponent("\(name)-\(shot).png")
                try EditRenderer.context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: SRGB.space)
            }
        }
    }
}
