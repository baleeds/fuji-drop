import CoreImage
@testable import LightsmithKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Do dark decodes give worse masks? (`docs/MASKS-PLAN.md`, R1.) The samples darkest at their
/// base exposure, measured by every model at the base exposure, brightened by the excess beyond
/// a 1-stop band around the samples' median (−1.3 stops from 0.18), and brightened all the way to
/// that median. Faces found, each mask's coverage, the classes; and a contact sheet of what the
/// models saw with the masks tinted over it, `build/reference-masks/index.html`.
/// RAFs from LIGHTSMITH_RAF_DIR (and its subfolders); LIGHTSMITH_ONLY picks names.
final class ReferenceMasksProbeTests: XCTestCase {
    static let dark = ["DSCF2099", "DSCF2120", "DSCF3478", "DSCF4840", "DSCF2063", "DSCF3339", "DSCF3641"]
    static let target = -1.3, band = 1.0

    func testDarkFramesMasks() throws {
        let all = try AutoReference.rafsUnderFolder()
        let onlySet = ProcessInfo.processInfo.environment["LIGHTSMITH_ONLY"] != nil
        let files = onlySet ? all : all.filter { Self.dark.contains($0.deletingPathExtension().lastPathComponent) }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/reference-masks")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report = "MASKS AT BASE EXPOSURE VS BRIGHTENED (target \(Self.target) stops from 0.18, band ±\(Self.band))\n"
        var html = "<html><body style='background:#222;color:#ddd;font:12px -apple-system'><h2>What the models saw, masks tinted</h2>"
            + "<p>People red, subject blue, sky cyan, face parts their own colours. Each row: base exposure, then brightened.</p>"
        for url in files {
            let source = try EditRenderer.Source(url: url)
            let base = source.filmBaseExposure
            let logAverage = try ReferenceExposureProbeTests.levels(source).logAverage
            let excess = max(0, (Self.target - Self.band) - logAverage)
            let full = max(0, Self.target - logAverage)
            let name = url.deletingPathExtension().lastPathComponent
            report += String(format: "\n%@: log-average %+.2f stops\n", name, logAverage)
            html += String(format: "<h3>%@ (log-average %+.2f)</h3><div style='display:flex;gap:8px'>", name, logAverage)
            var seen = Set<Double>()
            for (label, lift) in [("base", 0.0), ("excess", min(excess, 3)), ("full", min(full, 3))] where seen.insert(lift).inserted {
                let reading = PhotoReading(source, baseExposure: base + lift)
                let masks = try reading.masks
                let faces = masks.faces?.faces ?? []
                let widths = faces.map { String(format: "%.0f", $0.width) }.joined(separator: " ")
                let cover = MaskRegion.allCases.compactMap { r -> String? in
                    guard let c = masks.coverage(r), c > 0.005 else { return nil }
                    return String(format: "%@ %.0f%%", "\(r)", 100 * c)
                }.joined(separator: ", ")
                let classes = masks.classes.sorted { $0.value > $1.value }.prefix(2)
                    .map { String(format: "%@ %.2f", "\($0.key)", $0.value) }.joined(separator: ", ")
                let line = String(format: "  %-6@ %+.2f EV: %d faces (widths %@); %@; classes %@", label, lift, faces.count,
                                  widths.isEmpty ? "-" : widths, cover, classes)
                report += line + "\n"
                let file = "\(name)-\(label).jpg"
                try Self.writeSheet(reading.picture, masks: masks, to: out.appendingPathComponent(file))
                html += "<figure style='margin:0'><img src='\(file)' style='height:420px'><figcaption>"
                    + String(format: "%@ %+.2f EV: %d faces<br>%@", label, lift, faces.count, cover) + "</figcaption></figure>"
            }
            html += "</div>"
        }
        try (html + "</body></html>").write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print(report)
    }

    /// The models' picture with people, subject, sky and the face parts tinted over it.
    static func writeSheet(_ cg: CGImage, masks: EditMasks, to url: URL) throws {
        let picture = CIImage(cgImage: cg)
        var shown = picture
        var s = EditSettings()
        for region in [MaskRegion.sky, .subject, .person] { s.addLayer(region) }
        for item in s.maskItems {
            if let tint = MaskOverlay(item).tint(masks, guide: picture) { shown = tint.composited(over: shown) }
        }
        if let faces = masks.faces?.overlay(over: picture.extent) { shown = faces.composited(over: shown) }
        let out = try XCTUnwrap(EditRenderer.context.createCGImage(shown.cropped(to: picture.extent), from: picture.extent,
                                                                   format: .RGBA8, colorSpace: SRGB.space))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
