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
        let methods = try (env["FUJIDROP_EDGE_METHODS"] ?? "none;current").split(separator: ";").map { spec in
            (String(spec), try XCTUnwrap(Self.method(String(spec)), "method \(spec)"))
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
        defer { EdgeBlend.probe = [:] }

        let plain = EditRenderer.finish(decoded, settings: original, masks: masks).insertingIntermediate()
        var rows: [(picture: CIImage, mask: CIImage)] = []
        var first: [Float]?
        for (spec, method) in methods {
            EdgeBlend.probe = [region: method]
            let r = EditRenderer.finishWithGuide(decoded, settings: s, masks: masks)
            let mask = try XCTUnwrap(EditRenderer.maskImage(region, masks: masks, guide: r.guide))
                .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            let picture = r.picture.insertingIntermediate()
            rows.append((picture, mask))
            try write(mask, type: "public.png", to: folder.appendingPathComponent("\(name)-\(label)-\(Self.slug(spec))-mask.png"))
            // How far each method's mask is from the first's: mean, and the share of pixels over 0.1 apart.
            let m = EditRenderer.rgbaFloats(mask, bounds: mask.extent.integral, colorSpace: nil)
            if let f = first {
                var sum = 0.0, over = 0
                for i in stride(from: 0, to: m.count, by: 4) {
                    let d = abs(Double(m[i] - f[i]))
                    sum += d
                    if d > 0.1 { over += 1 }
                }
                let n = Double(m.count / 4)
                print(String(format: "EDGEPROBE %@ vs %@: mean %.4f, %.2f%% over 0.1", spec, methods[0].0, sum / n, 100 * Double(over) / n))
            } else { first = m }
        }
        for (i, c) in crops.enumerated() {
            try writeGrid(rows, original: plain, at: c, to: folder.appendingPathComponent("\(name)-\(label)-crop\(i).png"))
        }
        try writeGrid(rows, original: plain, at: nil, to: folder.appendingPathComponent("\(name)-\(label)-whole.jpg"))
    }

    static func method(_ spec: String) -> EdgeBlend.Method? {
        if spec == "none" { return EdgeBlend.Method.none }
        if spec == "unsnapped" { return .unsnapped }
        if spec == "rule" { return .rule }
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
