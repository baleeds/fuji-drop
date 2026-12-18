import CoreImage
import CoreImage.CIFilterBuiltins
@testable import LightsmithKit
import ImageIO
import UniformTypeIdentifiers
import Vision
import XCTest

#if compiler(>=6.4)
/// Smart select (docs/MASKS-PLAN.md M5): what Vision's `GenerateIterativeSegmentationRequest`
/// (macOS 27, iOS 27) selects on the sample photos, and how long it takes. On each photo's
/// reference decode (1500 px): a tap at each point of a 3×3 grid; a box around the Subject
/// mask, compared with it; the middle tap at each quality level; and a second and third tap
/// (one included, one excluded) on the same request. The model's download is timed if it
/// isn't on the Mac yet. Contact sheet: `build/smart-select/index.html`.
/// RAFs from LIGHTSMITH_RAF_DIR (and its subfolders); LIGHTSMITH_ONLY picks names.
final class SmartSelectProbeTests: XCTestCase {
    static let picks = ["DSCF0003", "DSCF0267", "DSCF0575", "DSCF0659", "DSCF0765", "DSCF1737", "DSCF2063", "DSCF2828"]

    func testSmartSelect() async throws {
        guard #available(macOS 27, *) else { throw XCTSkip("Needs macOS 27.") }
        try await Probe().run()
    }
}

@available(macOS 27, *)
private struct Probe {
    let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/smart-select")
    let clock = ContinuousClock()

