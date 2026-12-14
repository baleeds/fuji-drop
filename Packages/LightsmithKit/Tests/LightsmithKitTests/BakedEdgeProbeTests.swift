import CoreImage
@testable import LightsmithKit
import XCTest

/// How much softer a scene mask baked at the reference size (1500 px) and upsampled once looks at
/// full size than one fitted at full size, as every render did before M4 (docs/MASKS-PLAN.md M4,
/// "Baked-at-1500 edge softness"). Per found scene region: how far the two masks differ, and how
/// much of the frame is soft edge (0.1–0.9) in each; then a full-size render of an edit using
/// them both ways. Crops where they differ most go in `build/baked-edges/index.html`.
/// RAFs from LIGHTSMITH_RAF_DIR (LIGHTSMITH_ONLY picks names), else LIGHTSMITH_TEST_RAF.
final class BakedEdgeProbeTests: XCTestCase {
    func testBakedEdgesAtFullSize() throws {
        let files = (try? AutoReference.rafsUnderFolder()) ?? AutoReference.selectedRAFs
        guard !files.isEmpty else { throw XCTSkip("Set LIGHTSMITH_RAF_DIR or LIGHTSMITH_TEST_RAF.") }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/baked-edges")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report = "BAKED AT 1500, UPSAMPLED, VS FITTED AT FULL SIZE: mean difference (levels), share over 8 and over 32 levels, largest; soft edge (0.1–0.9) share of the frame, fitted → baked\n"
        var html = "<html><body style='background:#222;color:#ddd;font:12px -apple-system'><h2>Baked at 1500 vs fitted at full size</h2>"
            + "<p>Each row: the picture, the mask fitted at full size (before M4), baked at 1500 and upsampled (M4); 512 px at full size where they differ most.</p>"
        for url in files {
            let source = try EditRenderer.Source(url: url)
            let name = url.deletingPathExtension().lastPathComponent
            let reading = PhotoReading(reference: source)
            let masks = try reading.masks
            var unbaked = masks
            unbaked.baked = [:]
            let settings = ReferenceDecode.settings(for: source)
            let light = AutoAdjust.Scene.held(try EditRenderer.decode(source, settings: settings, scale: 1))
            let guide = EditRenderer.maskGuide(light)
            let rect = guide.extent.integral
            let fittedResolver = EditRenderer.MaskResolver(masks: unbaked, guide: guide)
            let bakedResolver = EditRenderer.MaskResolver(masks: masks, guide: guide)
            let regions = MaskRegion.allCases.filter { $0.sceneGroup != nil && masks.has($0) }
            report += "\(name) \(Int(rect.width))×\(Int(rect.height)):\n"
            var edit = settings
            var crops: [(MaskRegion, CGRect)] = []
            for region in regions {
                guard let a = fittedResolver.mask(region).map({ Self.levels($0, rect) }),
                      let b = bakedResolver.mask(region).map({ Self.levels($0, rect) }) else { continue }
                let d = Self.compare(a, b)
                let softA = Self.softShare(a), softB = Self.softShare(b)
                report += String(format: "  %@: mean %.2f, %.2f%% > 8, %.2f%% > 32, largest %d; soft edge %.2f%% → %.2f%%\n",
                                 "\(region)", d.mean, d.over8 * 100, d.over32 * 100, d.largest, softA * 100, softB * 100)
                let crop = Self.worst(a, b, width: Int(rect.width), height: Int(rect.height), rect: rect)
                crops.append((region, crop))
                let stem = "\(name)-\(region)"
                try Self.png(light, crop, out.appendingPathComponent("\(stem)-picture.png"), colour: true)
                try Self.png(try XCTUnwrap(fittedResolver.mask(region)), crop, out.appendingPathComponent("\(stem)-fitted.png"), colour: false)
                try Self.png(try XCTUnwrap(bakedResolver.mask(region)), crop, out.appendingPathComponent("\(stem)-baked.png"), colour: false)
                html += "<p>\(name) \(region): " + String(format: "mean %.2f levels, %.2f%% over 32", d.mean, d.over32 * 100) + "</p>"
                    + ["picture", "fitted", "baked"].map { "<img src='\(stem)-\($0).png' width=384>" }.joined(separator: " ")
                edit[region].exposure = region.deepExposure ? -0.8 : 0.4
                edit[region].saturation = 0.3
            }
            // The edit rendered at full size both ways.
            let beforeImage = try EditRenderer.render(source, decoded: light, settings: edit, masks: unbaked)
            let afterImage = try EditRenderer.render(source, decoded: light, settings: edit, masks: masks)
            html += "<h3>\(name): the edit (Sky and Windows −0.8 EV, the rest +0.4, Saturation +0.3), fitted then baked</h3>"
            for (region, crop) in crops {
                let stem = "\(name)-\(region)-render"
                try Self.png(beforeImage, crop, out.appendingPathComponent("\(stem)-fitted.png"), colour: true)
                try Self.png(afterImage, crop, out.appendingPathComponent("\(stem)-baked.png"), colour: true)
                html += "<p>\(region)</p>" + ["fitted", "baked"].map { "<img src='\(stem)-\($0).png' width=512>" }.joined(separator: " ")
            }
            let before = RenderCostProbeTests.draw(beforeImage, rect), after = RenderCostProbeTests.draw(afterImage, rect)
            let differing = zip(before, after).filter { abs(Int($0) - Int($1)) > 2 }.count
            let largest = zip(before, after).map { abs(Int($0) - Int($1)) }.max() ?? 0
            report += String(format: "  render (every region's Exposure and Saturation): %.3f%% of bytes differ by more than 2, largest %d\n",
                             Double(differing) / Double(before.count) * 100, largest)
        }
        html += "</body></html>"
        try html.write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print(report)
    }

