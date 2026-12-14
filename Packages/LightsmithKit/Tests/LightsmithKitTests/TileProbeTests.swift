import CoreImage
@testable import LightsmithKit
import XCTest

/// The masks plan's M4b measurement 2 (`docs/MASKS-PLAN.md`): refined masks saved at 1500 px and
/// enlarged as renders do (`EditRenderer.upsample` along the picture), against the same refinement
/// run at full size; how much full-size tiles along the edge would hold back, and what they'd cost.
///
/// Per photo and region: the mask as the renderer lays it at 1500 px ("raw"), refined at 1500
/// ("base": gated matting, or Edge blend for Sky and Windows), and the reference: the raw mask
/// enlarged to full size and refined there. Tiles of the reference replace the enlarged base where
/// more than a share of their pixels differ by over 8 levels. Crops of the worst tile go in
/// `build/tile-probe/index.html`. Files: LIGHTSMITH_TILE_FILES (paths, ':'-separated).
final class TileProbeTests: XCTestCase {
    static let regions: [MaskRegion] = [.person, .subject, .greenery, .buildings, .sky, .windows]
    static let tileSides = [256, 512]
    static let shares = [0.005, 0.01, 0.05]

    func testTiles() throws {
        guard let list = ProcessInfo.processInfo.environment["LIGHTSMITH_TILE_FILES"] else { throw XCTSkip("Set LIGHTSMITH_TILE_FILES.") }
        let files = list.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/tile-probe")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report = "TILE PROBE: refined at 1500 and enlarged vs refined at full size\n"
        var html = """
            <html><body style='background:#222;color:#ddd;font:12px -apple-system'><h2>Refined masks: 1500 px enlarged vs full size</h2>
            <p>Each row, the tile (256 px at full size) where they differ most, shown at 2×: the picture; the region at −2 EV with the
            full-size mask; with the 1500 px mask enlarged; the full-size mask; the enlarged mask.</p>
            """
        var summary: [String: [(tiles: Int, kb: Double, over8: Double, before8: Double)]] = [:]
        for url in files {
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            let reading = PhotoReading(reference: source)
            let masks = try reading.masks
            let small = try reading.decoded
            let smallGuide = EditRenderer.maskGuide(small)
            let clock = ContinuousClock()
            var full: CIImage!
            let decodeTime = try clock.measure {
                full = AutoAdjust.Scene.held(try EditRenderer.decode(source, settings: ReferenceDecode.settings(for: source), scale: 1))
            }
            let fullBefore = full!
            // The full-size decode can hold non-finite pixels (6 on the portrait 9228767335, none at
            // 1500 px); shrinking and blurring spread them into blocks where the gate drops the mask.
            if let k = MetalKernels.colorKernels(Self.finiteSource, label: "Probe finite")["probeFinite"] {
                full = AutoAdjust.Scene.held(k.apply(extent: full.extent, arguments: [full])!)
            }
            let guide = EditRenderer.maskGuide(full)
            let rect = guide.extent.integral
            let w = Int(rect.width), h = Int(rect.height)
            report += String(format: "\n%@ %d×%d (full-size decode %.2f s):\n", name, w, h, decodeTime / .seconds(1))
            func badPixels(_ image: CIImage) -> String {
                let r = image.extent.integral, n = Int(r.width) * Int(r.height)
                var px = [Float](repeating: 0, count: n * 4)
                EditRenderer.context.render(image, toBitmap: &px, rowBytes: Int(r.width) * 16, bounds: r, format: .RGBAf, colorSpace: nil)
                let nan = px.filter { !$0.isFinite }.count, neg = px.filter { $0 < 0 }.count
                return "\(nan) non-finite, \(neg) negative of \(n * 4), min \(px.filter(\.isFinite).min() ?? 0), max \(px.filter(\.isFinite).max() ?? 0)"
            }
            if let wk = EdgeBlend.Work(guide.extent) {
                let light = guide.applyingFilter("CISRGBToneCurveToLinear")
                report += "  decoded: \(badPixels(fullBefore))\n  full: \(badPixels(full))\n  light shrunk: \(badPixels(wk.shrink(light)))\n"
                report += "  1500 light: \(badPixels(smallGuide.applyingFilter("CISRGBToneCurveToLinear")))\n"
            }
            for region in Self.regions {
                guard let laid = EditRenderer.maskImage(region, masks: masks, guide: smallGuide), let raw = EditRenderer.eightBit(laid),
                      EditRenderer.mean(raw) > 0.002 else { continue }
                let base = try XCTUnwrap(EditRenderer.eightBit(Self.refined(region, raw, guide: smallGuide, masks: masks)))
                let enlarged = EditRenderer.upsample(base, guide: guide)
                var reference: CIImage!
                let input = EditRenderer.eightBit(EditRenderer.upsample(raw, guide: guide))!
                let refineTime = clock.measure {
                    reference = EditRenderer.eightBit(Self.refined(region, input, guide: guide, masks: masks))
                }
                let a = BakedEdgeProbeTests.levels(reference, rect), b = BakedEdgeProbeTests.levels(enlarged, rect)
                let before = BakedEdgeProbeTests.compare(a, b)
                let rawKB = Double(Self.pngSize(raw)) / 1024, baseKB = Double(Self.pngSize(base)) / 1024
                let fullKB = Double(MaskFile.encodePNG(Data(a), width: w, height: h)?.count ?? 0) / 1024
                report += String(format: "  %@ (%@): raw %.0f KB, base %.0f KB, whole full-size %.0f KB as PNG; full-size refine %.2f s; enlarged vs full: mean %.2f, %.3f%% > 8, %.3f%% > 32, largest %d\n",
                                 region.rawValue, region.deepExposure ? "edge blend" : "matting", rawKB, baseKB, fullKB, refineTime / .seconds(1),
                                 before.mean, before.over8 * 100, before.over32 * 100, before.largest)
                var worstTiles: [(Int, Int)] = []
                for side in Self.tileSides {
                    let cols = (w + side - 1) / side, rows = (h + side - 1) / side
                    var tiles: [(x: Int, y: Int, share: Double, sum: Int)] = []
                    for ty in 0..<rows {
                        for tx in 0..<cols {
                            var over = 0, sum = 0, n = 0
                            for y in (ty * side)..<min((ty + 1) * side, h) {
                                for x in (tx * side)..<min((tx + 1) * side, w) {
                                    let d = abs(Int(a[y * w + x]) - Int(b[y * w + x]))
                                    sum += d
                                    if d > 8 { over += 1 }
                                    n += 1
                                }
                            }
                            tiles.append((tx, ty, Double(over) / Double(n), sum))
                        }
                    }
                    if side == 512 { worstTiles = tiles.sorted { $0.sum > $1.sum }.prefix(3).filter { $0.sum > 0 }.map { ($0.x, $0.y) } }
                    for share in Self.shares {
                        let kept = tiles.filter { $0.share > share }
                        var patched = b, bytes = 0
                        for t in kept {
                            let x0 = t.x * side, y0 = t.y * side, x1 = min(x0 + side, w), y1 = min(y0 + side, h)
                            var tile = Data(capacity: (x1 - x0) * (y1 - y0))
                            for y in y0..<y1 {
                                patched.replaceSubrange((y * w + x0)..<(y * w + x1), with: a[(y * w + x0)..<(y * w + x1)])
                                tile.append(contentsOf: a[(y * w + x0)..<(y * w + x1)])
                            }
                            bytes += MaskFile.encodePNG(tile, width: x1 - x0, height: y1 - y0)?.count ?? 0
                        }
                        let after = BakedEdgeProbeTests.compare(a, patched)
                        report += String(format: "    tiles %d px, kept over %.1f%%: %d of %d, %.0f KB; then mean %.2f, %.3f%% > 8, %.3f%% > 32, largest %d\n",
                                         side, share * 100, kept.count, tiles.count, Double(bytes) / 1024, after.mean, after.over8 * 100,
                                         after.over32 * 100, after.largest)
                        summary["\(region.rawValue) \(side) \(String(format: "%.1f%%", share * 100))", default: []].append((kept.count, Double(bytes) / 1024, after.over8, before.over8))
                    }
                }
                // Crops: the three 512 px tiles where they differ most, at 1×.
                let crops: [(CGRect, Double)] = worstTiles.map { t in
                    (CGRect(x: rect.minX + CGFloat(t.0 * 512), y: rect.maxY - CGFloat(t.1 * 512) - 512, width: 512, height: 512).intersection(rect), 1)
                }
                for (n, (crop, zoom)) in crops.enumerated() {
                let stem = "\(name)-\(region.rawValue)-\(n)"
                let picture = full.applyingFilter("CILinearToSRGBToneCurve")
                func pulled(_ mask: CIImage) -> CIImage {
                    full.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -2])
                        .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: full, kCIInputMaskImageKey: mask])
                        .applyingFilter("CILinearToSRGBToneCurve")
                }
                let panels: [(String, CIImage, Bool)] = [("picture", picture, true), ("full-pulled", pulled(reference), true),
                                                        ("enlarged-pulled", pulled(enlarged), true), ("full-mask", reference, false),
                                                        ("enlarged-mask", enlarged, false), ("input", input, false),
                                                        ("ungated", region.deepExposure ? input : GuidedMatte.refine(input, guide: guide, { var g = RefinementTimings.matting; g.gate = nil; return g }()), false)]
                var extra: [(String, CIImage, Bool)] = []
                if !region.deepExposure, let w = EdgeBlend.Work(guide.extent) {
                    let small = w.shrink(input), g = RefinementTimings.matting
                    let r = max(1, g.growReach * w.long), d = max(1, g.protectDepth * w.long)
                    let near = w.blurred(small.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: r]).cropped(to: w.rect), r / 2)
                    let deep = w.blurred(small.clampedToExtent().applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: d]).cropped(to: w.rect), d / 3)
                    let light = guide.applyingFilter("CISRGBToneCurveToLinear")
                    if let (inside, outside) = EdgeBlend.sides(w.shrink(light), small, w) {
                        extra = [("near", w.enlarge(w.rendered(near)), false), ("deep", w.enlarge(w.rendered(deep)), false),
                                 ("inside", w.enlarge(w.rendered(inside)).applyingFilter("CILinearToSRGBToneCurve"), true),
                                 ("outside", w.enlarge(w.rendered(outside)).applyingFilter("CILinearToSRGBToneCurve"), true)]
                    }
                }
                for (label, image, colour) in panels + extra {
                    try Self.png(image, crop, out.appendingPathComponent("\(stem)-\(label).png"), colour: colour, zoom: zoom)
                }
                html += "<p>\(name) \(region.rawValue) (tile \(n + 1) of the 3 that differ most): "
                    + String(format: "%.3f%% of the frame over 8 levels before tiles", before.over8 * 100)
                    + "</p>" + panels.map { "<img src='\(stem)-\($0.0).png' width=360 title='\($0.0)'>" }.joined(separator: " ")
                }
            }
        }
        report += "\nSUMMARY per region and setting: photos, tiles median (max), KB median (max), share over 8 before → after (median):\n"
        for key in summary.keys.sorted() {
            let v = summary[key]!
            func median(_ x: [Double]) -> Double { x.sorted()[x.count / 2] }
            report += String(format: "  %@: %d photos, tiles %.0f (%d), %.0f KB (%.0f), %.3f%% → %.3f%%\n", key, v.count,
                             median(v.map { Double($0.tiles) }), v.map(\.tiles).max()!, median(v.map(\.kb)), v.map(\.kb).max()!,
                             median(v.map(\.before8)) * 100, median(v.map(\.over8)) * 100)
        }
        html += "</body></html>"
        try html.write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try report.write(to: out.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        print(report)
    }

    /// Middle sizes: the mask refined at a long edge between 1500 px and full size, stored there,
    /// and enlarged to full size as renders do; against full-size matting without the gate (what
    /// the picture's edges hold) and with it. PNG sizes, the differences, and crops of the tiles
    /// where 1500 px loses most. Files: LIGHTSMITH_TILE_FILES; out: `build/middle-probe`.
    static let middleSizes: [Double] = [1500, 2000, 2448, 3000]

    func testMiddleSizes() throws {
        guard let list = ProcessInfo.processInfo.environment["LIGHTSMITH_TILE_FILES"] else { throw XCTSkip("Set LIGHTSMITH_TILE_FILES.") }
        let files = list.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/middle-probe")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let finite = MetalKernels.colorKernels(Self.finiteSource, label: "Probe finite")["probeFinite"]!
        var report = "MIDDLE SIZES: refined at a long edge, enlarged to full size; against full-size matting without the gate and with it\n"
        var html = "<html><body style='background:#222;color:#ddd;font:12px -apple-system'><h2>Refined masks stored at middle sizes</h2>"
            + "<p>Each row, a 512 px tile at full size where the 1500 px mask loses most against full-size matting without the gate: "
            + "the picture; full size, ungated; " + Self.middleSizes.map { "\(Int($0)) px enlarged" }.joined(separator: "; ") + "; full size, gated.</p>"
        // Per region kind and size: KB, % over 8 against ungated full, against gated full.
        var summary: [String: [(kb: Double, ungated: Double, gated: Double)]] = [:]
        let clock = ContinuousClock()
        for url in files {
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            let reading = PhotoReading(reference: source)
            let masks = try reading.masks
            let smallGuide = EditRenderer.maskGuide(try reading.decoded)
            let settings = ReferenceDecode.settings(for: source)
            func decoded(_ scale: Double) throws -> CIImage {
                let d = AutoAdjust.Scene.held(try EditRenderer.decode(source, settings: settings, scale: scale))
                return AutoAdjust.Scene.held(finite.apply(extent: d.extent, arguments: [d])!)
            }
            let full = try decoded(1)
            let guide = EditRenderer.maskGuide(full)
            let rect = guide.extent.integral
            let w = Int(rect.width), h = Int(rect.height), long = Double(max(w, h))
            var guides: [Double: CIImage] = [1500: smallGuide]
            var decodeTimes: [Double: Double] = [:]
            for size in Self.middleSizes where size != 1500 {
                var g: CIImage!
                decodeTimes[size] = try clock.measure { g = EditRenderer.maskGuide(try decoded(size / long)) } / .seconds(1)
                guides[size] = g
            }
            report += "\n\(name) \(w)×\(h); decodes " + Self.middleSizes.dropFirst().map { s in
                let e = guides[s]!.extent
                return String(format: "%.0f×%.0f %.2f s", e.width, e.height, decodeTimes[s]!)
            }.joined(separator: ", ") + ":\n"
            for region in Self.regions {
                guard let laid = EditRenderer.maskImage(region, masks: masks, guide: smallGuide), let raw = EditRenderer.eightBit(laid),
                      EditRenderer.mean(raw) > 0.002 else { continue }
                let fullInput = EditRenderer.eightBit(EditRenderer.upsample(raw, guide: guide))!
                let gatedFull = EditRenderer.eightBit(Self.refined(region, fullInput, guide: guide, masks: masks))!
                let ungatedFull = region.deepExposure ? gatedFull
                    : EditRenderer.eightBit(GuidedMatte.refine(fullInput, guide: guide, { var g = RefinementTimings.matting; g.gate = nil; return g }()))!
                let u = BakedEdgeProbeTests.levels(ungatedFull, rect), g = BakedEdgeProbeTests.levels(gatedFull, rect)
                let fullKB = Double(MaskFile.encodePNG(Data(g), width: w, height: h)?.count ?? 0) / 1024
                report += String(format: "  %@ (%@): full size gated %.0f KB", region.rawValue, region.deepExposure ? "edge blend" : "matting", fullKB)
                if !region.deepExposure {
                    let c = BakedEdgeProbeTests.compare(u, g)
                    report += String(format: ", gated vs ungated %.3f%% > 8", c.over8 * 100)
                }
                report += "\n"
                var enlargedBySize: [Double: CIImage] = [:], losses: [Int] = []
                for size in Self.middleSizes {
                    let sg = guides[size]!
                    let input = size == 1500 ? raw : EditRenderer.eightBit(EditRenderer.upsample(raw, guide: sg))!
                    var stored: CIImage!
                    let t = clock.measure { stored = EditRenderer.eightBit(Self.refined(region, input, guide: sg, masks: masks))! }
                    let enlarged = EditRenderer.upsample(stored, guide: guide)
                    enlargedBySize[size] = enlarged
                    // Plain enlargement (Lanczos), not along the picture's edges.
                    let plain = stored.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: rect.width / stored.extent.width,
                                                                                            kCIInputAspectRatioKey: (rect.height / stored.extent.height) / (rect.width / stored.extent.width)])
                    let pl = BakedEdgeProbeTests.compare(g, BakedEdgeProbeTests.levels(plain.cropped(to: rect), rect))
                    report += String(format: "    %4.0f plain enlarge vs gated full: mean %.2f, %.3f%% > 8\n", size, pl.mean, pl.over8 * 100)
                    if region.deepExposure, size == 2448 { enlargedBySize[-1] = plain }
                    let e = BakedEdgeProbeTests.levels(enlarged, rect)
                    let vsU = BakedEdgeProbeTests.compare(u, e), vsG = BakedEdgeProbeTests.compare(g, e)
                    let kb = Double(Self.pngSize(stored)) / 1024
                    report += String(format: "    %4.0f: %4.0f KB, refine %.2f s; enlarged vs ungated full mean %.2f, %.3f%% > 8, %.3f%% > 32; vs gated full mean %.2f, %.3f%% > 8\n",
                                     size, kb, t / .seconds(1), vsU.mean, vsU.over8 * 100, vsU.over32 * 100, vsG.mean, vsG.over8 * 100)
                    let kind = region.deepExposure ? "edge blend" : "matting"
                    summary["\(kind) \(Int(size))", default: []].append((kb, vsU.over8, vsG.over8))
                    if size == 1500 {
                        // Per 512 px tile, the 1500 px mask's loss against ungated full size.
                        let cols = (w + 511) / 512, rows = (h + 511) / 512
                        losses = [Int](repeating: 0, count: cols * rows)
                        for y in 0..<h { for x in 0..<w { losses[(y / 512) * cols + x / 512] += abs(Int(u[y * w + x]) - Int(e[y * w + x])) } }
                    }
                }
                summary["\(region.deepExposure ? "edge blend" : "matting") full", default: []].append((fullKB, 0, 0))
                let cols = (w + 511) / 512
                let worst = losses.indices.sorted { losses[$0] > losses[$1] }.prefix(2).filter { losses[$0] > 0 }
                // For the learned-matting spike (LIGHTSMITH_ML_OUT): the picture, the region's mask as
                // laid at 1500 and enlarged (the input), ours at 2448 enlarged and at full size, and
                // the tiles (x, y from the top left, 512 px).
                if let mlDir = ProcessInfo.processInfo.environment["LIGHTSMITH_ML_OUT"] {
                    let dir = URL(fileURLWithPath: mlDir).appendingPathComponent(name)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let picURL = dir.appendingPathComponent("picture.png")
                    if !FileManager.default.fileExists(atPath: picURL.path) {
                        try Self.png(full.applyingFilter("CILinearToSRGBToneCurve"), rect, picURL, colour: true, zoom: 1)
                    }
                    try Self.png(fullInput, rect, dir.appendingPathComponent("\(region.rawValue)-input.png"), colour: false, zoom: 1)
                    try Self.png(enlargedBySize[2448]!, rect, dir.appendingPathComponent("\(region.rawValue)-ours2448.png"), colour: false, zoom: 1)
                    try Self.png(gatedFull, rect, dir.appendingPathComponent("\(region.rawValue)-oursfull.png"), colour: false, zoom: 1)
                    let tiles = worst.map { "[\(($0 % cols) * 512), \(($0 / cols) * 512)]" }.joined(separator: ", ")
                    try "{\"tiles\": [\(tiles)], \"deepExposure\": \(region.deepExposure)}".write(to: dir.appendingPathComponent("\(region.rawValue).json"), atomically: true, encoding: .utf8)
                }
                for (n, t) in worst.enumerated() {
                    let crop = CGRect(x: rect.minX + CGFloat((t % cols) * 512), y: rect.maxY - CGFloat((t / cols) * 512) - 512, width: 512, height: 512).intersection(rect)
                    let stem = "\(name)-\(region.rawValue)-\(n)"
                    let panels: [(String, CIImage, Bool)] = [("picture", full.applyingFilter("CILinearToSRGBToneCurve"), true), ("ungated", ungatedFull, false)]
                        + Self.middleSizes.map { ("\(Int($0))", enlargedBySize[$0]!, false) } + [("gated", gatedFull, false)]
                        + (enlargedBySize[-1].map { [("2448-plain", $0, false)] } ?? [])
                    for (label, image, colour) in panels {
                        try Self.png(image, crop, out.appendingPathComponent("\(stem)-\(label).png"), colour: colour, zoom: 1)
                    }
                    html += "<p>\(name) \(region.rawValue), tile \(n + 1)</p>" + panels.map { "<img src='\(stem)-\($0.0).png' width=256 title='\($0.0)'>" }.joined(separator: " ")
                }
            }
        }
        report += "\nSUMMARY, medians over photos and regions: KB, % over 8 vs ungated full, % over 8 vs gated full\n"
        func median(_ x: [Double]) -> Double { x.sorted()[x.count / 2] }
        for key in summary.keys.sorted() {
            let v = summary[key]!
            report += String(format: "  %@: %d, %.0f KB (max %.0f), %.3f%%, %.3f%%\n", key, v.count, median(v.map(\.kb)), v.map(\.kb).max()!,
                             median(v.map(\.ungated)) * 100, median(v.map(\.gated)) * 100)
        }
        html += "</body></html>"
        try html.write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try report.write(to: out.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        print(report)
    }

    /// `mask` refined over `guide` as M4b would: Edge blend for regions blended in stops, gated
    /// matting for the rest (`RefinementTimings`).
    static func refined(_ region: MaskRegion, _ mask: CIImage, guide: CIImage, masks: EditMasks) -> CIImage {
        if region.deepExposure {
            let s = EdgeBlend.settings(region, classes: masks.classes)
                ?? .init(reach: 0.006, grow: false, depth: region == .sky ? 3 : 0.5, contrast: 0.03...0.08, measure: .colour, brighterInside: true)
            return EdgeBlend.refine(mask, guide: guide, s)
        }
        // At full size (LIGHTSMITH_TILE_NATIVE=1): fitted at the picture's own size, the window
        // scaled to cover the same share of the frame, not fitted at 1536 and applied there.
        var g = RefinementTimings.matting
        let long = max(guide.extent.width, guide.extent.height)
        if ProcessInfo.processInfo.environment["LIGHTSMITH_TILE_NATIVE"] != nil, long > 2000 {
            g.radius *= long / g.workingLongEdge
            g.workingLongEdge = long
        }
        return GuidedMatte.refine(mask, guide: guide, g)
    }

    static let finiteSource = """
        #include <CoreImage/CoreImage.h>
        using namespace metal;
        [[stitchable]] float4 probeFinite(coreimage::sample_t p) {
            return float4(select(float3(0), p.rgb, isfinite(p.rgb)), 1);
        }
        """

    static func pngSize(_ mask: CIImage) -> Int {
        let rect = mask.extent.integral
        let px = BakedEdgeProbeTests.levels(mask, rect)
        return MaskFile.encodePNG(Data(px), width: Int(rect.width), height: Int(rect.height))?.count ?? 0
    }

    /// `crop` of `image` at `zoom`×, nearest neighbour.
    static func png(_ image: CIImage, _ crop: CGRect, _ url: URL, colour: Bool, zoom: Double) throws {
        let placed = image.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .samplingNearest().transformed(by: CGAffineTransform(scaleX: zoom, y: zoom))
        let e = CGRect(x: 0, y: 0, width: crop.width * zoom, height: crop.height * zoom)
        if colour {
            try EditRenderer.context.writePNGRepresentation(of: placed.cropped(to: e), to: url, format: .RGBA8, colorSpace: SRGB.space)
        } else {
            try EditRenderer.context.writePNGRepresentation(of: placed.cropped(to: e), to: url, format: .L8,
                                                            colorSpace: CGColorSpace(name: CGColorSpace.linearGray)!)
        }
    }
}