    func run() async throws {
        let all = try AutoReference.rafsUnderFolder()
        let onlySet = ProcessInfo.processInfo.environment["LIGHTSMITH_ONLY"] != nil
        let files = onlySet ? all : all.filter { SmartSelectProbeTests.picks.contains($0.deletingPathExtension().lastPathComponent) }
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report = "SMART SELECT (GenerateIterativeSegmentationRequest, revisions \(GenerateIterativeSegmentationRequest.supportedRevisions))\n"

        // The model: downloaded on first use.
        let first = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
        let status = await first.assetStatus
        report += "Assets before: \(status)\n"
        if status != .ready {
            let t = clock.now
            try await first.downloadAssets()
            report += "Downloaded in \(ms(clock.now - t)) ms; after: \(await first.assetStatus)\n"
        }
        report += "Compute stages: \(first.supportedComputeStageDevices.mapValues { $0.map { "\($0)" } })\n"

        var html = "<html><body style='background:#222;color:#ddd;font:12px -apple-system'><h2>Smart select: what one tap selects</h2>"
            + "<p>Each tile: a tap (white dot) and the selection, tinted pink. Box: the Subject mask's bounding box (yellow) "
            + "and the selection, beside the Subject mask (blue). Times are each request's perform on the 1500 px reference decode.</p>"
        for url in files {
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            let reading = PhotoReading(source, baseExposure: source.filmBaseExposure)
            let cg = try reading.picture
            let picture = CIImage(cgImage: cg)
            let size = picture.extent.size
            report += "\n\(name) (\(cg.width)×\(cg.height))\n"
            html += "<h3>\(name)</h3><div style='display:flex;flex-wrap:wrap;gap:6px'>"

            // A tap at each grid point. Vision's normalized points start at the bottom left, as Core Image's do.
            for gy in [0.75, 0.5, 0.25] {
                for gx in [0.25, 0.5, 0.75] {
                    let p = NormalizedPoint(x: gx, y: gy)
                    let request = GenerateIterativeSegmentationRequest(seedPoint: p)
                    request.qualityLevel = .accurate
                    let t = clock.now
                    let mask = try await request.perform(on: cg)
                    let took = ms(clock.now - t)
                    let label = String(format: "tap %.2f,%.2f", gx, gy)
                    let file = "\(name)-tap-\(Int(gx * 100))-\(Int(gy * 100)).jpg"
                    let (shown, line) = try describe(mask, over: picture)
                    report += String(format: "  %@: %@, %d ms\n", label, line, took)
                    try write(dot(shown, at: CGPoint(x: gx * size.width, y: gy * size.height)), to: file)
                    if gx == 0.5, gy == 0.5, let mask { try write(try maskImage(mask, size: size), to: "\(name)-mask-middle.jpg") }
                    html += tile(file, "\(label)<br>\(line), \(took) ms")
                }
            }

            // The middle tap at each quality level, against accurate.
            var accurate: CIImage?
            for level in [GenerateIterativeSegmentationRequest.QualityLevel.accurate, .balanced, .fast] {
                let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
                request.qualityLevel = level
                let t = clock.now
                let result = try await request.perform(on: cg)
                let took = ms(clock.now - t)
                let m = try result.map { try maskImage($0, size: size) }
                if level == .accurate { accurate = m }
                let iou = (m.flatMap { a in accurate.map { overlap(a, $0) } }).map { String(format: "IoU with accurate %.3f", $0) } ?? "-"
                report += "  middle tap, \(level): \(took) ms, \(iou)\n"
            }

            // Two more taps on the same request: one included, one excluded.
            let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
            request.qualityLevel = .accurate
            var t = clock.now
            _ = try await request.perform(on: cg)
            let firstTook = ms(clock.now - t)
            try request.addIncludedPoint(NormalizedPoint(x: 0.5, y: 0.75))
            t = clock.now
            let included = try await request.perform(on: cg)
            let includeTook = ms(clock.now - t)
            try request.addExcludedPoint(NormalizedPoint(x: 0.5, y: 0.25))
            t = clock.now
            let excluded = try await request.perform(on: cg)
            let excludeTook = ms(clock.now - t)
            let (incShown, incLine) = try describe(included, over: picture)
            let (excShown, excLine) = try describe(excluded, over: picture)
            report += "  same request: first \(firstTook) ms, + include (0.5,0.75) \(includeTook) ms → \(incLine), "
                + "+ exclude (0.5,0.25) \(excludeTook) ms → \(excLine)\n"
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)
            try write(dot(dot(incShown, at: mid), at: CGPoint(x: mid.x, y: size.height * 0.75)), to: "\(name)-include.jpg")
            try write(dot(dot(dot(excShown, at: mid), at: CGPoint(x: mid.x, y: size.height * 0.75)),
                          at: CGPoint(x: mid.x, y: size.height * 0.25), colour: .red), to: "\(name)-exclude.jpg")
            html += tile("\(name)-include.jpg", "middle + include above<br>\(incLine), \(includeTook) ms")
            html += tile("\(name)-exclude.jpg", "then exclude below (red)<br>\(excLine), \(excludeTook) ms")

            // A box around the Subject mask, against the Subject mask.
            if let subject = reading.subject, let box = bounds(subject.subject) {
                let n = NormalizedRect(x: box.minX / size.width, y: box.minY / size.height,
                                       width: box.width / size.width, height: box.height / size.height)
                let request = GenerateIterativeSegmentationRequest(seedBox: n)
                request.qualityLevel = .accurate
                let t = clock.now
                let result = try await request.perform(on: cg)
                let took = ms(clock.now - t)
                let (shown, line) = try describe(result, over: picture)
                let iou = try result.map { overlap(try maskImage($0, size: size), subject.subject) }
                let iouText = iou.map { String(format: "IoU with Subject %.3f", $0) } ?? "-"
                report += "  box around Subject: \(line), \(took) ms, \(iouText)\n"
                report += String(format: "    Subject %.1f%% (read %.1f%%), extent %@, box %@\n", 100 * subject.coverage,
                                 100 * coverage(subject.subject), "\(subject.subject.extent)", "\(box.integral)")
                let yellow = CIImage(color: CIColor(red: 1, green: 0.9, blue: 0))
                let w = 4.0
                let outline = [CGRect(x: box.minX, y: box.minY, width: box.width, height: w),
                               CGRect(x: box.minX, y: box.maxY - w, width: box.width, height: w),
                               CGRect(x: box.minX, y: box.minY, width: w, height: box.height),
                               CGRect(x: box.maxX - w, y: box.minY, width: w, height: box.height)]
                    .map { yellow.cropped(to: $0) }.reduce(CIImage.empty()) { $1.composited(over: $0) }
                try write(outline.composited(over: shown), to: "\(name)-box.jpg")
                try write(tint(subject.subject, over: picture, colour: CIColor(red: 0.2, green: 0.5, blue: 1, alpha: 0.55)),
                          to: "\(name)-subject.jpg")
                html += tile("\(name)-box.jpg", "box around Subject<br>\(line), \(took) ms, \(iouText)")
                html += tile("\(name)-subject.jpg", String(format: "Subject mask, %.0f%%", 100 * subject.coverage))
            } else {
                report += "  no Subject mask\n"
            }
            html += "</div>"
        }
        try (html + "</body></html>").write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try report.write(to: out.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        print(report)
    }

    func ms(_ d: Duration) -> Int { Int(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15) }

