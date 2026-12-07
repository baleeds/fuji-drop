import CoreImage
import XCTest
@testable import FujiDropKit

/// Mask edge refinements side by side (`docs/MASK-REFINEMENT-RESEARCH.md`): a photo as Auto sets
/// it with one region's own edits cleared, and the same with that region at −2 EV, rendered once
/// per method, with crops: one row per method, the original, the region at −2 EV, the mask over
/// the original in red, and the mask (2×).
///
/// - `FUJIDROP_TEST_RAF`, `FUJIDROP_TEST_OUT`, `FUJIDROP_TEST_LABEL` (default "now").
/// - `FUJIDROP_EDGE_REGION`: a `MaskRegion` raw value (default sky).
/// - `FUJIDROP_EDGE_METHODS`: ";"-separated, each `unsnapped`, `none`, `rule`, `current`, or
///   `luma|colour|distance:reach:grow|shrink:depth:low:high[:brighter]` (default `none;current`).
/// - `FUJIDROP_TEST_CROPS`: "x,y,side;…", the crops' centres 0…1 from the top left, side in px.
final class EdgeBlendProbeTests: XCTestCase {
    func testEdges() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["FUJIDROP_TEST_RAF"], let out = env["FUJIDROP_TEST_OUT"] else {
            throw XCTSkip("Set FUJIDROP_TEST_RAF and FUJIDROP_TEST_OUT.")
        }
        let folder = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: path)
        let name = url.deletingPathExtension().lastPathComponent, label = env["FUJIDROP_TEST_LABEL"] ?? "now"
        let region = try XCTUnwrap(MaskRegion(rawValue: env["FUJIDROP_EDGE_REGION"] ?? "sky"))
        // A "+clean" suffix: with decontaminated edits (`EdgeBlend.decontaminated`).
        let methods = try (env["FUJIDROP_EDGE_METHODS"] ?? "none;current").split(separator: ";").map { spec in
            let clean = spec.hasSuffix("+clean"), name = clean ? String(spec.dropLast(6)) : String(spec)
            return (String(spec), try XCTUnwrap(Self.method(name), "method \(spec)"), clean)
        }
        let crops: [(Double, Double, Double)] = (env["FUJIDROP_TEST_CROPS"] ?? "").split(separator: ";").compactMap {
            let v = $0.split(separator: ",").compactMap { Double($0) }
            return v.count == 3 ? (v[0], v[1], v[2]) : nil
        }

        let source = try EditRenderer.Source(url: url)
        let start = EditSettings.unedited(source)
        let masks = try EditMasks.measure(source, baseExposure: start.baseExposure)
        var original = try AutoAdjust.solve(source, settings: start).withRegions(masks).settings
        original[region] = EditSettings.MaskAdjustments()
        var s = original
        s[region].exposure = Self.exposure
        print("EDGEPROBE \(name) \(region): \(SceneClassifier.describe(masks.classes)), sky range \(SkyRange.mode(masks.classes))")
        let decoded = try EditRenderer.decodeLinear(source, settings: s)
        // The scores from a render at about 1500 px (the crops alone at full size).
        let scale = source.scale(forLongEdge: 1500)
        let small = try EditRenderer.decodeLinear(source, settings: s, scale: scale).insertingIntermediate()
        var allDown = original
        allDown.exposure += Self.exposure
        let smallAllDown = try EditRenderer.decodeLinear(source, settings: allDown, scale: scale)
        // `FUJIDROP_DECONTAM_SIDE`: brighter, darker or either, for every region (`EdgeBlend.side`).
        EdgeBlend.probeSide = env["FUJIDROP_DECONTAM_SIDE"].flatMap { ["brighter": .brighter, "darker": .darker, "either": .either][$0] }
        defer { (EdgeBlend.probe, EdgeBlend.probeDecontaminate, EdgeBlend.probeSide) = ([:], nil, nil) }

        let plain = EditRenderer.finish(decoded, settings: original, masks: masks).insertingIntermediate()
        let smallPlain = EditRenderer.finish(small, settings: original, masks: masks).insertingIntermediate()
        // The whole frame at −2 EV: what the region's pixels should become.
        let smallIdeal = EditRenderer.finish(smallAllDown, settings: allDown, masks: masks).insertingIntermediate()
        var rows: [(picture: CIImage, mask: CIImage)] = []
        var first: [Float]?, reference: CIImage?
        for (spec, method, clean) in methods {
            (EdgeBlend.probe, EdgeBlend.probeDecontaminate) = ([region: method], clean)
            let r = EditRenderer.finishWithGuide(decoded, settings: s, masks: masks)
            let mask = try XCTUnwrap(EditRenderer.maskImage(region, masks: masks, guide: r.guide))
                .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            rows.append((r.picture, mask))
            if env["FUJIDROP_TEST_MASKS"] != nil {
                try write(mask, type: "public.png", to: folder.appendingPathComponent("\(name)-\(label)-\(Self.slug(spec))-mask.png"))
            }
            let t0 = Date()
            let rs = EditRenderer.finishWithGuide(small, settings: s, masks: masks)
            let smallPicture = rs.picture.insertingIntermediate()
            let smallMask = try XCTUnwrap(EditRenderer.maskImage(region, masks: masks, guide: rs.guide))
                .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)]).insertingIntermediate()
            // How far each method's mask is from the first's: mean, and the share of pixels over 0.1 apart.
            let m = EditRenderer.rgbaFloats(smallMask, bounds: smallMask.extent.integral, colorSpace: nil)
            if let f = first {
                var sum = 0.0, over = 0
                for i in stride(from: 0, to: m.count, by: 4) {
                    let d = abs(Double(m[i] - f[i]))
                    sum += d
                    if d > 0.1 { over += 1 }
                }
                let n = Double(m.count / 4)
                print(String(format: "EDGEPROBE %@ vs %@: mean %.4f, %.2f%% over 0.1", spec, methods[0].0, sum / n, 100 * Double(over) / n))
            } else { (first, reference) = (m, smallMask) }
            let t = try Self.trace(smallPicture, original: smallPlain, mask: smallMask)
            let u = try Self.uneven(smallPicture, original: smallPlain, ideal: smallIdeal, reference: reference ?? smallMask)
            print(String(format: "EDGEPROBE trace %@: %.2f added rim or halo (luma, 0–100) over the edge band, %.2f%% of it over 2",
                         spec, t.mean, t.share * 100))
            print(String(format: "EDGEPROBE uneven %@: missed %.1f%%, spill %.1f%% (%.1f s)", spec, u.missed * 100, u.spill * 100,
                         Date().timeIntervalSince(t0)))
        }
        for (i, c) in crops.enumerated() {
            try writeGrid(rows, original: plain, at: c, to: folder.appendingPathComponent("\(name)-\(label)-crop\(i).png"))
        }
        // `FUJIDROP_TEST_NOWHOLE`: no whole-frame grid (it renders every method at full size).
        if env["FUJIDROP_TEST_NOWHOLE"] == nil { try writeGrid(rows, original: plain, at: nil, to: folder.appendingPathComponent("\(name)-\(label)-whole.jpg")) }
    }

    /// What a region's edit leaves at its edges: over the band where the mask is 0.05–0.95, how
    /// far each pixel of `edited` falls below both its nearby region (mask over 0.95) and its
    /// nearby outside (under 0.05), or rises above both (a rim, a halo), in luma (0–100); less the
    /// same of `original`, so dark branches and the like that are there anyway don't count. At
    /// 1200 px on the long edge, the sides averaged over a 13 px box.
    static func trace(_ edited: CIImage, original: CIImage, mask: CIImage) throws -> (mean: Double, share: Double) {
        let e = edited.extent, k = 1200 / max(e.width, e.height)
        let w = Int((e.width * k).rounded()), h = Int((e.height * k).rounded()), n = w * h
        func small(_ image: CIImage) -> CIImage {
            image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        func lumas(_ image: CIImage) -> [Double] {
            var px = [UInt8](repeating: 0, count: n * 4)
            EditRenderer.context.render(small(image), toBitmap: &px, rowBytes: w * 4, bounds: bounds, format: .RGBA8, colorSpace: SRGB.space)
            return (0..<n).map { (0.2126 * Double(px[$0 * 4]) + 0.7152 * Double(px[$0 * 4 + 1]) + 0.0722 * Double(px[$0 * 4 + 2])) / 2.55 }
        }
        let a = lumas(edited), o = lumas(original)
        var m = [Float](repeating: 0, count: n)
        EditRenderer.context.render(small(mask), toBitmap: &m, rowBytes: w * 4, bounds: bounds, format: .Rf, colorSpace: nil)
        // Box means of v over pixels with weight, by summed-area tables.
        func boxMean(_ v: [Double], _ weight: [Double], r: Int) -> [Double] {
            var sv = [Double](repeating: 0, count: (w + 1) * (h + 1)), sw = sv
            for y in 0..<h { for x in 0..<w {
                let i = y * w + x, j = (y + 1) * (w + 1) + x + 1
                sv[j] = v[i] * weight[i] + sv[j - 1] + sv[j - w - 1] - sv[j - w - 2]
                sw[j] = weight[i] + sw[j - 1] + sw[j - w - 1] - sw[j - w - 2]
            } }
            var out = [Double](repeating: -1, count: n)
            for y in 0..<h { for x in 0..<w {
                let x0 = max(x - r, 0), x1 = min(x + r + 1, w), y0 = max(y - r, 0), y1 = min(y + r + 1, h)
                func at(_ t: [Double]) -> Double { t[y1 * (w + 1) + x1] - t[y0 * (w + 1) + x1] - t[y1 * (w + 1) + x0] + t[y0 * (w + 1) + x0] }
                let ww = at(sw)
                if ww > 0.5 { out[y * w + x] = at(sv) / ww }
            } }
            return out
        }
        let inW = m.map { $0 > 0.95 ? 1.0 : 0.0 }, outW = m.map { $0 < 0.05 ? 1.0 : 0.0 }
        func rim(_ v: [Double]) -> [Double] {
            let i = boxMean(v, inW, r: 6), o = boxMean(v, outW, r: 6)
            return (0..<n).map { p in
                guard i[p] >= 0, o[p] >= 0 else { return 0 }
                return max(0, min(i[p], o[p]) - v[p]) + max(0, v[p] - max(i[p], o[p]))
            }
        }
        let ra = rim(a), ro = rim(o)
        var sum = 0.0, count = 0, over = 0
        for p in 0..<n where m[p] > 0.05 && m[p] < 0.95 {
            let d = max(0, ra[p] - ro[p])
            sum += d; count += 1
            if d > 2 { over += 1 }
        }
        return count == 0 ? (0, 0) : (sum / Double(count), Double(over) / Double(count))
    }

    /// How evenly the region's edit landed near its edge. Pixels near the edge (both sides of
    /// `reference`, the first method's mask, are within 15 px at 1200 px) are judged by colour:
    /// like the region's local colour (within 30% of the way to the outside's), or like the
    /// outside's. Region-like pixels should be as `ideal` (the whole frame at the region's
    /// exposure): `missed` is how much of the way from `original` to it they fell short. Outside-
    /// like pixels should stay as `original`: `spill` is how much of that way they moved. Both
    /// 0–1, in linear luma, averaged over those pixels.
    static func uneven(_ edited: CIImage, original: CIImage, ideal: CIImage, reference: CIImage) throws -> (missed: Double, spill: Double) {
        let e = original.extent, k = 1200 / max(e.width, e.height)
        let w = Int((e.width * k).rounded()), h = Int((e.height * k).rounded()), n = w * h
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        func small(_ image: CIImage) -> CIImage {
            image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        }
        func rgb(_ image: CIImage) -> [Double] {
            var px = [UInt8](repeating: 0, count: n * 4)
            EditRenderer.context.render(small(image), toBitmap: &px, rowBytes: w * 4, bounds: bounds, format: .RGBA8, colorSpace: SRGB.space)
            return px.map { Double($0) / 255 }
        }
        func linearLuma(_ c: [Double], _ i: Int) -> Double {
            func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(c[i * 4]) + 0.7152 * lin(c[i * 4 + 1]) + 0.0722 * lin(c[i * 4 + 2])
        }
        let ed = rgb(edited), or = rgb(original), id = rgb(ideal)
        var m = [Float](repeating: 0, count: n)
        EditRenderer.context.render(small(reference), toBitmap: &m, rowBytes: w * 4, bounds: bounds, format: .Rf, colorSpace: nil)
        // Box means of the original's colour over sure-inside and sure-outside pixels.
        let r = 15
        func means(_ weight: (Float) -> Double) -> [[Double]] {
            var out: [[Double]] = []
            for ch in 0..<3 {
                var sv = [Double](repeating: 0, count: (w + 1) * (h + 1)), sw = sv
                for y in 0..<h { for x in 0..<w {
                    let i = y * w + x, j = (y + 1) * (w + 1) + x + 1, wt = weight(m[i])
                    sv[j] = or[i * 4 + ch] * wt + sv[j - 1] + sv[j - w - 1] - sv[j - w - 2]
                    sw[j] = wt + sw[j - 1] + sw[j - w - 1] - sw[j - w - 2]
                } }
                var mean = [Double](repeating: -1, count: n)
                for y in 0..<h { for x in 0..<w {
                    let x0 = max(x - r, 0), x1 = min(x + r + 1, w), y0 = max(y - r, 0), y1 = min(y + r + 1, h)
                    func at(_ t: [Double]) -> Double { t[y1 * (w + 1) + x1] - t[y0 * (w + 1) + x1] - t[y1 * (w + 1) + x0] + t[y0 * (w + 1) + x0] }
                    let ww = at(sw)
                    if ww > 3 { mean[y * w + x] = at(sv) / ww }
                } }
                out.append(mean)
            }
            return out
        }
        let inside = means { $0 > 0.95 ? 1 : 0 }, outside = means { $0 < 0.05 ? 1 : 0 }
        var missed = 0.0, nm = 0, spill = 0.0, ns = 0
        for p in 0..<n {
            guard inside[0][p] >= 0, outside[0][p] >= 0 else { continue }
            let a = (0..<3).map { inside[$0][p] }, b = (0..<3).map { outside[$0][p] }, c = (0..<3).map { or[p * 4 + $0] }
            func dist(_ u: [Double], _ v: [Double]) -> Double { sqrt(zip(u, v).map { ($0 - $1) * ($0 - $1) }.reduce(0, +)) }
            let sep = dist(a, b)
            guard sep > 0.08 else { continue }
            let lo = linearLuma(or, p), li = linearLuma(id, p), le = linearLuma(ed, p), span = lo - li
            guard span > 0.1 * lo, span > 0.002 else { continue }
            if dist(c, a) < 0.3 * sep { missed += min(max((le - li) / span, 0), 1); nm += 1 }
            else if dist(c, b) < 0.3 * sep { spill += min(max((lo - le) / span, 0), 1); ns += 1 }
        }
        return (nm == 0 ? 0 : missed / Double(nm), ns == 0 ? 0 : spill / Double(ns))
    }

    static func method(_ spec: String) -> EdgeBlend.Method? {
        if spec == "none" { return EdgeBlend.Method.none }
        if spec == "unsnapped" { return .unsnapped }
        if spec == "rule" { return .rule }
        if spec.hasPrefix("matte:"), let reach = Double(spec.dropFirst(6)) { return .matte(reach) }
        // gmg:band:radius:eps: gated, linear, the region's side (`GuidedMatte.Settings.gate`).
        if spec.hasPrefix("gmg:") {
            let p = spec.split(separator: ":").map(String.init)
            guard p.count == 4, let band = Double(p[1]), let radius = Double(p[2]), let eps = Double(p[3]) else { return nil }
            var g = GuidedMatte.Settings(band: band, radius: radius, eps: eps, linear: true)
            g.gate = EdgeBlend.Side.either
            return .guided(g)
        }
        // gma:band:eps:lin|enc: adaptive, radii 8/16/32 (`GuidedMatte.refineAdaptive`).
        if spec.hasPrefix("gma:") {
            let p = spec.split(separator: ":").map(String.init)
            guard p.count == 4, let band = Double(p[1]), let eps = Double(p[2]) else { return nil }
            var g = GuidedMatte.Settings(band: band, radius: 16, eps: eps, linear: p[3] == "lin")
            g.radii = [8, 16, 32]
            return .guided(g)
        }
        // gm:band:radius:eps:lin|enc[:working long edge]
        if spec.hasPrefix("gm:") {
            let p = spec.split(separator: ":").map(String.init)
            guard p.count >= 5, let band = Double(p[1]), let radius = Double(p[2]), let eps = Double(p[3]) else { return nil }
            var g = GuidedMatte.Settings(band: band, radius: radius, eps: eps, linear: p[4] == "lin")
            if p.count >= 6, let size = Double(p[5]) { g.workingLongEdge = size }
            return .guided(g)
        }
        if spec == "current" { return .current }
        let p = spec.split(separator: ":").map(String.init)
        guard p.count == 6 || p.count == 7, let reach = Double(p[1]), let depth = Double(p[3]), let low = Double(p[4]), let high = Double(p[5]),
              let measure = EdgeBlend.Measure(rawValue: p[0]) else { return nil }
        return .blend(.init(reach: reach, grow: p[2] == "grow", depth: depth, contrast: low...high, measure: measure,
                            brighterInside: p.count == 7 && p[6] == "brighter"))
    }

    static func slug(_ spec: String) -> String { spec.replacingOccurrences(of: ":", with: "_") }

    /// `picture` with `mask` laid over it in red (55% where the mask is full).
    static func overlay(_ picture: CIImage, _ mask: CIImage) -> CIImage {
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 0.55)).cropped(to: picture.extent)
        return picture.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputImageKey: red.composited(over: picture), kCIInputBackgroundImageKey: picture, kCIInputMaskImageKey: mask,
        ]).cropped(to: picture.extent)
    }

    /// The region's exposure in the edited panel.
    static let exposure = -2.0

    /// One row per method: the original, the edited picture, the mask over the original in red, the mask; a crop (2×, nearest) or, with `c` nil, the whole frame at 600 px.
    private func writeGrid(_ rows: [(picture: CIImage, mask: CIImage)], original: CIImage, at c: (Double, Double, Double)?, to url: URL) throws {
        let e = rows[0].picture.extent
        let crop: CGRect, zoom: Double
        if let c {
            crop = CGRect(x: e.minX + e.width * c.0 - c.2 / 2, y: e.minY + e.height * (1 - c.1) - c.2 / 2,
                          width: c.2, height: c.2).integral.intersection(e)
            zoom = 2
        } else {
            crop = e
            zoom = 600 / max(e.width, e.height)
        }
        let w = crop.width * zoom + 8, h = crop.height * zoom + 8
        var grid = CIImage.empty()
        for (r, row) in rows.enumerated() {
            for (j, image) in [original, row.picture, Self.overlay(original, row.mask), row.mask].enumerated() {
                var placed = image.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                if c != nil { placed = placed.samplingNearest() }
                grid = placed.transformed(by: CGAffineTransform(scaleX: zoom, y: zoom)
                    .concatenating(CGAffineTransform(translationX: CGFloat(j) * w, y: CGFloat(rows.count - 1 - r) * h)))
                    .composited(over: grid)
            }
        }
        try write(grid, type: c == nil ? "public.jpeg" : "public.png", to: url)
    }

    private func write(_ image: CIImage, type: String, to url: URL) throws {
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
        let d = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(d, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(d))
    }
}
