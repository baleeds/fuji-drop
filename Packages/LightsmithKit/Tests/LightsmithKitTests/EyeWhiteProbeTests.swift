import CoreImage
@testable import LightsmithKit
import XCTest

/// Spike (`docs/AUTO-PLAN.md`): can the eye whites set exposure? They're near-neutral and
/// about as bright on everyone, so they show exposure apart from complexion. For each face in
/// the owner's edits: the eye whites' and the skin's luma (Rec.709 of the picture, 0–100) in
/// the owner's global edit on Neutral (Exposure, Highlights, Shadows, white balance, Vibrance:
/// no masks or Face Enhance, whose Eyes slider whitens them), at 1500 px; the face models'
/// skin on the face only, as Auto measures it. Writes `build/auto-data/eye-whites.json`.
/// Needs LIGHTSMITH_SAMPLES=1 and the owner's edits.
final class EyeWhiteProbeTests: XCTestCase {
    func testEyeWhites() throws {
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits and LIGHTSMITH_SAMPLES=1.") }
        var rows: [[String: Any]] = []
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let owner = try XCTUnwrap(AutoReference.edit(for: url))
            let sample = url.deletingPathExtension().lastPathComponent
            let base = AutoAdjust.Scene.decodeSettings(for: owner, on: source)
            let scale = source.scale(forLongEdge: EditAnalysis.decodeLongEdge)
            let decoded = try EditRenderer.decode(source, settings: base, scale: scale)
            guard let cg = EditRenderer.context.createCGImage(decoded, from: decoded.extent, format: .RGBA8, colorSpace: SRGB.space),
                  let parts = try FaceParts.measure(cg), let skinMask = parts.mask(.skin) else { continue }
            let picture = try EditRenderer.render(source, settings: AutoAdjust.Values(owner).applied(to: base), scale: scale)
            let e = decoded.extent.integral
            let w = Int(e.width), h = Int(e.height)
            var px = [UInt8](repeating: 0, count: w * h * 4)
            EditRenderer.context.render(picture, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
            func grid(_ m: CIImage?) -> [Float] {
                var g = [Float](repeating: 0, count: w * h)
                if let m { EditRenderer.context.render(m, toBitmap: &g, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil) }
                return g
            }
            let skin = grid(skinMask), whites = grid(parts.mask(.eyeWhites))
            func luma(_ i: Int) -> Float {
                Float(100 * SRGB.luma(Double(px[i * 4]) / 255, Double(px[i * 4 + 1]) / 255, Double(px[i * 4 + 2]) / 255))
            }
            for (index, face) in parts.faces.enumerated() {
                let b = face.bounds
                let skinL = AutoAdjust.Scene.skinIndices(in: b, grid: skin, width: w, height: h).map(luma)
                let whiteL = AutoAdjust.Scene.skinIndices(in: b, grid: whites, width: w, height: h).map(luma)
                guard skinL.count > 30 else { continue }
                let cx = b.midX / Double(w), cy = b.midY / Double(h), m = AutoTuning.faceEdgeMargin
                let edge = !(cx > m && cx < 1 - m && cy > m && cy < 1 - m)
                let skin50 = Double(percentile(skinL, 0.5)), skin95 = Double(percentile(skinL, 0.95))
                let white50 = whiteL.isEmpty ? -1.0 : Double(percentile(whiteL, 0.5))
                let white75 = whiteL.isEmpty ? -1.0 : Double(percentile(whiteL, 0.75))
                rows.append(["sample": sample, "face": index, "width": Int(face.width), "x": Int(b.midX), "y": Int(b.midY),
                             "edge": edge, "skinP50": skin50, "skinP95": skin95, "whitePixels": whiteL.count,
                             "whiteP50": white50, "whiteP75": white75, "ownerExposure": owner.exposure])
                print(String(format: "%@ face %d (w %3d at %4d,%4d%@): skin p50 %5.1f p95 %5.1f | eye whites %3d px p50 %5.1f p75 %5.1f",
                             sample, index, Int(face.width), Int(b.midX), Int(b.midY), edge ? ", edge" : "",
                             skin50, skin95, whiteL.count, white50, white75))
            }
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
            .write(to: try AutoReference.dataFile("eye-whites.json"))
    }
}
