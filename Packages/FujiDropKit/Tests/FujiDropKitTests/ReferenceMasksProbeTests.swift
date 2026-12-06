import CoreImage
@testable import FujiDropKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Do dark decodes give worse masks? (`docs/MASKS-PLAN.md`, R1.) The samples darkest at their
/// base exposure, measured by every model at the base exposure, brightened by the excess beyond
/// a 1-stop band around the samples' median (−1.3 stops from 0.18), and brightened all the way to
/// that median. Faces found, each mask's coverage, the classes; and a contact sheet of what the
/// models saw with the masks tinted over it, `build/reference-masks/index.html`.
/// RAFs from FUJIDROP_RAF_DIR (and its subfolders); FUJIDROP_ONLY picks names.
final class ReferenceMasksProbeTests: XCTestCase {
    static let dark = ["DSCF2099", "DSCF2120", "DSCF3478", "DSCF4840", "DSCF2063", "DSCF3339", "DSCF3641"]
    static let target = -1.3, band = 1.0

    func testDarkFramesMasks() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUJIDROP_RAF_DIR"] else { throw XCTSkip("Set FUJIDROP_RAF_DIR.") }
        let names = ProcessInfo.processInfo.environment["FUJIDROP_ONLY"].map { $0.split(separator: ",").map(String.init) } ?? Self.dark
        let files = FileManager.default.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { ["RAF", "DNG"].contains($0.pathExtension.uppercased()) }
            .filter { !$0.path.contains("excluded") && !$0.path.contains("backup") }
            .filter { names.contains($0.deletingPathExtension().lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/reference-masks")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var report = "MASKS AT BASE EXPOSURE VS BRIGHTENED (target \(Self.target) stops from 0.18, band ±\(Self.band))\n"
        var html = "<html><body style='background:#222;color:#ddd;font:12px -apple-system'><h2>What the models saw, masks tinted</h2>"
            + "<p>People red, subject blue, sky cyan, face parts their own colours. Each row: base exposure, then brightened.</p>"
        for url in files {
            let source = try EditRenderer.Source(url: url)
            let base = source.filmBaseExposure
            let logAverage = try Self.logAverage(source)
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

    /// The whole frame's log-average luminance at the base exposure, stops from 0.18 (as
    /// `ReferenceExposureProbeTests`).
    static func logAverage(_ source: EditRenderer.Source) throws -> Double {
        let reading = PhotoReading(source, baseExposure: source.filmBaseExposure)
        let image = try EditRenderer.decode(source, settings: reading.settings, scale: source.scale(forLongEdge: 256))
        let e = image.extent.integral
        var px = [Float](repeating: 0, count: Int(e.width) * Int(e.height) * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: Int(e.width) * 16, bounds: e, format: .RGBAf,
                                    colorSpace: EditRenderer.linearSRGB)
        var sum = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            let y = 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
            sum += log2(max(y, 1.0 / 4096))
        }
        return sum / Double(px.count / 4) - log2(0.18)
    }

    /// The models' picture with people, subject, sky and the face parts tinted over it.
    static func writeSheet(_ cg: CGImage, masks: EditMasks, to url: URL) throws {
        let picture = CIImage(cgImage: cg)
        var shown = picture
        for target in [MaskTarget.sky, .subject, .people] {
            if let tint = target.tint(masks, guide: picture) { shown = tint.composited(over: shown) }
        }
        if let faces = masks.faces?.overlay(over: picture.extent) { shown = faces.composited(over: shown) }
        let out = try XCTUnwrap(EditRenderer.context.createCGImage(shown.cropped(to: picture.extent), from: picture.extent,
                                                                   format: .RGBA8, colorSpace: SRGB.space))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