    /// The mask's 8-bit levels over `rect`, rows top first.
    static func levels(_ mask: CIImage, _ rect: CGRect) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: Int(rect.width) * Int(rect.height))
        EditRenderer.context.render(mask, toBitmap: &px, rowBytes: Int(rect.width), bounds: rect, format: .L8, colorSpace: nil)
        return px
    }

    static func compare(_ a: [UInt8], _ b: [UInt8]) -> (mean: Double, over8: Double, over32: Double, largest: Int) {
        var sum = 0, over8 = 0, over32 = 0, largest = 0
        for i in a.indices {
            let d = abs(Int(a[i]) - Int(b[i]))
            sum += d
            if d > 8 { over8 += 1 }
            if d > 32 { over32 += 1 }
            largest = max(largest, d)
        }
        let n = Double(a.count)
        return (Double(sum) / n, Double(over8) / n, Double(over32) / n, largest)
    }

    static func softShare(_ a: [UInt8]) -> Double {
        Double(a.filter { $0 > 25 && $0 < 230 }.count) / Double(a.count)
    }

    /// The 512 px square (in `rect`) around the 128 px block where `a` and `b` differ most.
    static func worst(_ a: [UInt8], _ b: [UInt8], width w: Int, height h: Int, rect: CGRect) -> CGRect {
        let block = 128, bw = w / block, bh = h / block
        var sums = [Int](repeating: 0, count: max(bw * bh, 1))
        for y in 0..<(bh * block) {
            for x in 0..<(bw * block) {
                let i = y * w + x
                sums[(y / block) * bw + x / block] += abs(Int(a[i]) - Int(b[i]))
            }
        }
        let best = sums.indices.max { sums[$0] < sums[$1] } ?? 0
        let cx = (best % max(bw, 1)) * block + block / 2, cy = (best / max(bw, 1)) * block + block / 2
        let x = min(max(cx - 256, 0), max(w - 512, 0)), top = min(max(cy - 256, 0), max(h - 512, 0))
        // Rows are top first; Core Image's y goes up.
        let side = CGFloat(min(512, w, h))
        return CGRect(x: rect.minX + CGFloat(x), y: rect.maxY - CGFloat(top) - side, width: side, height: side)
    }

    static func png(_ image: CIImage, _ crop: CGRect, _ url: URL, colour: Bool) throws {
        let placed = image.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        if colour {
            try EditRenderer.context.writePNGRepresentation(of: placed, to: url, format: .RGBA8, colorSpace: SRGB.space)
        } else {
            try EditRenderer.context.writePNGRepresentation(of: placed, to: url, format: .L8,
                                                            colorSpace: CGColorSpace(name: CGColorSpace.linearGray)!)
        }
    }
}