    /// The selection tinted over the picture, and its size, format, confidence and coverage.
    func describe(_ mask: PixelBufferObservation?, over picture: CIImage) throws -> (CIImage, String) {
        guard let mask else { return (picture, "nothing selected") }
        let m = try maskImage(mask, size: picture.extent.size)
        let format = String(format: "%c%c%c%c", (mask.pixelFormat >> 24) & 0xff, (mask.pixelFormat >> 16) & 0xff,
                            (mask.pixelFormat >> 8) & 0xff, mask.pixelFormat & 0xff)
        let (v, _, _) = samples(m)
        let soft = Double(v.filter { $0 > 0.02 && $0 < 0.98 }.count) / Double(max(1, v.filter { $0 > 0.02 }.count))
        let line = String(format: "%.0f×%.0f %@, conf %.2f, %.1f%%, %.1f%% of it soft", mask.size.width, mask.size.height, format,
                          mask.confidence, 100 * coverage(m), 100 * soft)
        return (tint(m, over: picture, colour: CIColor(red: 1, green: 0.2, blue: 0.6, alpha: 0.55)), line)
    }

    /// The mask as a one-channel image stretched over the picture.
    func maskImage(_ mask: PixelBufferObservation, size: CGSize) throws -> CIImage {
        let m = CIImage(cgImage: try mask.cgImage)
        return m.transformed(by: CGAffineTransform(scaleX: size.width / m.extent.width, y: size.height / m.extent.height))
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    func tint(_ mask: CIImage, over picture: CIImage, colour: CIColor) -> CIImage {
        let tinted = CIImage(color: colour).cropped(to: picture.extent).composited(over: picture)
        return tinted.applyingFilter("CIBlendWithRedMask", parameters: [kCIInputBackgroundImageKey: picture, kCIInputMaskImageKey: mask])
    }

    func dot(_ image: CIImage, at p: CGPoint, colour: CIColor = .white) -> CIImage {
        let r = max(image.extent.width, image.extent.height) * 0.008
        let ring = CIImage(color: .black).cropped(to: CGRect(x: p.x - r * 1.4, y: p.y - r * 1.4, width: r * 2.8, height: r * 2.8))
        let g = CIFilter.radialGradient()
        (g.center, g.radius0, g.radius1, g.color0, g.color1) = (p, Float(r), Float(r) + 1, colour, CIColor(red: 0, green: 0, blue: 0, alpha: 0))
        let circle = g.outputImage!.cropped(to: ring.extent)
        return circle.composited(over: image)
    }

    /// Mean of a one-channel mask (its red), at a small size.
    func coverage(_ m: CIImage) -> Double {
        let (v, w, h) = samples(m)
        return Double(v.reduce(0, +)) / Double(w * h)
    }

    /// Intersection over union of two masks thresholded at a half.
    func overlap(_ a: CIImage, _ b: CIImage) -> Double {
        let (va, _, _) = samples(a), (vb, _, _) = samples(b.cropped(to: a.extent))
        var inter = 0, union = 0
        for i in va.indices { let x = va[i] > 0.5, y = vb[i] > 0.5; inter += (x && y) ? 1 : 0; union += (x || y) ? 1 : 0 }
        return union == 0 ? 1 : Double(inter) / Double(union)
    }

    /// The box in which the mask is above a half, in its own coordinates.
    func bounds(_ m: CIImage) -> CGRect? {
        let (v, w, h) = samples(m)
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h { for x in 0..<w where v[y * w + x] > 0.5 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) } }
        guard maxX >= 0 else { return nil }
        let sx = m.extent.width / Double(w), sy = m.extent.height / Double(h)
        // Rows were read top first; Core Image counts from the bottom.
        return CGRect(x: Double(minX) * sx, y: Double(h - 1 - maxY) * sy, width: Double(maxX - minX + 1) * sx, height: Double(maxY - minY + 1) * sy)
    }

    /// The mask's red at 500 px on the long edge, rows top first.
    func samples(_ m: CIImage) -> ([Float], Int, Int) {
        let e = m.extent
        let s = 500 / max(e.width, e.height)
        let w = Int((e.width * s).rounded()), h = Int((e.height * s).rounded())
        let small = m.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).scaledBy(x: s, y: s))
        var bytes = [UInt8](repeating: 0, count: w * h)
        EditRenderer.context.render(small, toBitmap: &bytes, rowBytes: w, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                    format: .R8, colorSpace: nil)
        return (bytes.map { Float($0) / 255 }, w, h)
    }

    func write(_ image: CIImage, to file: String) throws {
        let picture = CGRect(origin: .zero, size: image.extent.size)
        let s = 700 / max(picture.width, picture.height)
        let small = image.cropped(to: picture).transformed(by: CGAffineTransform(scaleX: s, y: s))
        let e = CGRect(x: 0, y: 0, width: (picture.width * s).rounded(.down), height: (picture.height * s).rounded(.down))
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(small, from: e, format: .RGBA8, colorSpace: SRGB.space))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(out.appendingPathComponent(file) as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    func tile(_ file: String, _ caption: String) -> String {
        "<figure style='margin:0;width:330px'><img src='\(file)' style='width:330px'><figcaption>\(caption)</figcaption></figure>"
    }
}
#endif
