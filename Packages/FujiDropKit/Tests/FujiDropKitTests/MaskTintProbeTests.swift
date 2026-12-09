import CoreImage
@testable import FujiDropKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Show Mask's tints on the samples: each found region's tint over the picture, side by side.
/// `build/mask-tints/index.html`. RAFs from FUJIDROP_RAF_DIR; FUJIDROP_ONLY picks names.
final class MaskTintProbeTests: XCTestCase {
    func testTints() throws {
        let files = try AutoReference.rafsUnderFolder()
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/mask-tints")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var html = "<html><body style='background:#222;color:#ddd;font:12px -apple-system'>"
        for url in files {
            let source = try EditRenderer.Source(url: url)
            let reading = PhotoReading(reference: source)
            let masks = try reading.masks
            let picture = CIImage(cgImage: try reading.picture)
            let name = url.deletingPathExtension().lastPathComponent
            let regions = MaskRegion.allCases.filter { !$0.isDrawn && $0 != .skin && ($0 == .person ? masks.coverage(.person) ?? 0 : masks.coverage($0) ?? 0) > 0.03 }
            guard !regions.isEmpty else { continue }
            html += "<h3>\(name)</h3><div style='display:flex;gap:6px;flex-wrap:wrap'>"
            for region in regions {
                var s = EditSettings()
                s.addMaskItem(region)
                guard let item = s.maskItems.first, let tint = MaskOverlay(item).tint(masks, guide: picture) else { continue }
                let file = "\(name)-\(region).jpg"
                try write(tint.composited(over: picture), extent: picture.extent, to: out.appendingPathComponent(file))
                html += "<figure style='margin:0'><img src='\(file)' style='height:260px'><figcaption>\(region) \(Int(100 * (masks.coverage(region) ?? 0)))%</figcaption></figure>"
            }
            html += "</div>"
        }
        try (html + "</body></html>").write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
    }

    private func write(_ image: CIImage, extent: CGRect, to url: URL) throws {
        let scaled = image.cropped(to: extent).transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
        let out = try XCTUnwrap(EditRenderer.context.createCGImage(scaled, from: scaled.extent, format: .RGBA8, colorSpace: SRGB.space))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
