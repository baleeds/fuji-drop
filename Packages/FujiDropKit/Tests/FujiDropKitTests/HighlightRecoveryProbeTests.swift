import CoreImage
@testable import FujiDropKit
import XCTest

/// Skin highlights and window recovery (`docs/AUTO-PLAN.md`, "Skin and window highlights"): on
/// each sample, Auto's picture with the skin and window masks, and the tones inside them, into
/// `build/highlight-probe/`. Needs FUJIDROP_SAMPLES=1 (or FUJIDROP_TEST_RAF).
final class HighlightRecoveryProbeTests: XCTestCase {
    static let longEdge = 960.0

    func testSkinAndWindowTones() throws {
        var urls = AutoReference.rafs
        if let only = ProcessInfo.processInfo.environment["FUJIDROP_ONLY"] {
            let names = Set(only.split(separator: ",").map(String.init))
            urls = urls.filter { names.contains($0.deletingPathExtension().lastPathComponent) }
        }
        guard !urls.isEmpty else { throw XCTSkip("Set FUJIDROP_SAMPLES=1 (samples/*.RAF, samples/edits/) or FUJIDROP_TEST_RAF.") }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/highlight-probe", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let lines = try AutoReference.eachPhoto(urls) { url -> String in
            let source = try EditRenderer.Source(url: url)
            let name = url.deletingPathExtension().lastPathComponent
            let opened = EditSettings.unedited(source)
            let masks = try EditMasks.measure(source, baseExposure: opened.baseExposure)
            let auto = try AutoAdjust.solve(source, settings: opened).withRegions(masks)
            let s = auto.settings
            let scale = source.scale(forLongEdge: Self.longEdge)
            let decoded = try EditRenderer.decode(source, settings: s, scale: scale)
            let analysis = try EditAnalysis.analyze(source, settings: s)
            let (picture, guide) = EditRenderer.finishWithGuide(decoded, settings: s, analysis: analysis, masks: masks,
                                                                noiseISO: source.noiseISO, keepGuide: true)
            let e = picture.extent.integral
            let (w, h) = (Int(e.width), Int(e.height))
            var px = [UInt8](repeating: 0, count: w * h * 4)
            EditRenderer.context.render(picture, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
            func luma(_ i: Int) -> Float { AutoAdjust.Scene.luma(px, i) }
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(picture, from: e, format: .RGBA8, colorSpace: SRGB.space))
            try AutoSheetTests.write(cg, to: out.appendingPathComponent("\(name)-auto.jpg"))
            // For the owner: Auto without and with the new Highlights, large, and the Windows mask
            // tinted over Auto's picture.
            var before = s
            before.skinHighlights = 0
            (before.windows.exposure, before.windows.highlights) = (0, 0)
            let big = source.scale(forLongEdge: 1800)
            for (label, settings) in [("review-before", before), ("review-after", s)] {
                let image = try EditRenderer.render(source, settings: settings, scale: big, masks: masks)
                let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: SRGB.space))
                try AutoSheetTests.write(cg, to: out.appendingPathComponent("\(name)-\(label).jpg"))
                if label == "review-after", masks.has(.windows) {
                    let (pic, g) = EditRenderer.finishWithGuide(try EditRenderer.decode(source, settings: settings, scale: big), settings: settings,
                                                                analysis: try EditAnalysis.analyze(source, settings: settings), masks: masks,
                                                                noiseISO: source.noiseISO, keepGuide: true)
                    if let mask = EditRenderer.maskImages([.windows], masks: masks, guide: g).first?.1 {
                        let tinted = EditRenderer.maskOverlay(mask, red: 1, green: 0.2, blue: 0.4, alpha: 0.6).composited(over: pic)
                        let tcg = try XCTUnwrap(EditRenderer.context.createCGImage(tinted, from: pic.extent, format: .RGBA8, colorSpace: SRGB.space))
                        try AutoSheetTests.write(tcg, to: out.appendingPathComponent("\(name)-review-windows-mask.jpg"))
                    }
                }
            }
            // The new sliders at a few strengths, beside Auto.
            let variants: [(String, (inout EditSettings) -> Void)] = [
                ("skin-50", { $0.skinHighlights = -0.5 }), ("skin-100", { $0.skinHighlights = -1 }),
                ("win-e2", { $0.windows.exposure = -2 }), ("win-e4", { $0.windows.exposure = -4 }),
                ("win-e2h100", { $0.windows.exposure = -2; $0.windows.highlights = -1 }),
            ]
            var variantLines: [String] = []
            for (label, change) in variants {
                var v = s
                change(&v)
                let (vp, vg) = EditRenderer.finishWithGuide(decoded, settings: v, analysis: analysis, masks: masks,
                                                            noiseISO: source.noiseISO, keepGuide: true)
                let vcg = try XCTUnwrap(EditRenderer.context.createCGImage(vp, from: e, format: .RGBA8, colorSpace: SRGB.space))
                try AutoSheetTests.write(vcg, to: out.appendingPathComponent("\(name)-\(label).jpg"))
                var vpx = [UInt8](repeating: 0, count: w * h * 4)
                EditRenderer.context.render(vp, toBitmap: &vpx, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
                let region: MaskRegion = label.hasPrefix("skin") ? .skin : .windows
                guard let mask = EditRenderer.maskImages([region], masks: masks, guide: vg).first?.1 else { continue }
                var m = [Float](repeating: 0, count: w * h)
                EditRenderer.context.render(mask, toBitmap: &m, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
                let inside = m.indices.filter { m[$0] > 0.5 }.map { AutoAdjust.Scene.luma(vpx, $0) }
                guard !inside.isEmpty else { continue }
                let p = [0.5, 0.9, 0.95, 0.99, 0.995].map { Double(percentile(inside, $0)) }
                variantLines.append(String(format: "\n  %@ (%@): p50 %.0f p90 %.0f p95 %.0f p99 %.0f p99.5 %.0f", label, region.rawValue,
                                           p[0], p[1], p[2], p[3], p[4]))
            }
            var line = "\(name): \(auto.notes.filter { $0.hasPrefix("lightest") || $0.hasPrefix("skin's top") || $0.hasPrefix("windows") }.joined(separator: "; "))"
            for (region, mask) in EditRenderer.maskImages([.skin, .windows, .sky], masks: masks, guide: guide) {
                var m = [Float](repeating: 0, count: w * h)
                EditRenderer.context.render(mask, toBitmap: &m, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
                let mcg = try XCTUnwrap(EditRenderer.context.createCGImage(mask, from: e, format: .RGBA8, colorSpace: SRGB.space))
                try AutoSheetTests.write(mcg, to: out.appendingPathComponent("\(name)-\(region.rawValue).jpg"))
                let inside = m.indices.filter { m[$0] > 0.5 }.map(luma)
                guard !inside.isEmpty else { continue }
                let p = [0.5, 0.9, 0.95, 0.99, 0.995].map { Double(percentile(inside, $0)) }
                let over = Double(inside.filter { $0 > 90 }.count) / Double(inside.count)
                line += String(format: "\n  %@ %.1f%% of frame: luma p50 %.0f p90 %.0f p95 %.0f p99 %.0f p99.5 %.0f; over 90: %.1f%%",
                               region.rawValue, 100 * Double(inside.count) / Double(w * h), p[0], p[1], p[2], p[3], p[4], 100 * over)
            }
            let bright = (0..<(w * h)).filter { luma($0) > 95 }.count
            line += String(format: "\n  frame over 95: %.1f%%; scene coverage window %.2f%%, sky %.2f%%", 100 * Double(bright) / Double(w * h),
                           100 * (masks.coverage(.windows) ?? 0), 100 * (masks.coverage(.sky) ?? 0))
            return line + variantLines.joined()
        }
        print(lines.joined(separator: "\n"))
    }
}
