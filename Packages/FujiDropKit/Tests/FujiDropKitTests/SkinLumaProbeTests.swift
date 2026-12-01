import CoreImage
@testable import FujiDropKit
import XCTest

/// Auto's skin ceiling (`docs/AUTO-PLAN.md`, Exposure): how bright the owner leaves skin. For
/// each of the owner's edits with faces, the face models' skin (widened to heads and necks) in
/// the owner's render, per face: Rec.709 luma of the displayed picture, 0–100 as the waveform
/// shows it, at the 50th, 90th, 95th and 99th percentiles. Printed, and written to
/// `build/auto-sheets/skin-luma.json`. Needs FUJIDROP_SAMPLES=1.
final class SkinLumaProbeTests: XCTestCase {
    func testOwnersSkinLuma() throws {
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Set FUJIDROP_SAMPLES=1 with the owner's edits in samples/edits/.") }
        var rows: [[String: Any]] = []
        for url in urls {
            let owner = try XCTUnwrap(AutoReference.edit(for: url))
            let source = try EditRenderer.Source(url: url)
            let sample = url.deletingPathExtension().lastPathComponent
            guard let faces = try EditMasks.measure(source, baseExposure: owner.baseExposure, scene: false,
                                                    faces: true, subject: false).faces,
                  let skin = faces.mask(.skin) else { continue }
            // The owner's edit without its crop and straighten, at the masks' size, so they line up.
            var s = owner
            (s.crop, s.straighten) = (.full, 0)
            let picture = try EditRenderer.render(source, settings: s, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
            let e = skin.extent.integral
            let w = Int(e.width), h = Int(e.height)
            var px = [UInt8](repeating: 0, count: w * h * 4)
            EditRenderer.context.render(picture, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
            var m = [Float](repeating: 0, count: w * h)
            EditRenderer.context.render(skin, toBitmap: &m, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
            for (i, face) in faces.faces.enumerated() {
                // Face bounds are top-left origin; rows here are too (Core Image renders row 0 at the top).
                let b = face.bounds.insetBy(dx: -face.bounds.width * 0.3, dy: -face.bounds.height * 0.3)
                var lumas: [Double] = []
                for y in max(0, Int(b.minY))..<min(h, Int(b.maxY)) {
                    for x in max(0, Int(b.minX))..<min(w, Int(b.maxX)) where m[y * w + x] > 0.5 {
                        let j = (y * w + x) * 4
                        lumas.append(100 * SRGB.luma(Double(px[j]) / 255, Double(px[j + 1]) / 255, Double(px[j + 2]) / 255))
                    }
                }
                guard lumas.count > 50 else { continue }
                lumas.sort()
                func p(_ q: Double) -> Double { lumas[min(lumas.count - 1, Int(q * Double(lumas.count)))] }
                let row: [String: Any] = ["sample": sample, "face": i, "width": Int(face.width), "pixels": lumas.count,
                                          "p50": p(0.5), "p90": p(0.9), "p95": p(0.95), "p99": p(0.99),
                                          "x": Int(face.bounds.midX), "y": Int(face.bounds.midY)]
                rows.append(row)
                print(String(format: "%@ face %d (w %4d px, at %4d,%4d): luma p50 %5.1f  p90 %5.1f  p95 %5.1f  p99 %5.1f",
                             sample, i, Int(face.width), Int(face.bounds.midX), Int(face.bounds.midY), p(0.5), p(0.9), p(0.95), p(0.99)))
            }
        }
        let root = FilmPathProbeTests.repoRoot
        let out = root.appendingPathComponent("build/auto-sheets", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
            .write(to: out.appendingPathComponent("skin-luma.json"))
    }
}
