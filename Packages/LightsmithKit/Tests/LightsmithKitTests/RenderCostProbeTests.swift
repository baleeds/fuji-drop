import CoreImage
@testable import LightsmithKit
import XCTest

/// What the finish's parts cost (the sharp zoomed area runs the finish again on every edit), on
/// the whole full-resolution frame and on a zoomed-sized area, and whether that area matches the
/// same area of the whole render. Auto's edit on Gold 200 with high Texture and Clarity, on the
/// first of `AutoReference.selectedRAFs` (LIGHTSMITH_TEST_RAF, or LIGHTSMITH_SAMPLES=1 with
/// LIGHTSMITH_ONLY=name).
final class RenderCostProbeTests: XCTestCase {
    /// One photo, decoded at full size and held in memory as the zoomed render holds it.
    struct Photo {
        let source: EditRenderer.Source
        var settings: EditSettings
        let masks: EditMasks
        let analysis: EditAnalysis
        let held: CIImage
        /// The middle 1250 × 1443 (the phone's zoomed area, ~1.8 MP).
        let area: CGRect
        var extent: CGRect { held.extent }

        init() throws {
            guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
            source = try EditRenderer.Source(url: url)
            let opened = EditSettings.unedited(source)
            masks = try EditMasks.measure(source)
            var s = try AutoAdjust.solve(source, settings: opened).withRegions(masks).settings
            (s.stock, s.texture, s.clarity) = ("gold200", 0.8, 0.8)
            (s.sharpening, s.halation, s.grain) = (max(s.sharpening, 0.3), max(s.halation, 0.1), max(s.grain, 0.22))
            settings = s
            analysis = try EditAnalysis.analyze(source, settings: s)
            let full = try EditRenderer.decode(source, settings: s, scale: 1)
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(full, from: full.extent, format: .RGBAh,
                                                                      colorSpace: EditRenderer.linearSRGB))
            XCTAssertFalse(ZoomedRender.isBlack(cg), "a black decode")
            held = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: full.extent.minX, y: full.extent.minY))
            let e = held.extent
            area = CGRect(x: e.midX - 625, y: e.midY - 721, width: 1250, height: 1443).integral
        }

        func finish(_ s: EditSettings, masks: EditMasks?) -> CIImage {
            EditRenderer.finish(held, settings: s, analysis: analysis, masks: masks, noise: source.frameNoise)
        }
    }

    /// `rect` of `image`, drawn into memory (sRGB, 8 bits): forced, unlike `createCGImage`, which
    /// returns a large picture before drawing it.
    static func draw(_ image: CIImage, _ rect: CGRect) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: Int(rect.width) * Int(rect.height) * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: Int(rect.width) * 4, bounds: rect, format: .RGBA8,
                                    colorSpace: SRGB.space)
        return px
    }

    /// Mean of the RGB values, 0…1.
    static func mean(_ px: [UInt8]) -> Double {
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        return Double(sum) / Double(px.count / 4 * 3 * 255)
    }

    /// Milliseconds `make` and drawing `rect` of its picture take: the median of 3 after a
    /// warm-up (kernels compiling).
    static func time(_ rect: CGRect, _ make: () -> CIImage?) -> Double {
        let clock = ContinuousClock()
        let runs = (0..<4).map { _ in clock.measure { if let image = make() { _ = draw(image, rect) } } / .milliseconds(1) }
        return FilmPathProbeTests.median(Array(runs.dropFirst()))
    }

    static func line(_ label: String, _ ms: Double, _ extra: String = "") -> String {
        label.padding(toLength: 42, withPad: " ", startingAt: 0) + String(format: "%7.0f", ms) + extra + "\n"
    }

    /// Each part's share: the finish with it, then without it.
    func testFinishParts() throws {
        let p = try Photo()
        let s = p.settings
        func without(_ name: String, _ change: (inout EditSettings) -> Void) -> (String, EditSettings, EditMasks?) {
            var v = s
            change(&v)
            return ("without " + name, v, p.masks)
        }
        var bare = s
        (bare.texture, bare.clarity, bare.sharpening, bare.halation, bare.grain) = (0, 0, 0, 0, 0)
        (bare.highlights, bare.shadows, bare.dehaze, bare.vignette, bare.stock) = (0, 0, 0, 0, StockLibrary.standardID)
        let variants = [
            without("Texture + Clarity") { $0.texture = 0; $0.clarity = 0 },
            without("Sharpening") { $0.sharpening = 0 },
            without("all detail") { $0.texture = 0; $0.clarity = 0; $0.sharpening = 0 },
            without("halation") { $0.halation = 0 },
            without("grain") { $0.grain = 0 },
            without("Highlights/Shadows") { $0.highlights = 0; $0.shadows = 0 },
            without("film stock (Standard)") { $0.stock = StockLibrary.standardID },
            ("without masks and faces", s, nil),
            ("bare (Standard, no effects, no masks)", bare, nil),
        ]
        let decode = Self.time(p.extent) { try? EditRenderer.decode(p.source, settings: s, scale: 1) }
        var report = "FINISH PARTS \(p.source.url.lastPathComponent), masks in use \(s.masksInUse.map { "\($0)" })\n"
            + String(format: "frame %.0f×%.0f; RAW decode %.0f ms\n", p.extent.width, p.extent.height, decode)
        for (label, rect) in [("whole frame", p.extent), ("area", p.area)] {
            report += "\n\(label), ms:\n"
            let all = Self.time(rect) { p.finish(s, masks: p.masks) }
            report += Self.line("everything", all)
            for (name, v, m) in variants {
                let t = Self.time(rect) { p.finish(v, masks: m) }
                report += Self.line(name, t, String(format: "   → part costs %.0f ms (%.0f%%)", all - t, 100 * (all - t) / all))
            }
            report += Self.line("everything, interactive quality", Self.time(rect) { EditRenderer.interactive { p.finish(s, masks: p.masks) } })
        }
        print(report)
    }

    /// The area alone against the same area of the whole render, by mean, per part turned off.
    func testAreaMatchesWhole() throws {
        let p = try Photo()
        var report = "AREA MATCH (mean of the area; whole render's, then the area's alone)\n"
        func row(_ name: String, masks: EditMasks?, _ change: (inout EditSettings) -> Void = { _ in }) {
            var v = p.settings
            change(&v)
            let whole = Self.draw(p.finish(v, masks: masks), p.extent)
            // The area's rows out of the whole frame's (bitmap rows run top down).
            let (w, e, a) = (Int(p.extent.width), p.extent, p.area)
            var cut: [UInt8] = []
            for y in Int(e.maxY - a.maxY)..<Int(e.maxY - a.minY) {
                let start = (y * w + Int(a.minX - e.minX)) * 4
                cut += whole[start..<start + Int(a.width) * 4]
            }
            let alone = Self.mean(Self.draw(p.finish(v, masks: masks), a))
            report += String(format: "  %@ %.3f  %.3f\n", name.padding(toLength: 28, withPad: " ", startingAt: 0), Self.mean(cut), alone)
        }
        row("everything", masks: p.masks)
        row("no Texture/Clarity/Sharpening", masks: p.masks) { $0.texture = 0; $0.clarity = 0; $0.sharpening = 0 }
        row("no halation", masks: p.masks) { $0.halation = 0 }
        row("no Highlights/Shadows", masks: p.masks) { $0.highlights = 0; $0.shadows = 0 }
        row("no masks", masks: nil)
        print(report)
    }

    /// The masks and Face Enhance: each region's mask and face part alone, then the area with the
    /// masks made each time and held (`HeldMaps`).
    func testMaskCosts() throws {
        let p = try Photo()
        let s = p.settings, masks = p.masks
        var noFaces = s
        noFaces.clearFaceEnhance()
        let parts: [(String, WritableKeyPath<EditSettings, Double>)] =
            [("skin", \.faceSkin), ("blemishes", \.faceBlemishes), ("eyes", \.faceEyes), ("teeth", \.faceTeeth), ("lips", \.faceLips), ("hair", \.faceHair),
             ("brow shadow", \.faceBrowShadow), ("under eyes", \.faceUnderEyes)]
        let guide = EditRenderer.finishWithGuide(p.held, settings: s, analysis: p.analysis, masks: masks, keepGuide: true).guide
        var report = "MASK COST \(p.source.url.lastPathComponent), \(masks.faces?.faces.count ?? 0) faces, regions \(s.masksInUse.map { "\($0)" })\n"
        for (label, rect) in [("whole frame", p.extent), ("area", p.area)] {
            report += "\n\(label), ms:\n"
            report += Self.line("finish, everything", Self.time(rect) { p.finish(s, masks: masks) })
            report += Self.line("finish, no Face Enhance", Self.time(rect) { p.finish(noFaces, masks: masks) })
            report += Self.line("finish, no masks or faces", Self.time(rect) { p.finish(noFaces, masks: nil) })
            for (name, key) in parts {
                var only = noFaces
                only[keyPath: key] = s[keyPath: key]
                report += Self.line("finish, Face Enhance \(name) only", Self.time(rect) { p.finish(only, masks: masks) })
            }
            report += Self.line("analysis base upsampled", Self.time(rect) { EditRenderer.upsample(p.analysis.base, guide: guide) })
            for region in s.masksInUse {
                report += Self.line("mask \(region)", Self.time(rect) { EditRenderer.MaskResolver(masks: masks, guide: guide).mask(region) })
            }
        }
        // Held over the area with the zoomed render's margin: made by the first render.
        let maps = HeldMaps(rect: p.area.insetBy(dx: -245, dy: -245).intersection(p.extent))
        let heldPixels = EditRenderer.$heldMaps.withValue(maps) { () -> [UInt8] in
            let first = ContinuousClock().measure { _ = Self.draw(p.finish(s, masks: masks), p.area) } / .milliseconds(1)
            report += String(format: "\nmasks held over the area: first render %.0f ms, %d held, %.1f MB\n", first, maps.made, Double(maps.bytes) / 1e6)
            report += Self.line("area, everything, masks held", Self.time(p.area) { p.finish(s, masks: masks) })
            report += Self.line("area, no Face Enhance, masks held", Self.time(p.area) { p.finish(noFaces, masks: masks) })
            return Self.draw(p.finish(s, masks: masks), p.area)
        }
        let plain = Self.draw(p.finish(s, masks: masks), p.area)
        let differ = zip(heldPixels, plain).filter { $0 != $1 }
        report += "held vs made each time: \(differ.count) of \(plain.count) values differ, most by "
            + "\(differ.map { abs(Int($0) - Int($1)) }.max() ?? 0)/255\n"
        print(report)
    }
}
