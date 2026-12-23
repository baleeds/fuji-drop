import CoreImage
import Foundation
import Vision
import XCTest
@testable import LightsmithKit

/// How the iPhone tones a scene beyond one global curve (Dec 21, `docs/AUTO-PLAN.md`, Exposure):
/// the still life (`StillLifeProbeTests`) on both cameras, the iPhone's picture registered onto
/// the X-T1's linear light (Vision's homography). Writes, into `build/gain-map/`, the X-T1's
/// linear luminance (`scene.f32`, lens vignetting corrected, as Auto measures), the iPhone's
/// picture in its frame (`iphone.png`, sRGB), Auto's render of the X-T1 (`auto.png`), where the
/// iPhone covers (`cover.png`) and `meta.json`; `tools/gain-map.py` fits the global curve and
/// maps what's left. Needs LIGHTSMITH_GREYCARD_DIR:
///
///     LIGHTSMITH_GREYCARD_DIR=~/Pictures/grey-card tools/auto-tests.sh IPhoneGainMapProbeTests
final class IPhoneGainMapProbeTests: XCTestCase {
    static let longEdge = 1536.0

    func testExportAligned() throws {
        guard let dir = ProcessInfo.processInfo.environment["LIGHTSMITH_GREYCARD_DIR"] else { throw XCTSkip("Set LIGHTSMITH_GREYCARD_DIR.") }
        let folder = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let env = ProcessInfo.processInfo.environment
        let raf = folder.appendingPathComponent(env["LIGHTSMITH_GAIN_RAF"] ?? "DSCF3856.RAF")
        let heic = folder.appendingPathComponent(env["LIGHTSMITH_GAIN_PHONE"] ?? "IMG_3340.HEIC")
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/gain-map", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        // The X-T1's light as Auto measures it (no distortion correction, so no geometry), and
        // Auto's render with Distortion off, in the same frame.
        let source = try EditRenderer.Source(url: raf)
        var measuring = EditSettings.measuring(source)
        measuring.baseExposure = source.filmBaseExposure
        measuring.noise = source.tunedNoise  // as `PhotoReading` decodes: indoor ISO noise otherwise reads as local tone
        let scale = source.scale(forLongEdge: Self.longEdge)
        let light = try EditRenderer.decode(source, settings: measuring, scale: scale)
        let e = light.extent.integral
        let (w, h) = (Int(e.width), Int(e.height))
        let rgba = EditRenderer.rgbaFloats(light, bounds: e, colorSpace: EditRenderer.linearSRGB)
        var lum = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) { lum[i] = Float(SRGB.luma(Double(rgba[i * 4]), Double(rgba[i * 4 + 1]), Double(rgba[i * 4 + 2]))) }
        try lum.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: out.appendingPathComponent("scene.f32"))

        let masks = try EditMasks.measure(source)
        var auto = try AutoAdjust.solve(source, settings: .unedited(source)).withRegions(masks).settings
        auto.lensDistortion = 0
        let analysis = EditAnalysis.isNeeded(for: auto) ? try EditAnalysis.analyze(source, settings: auto) : nil
        let autoImage = try EditRenderer.render(source, settings: auto, scale: scale, analysis: analysis, masks: masks)
        try write(autoImage, in: e, to: out.appendingPathComponent("auto.png"))

        // What Vision registers: each as a plain gamma picture, the X-T1's from its light.
        let sorted = lum.sorted(), top = max(sorted[Int(Double(sorted.count) * 0.99)], 1e-4)
        let view = light.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: CGFloat(1 / top), y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: CGFloat(1 / top), z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(1 / top), w: 0)]).applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 / 2.2])
        let viewCG = try XCTUnwrap(EditRenderer.context.createCGImage(view, from: e, format: .RGBA8, colorSpace: SRGB.space))

        let phoneFull = try XCTUnwrap(CIImage(contentsOf: heic, options: [.applyOrientationProperty: true]))
        // Scaled to cover the X-T1's frame, centred, cropped to it (Vision registers same-size pictures).
        let k = max(CGFloat(w) / phoneFull.extent.width, CGFloat(h) / phoneFull.extent.height)
        var phone = phoneFull.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        phone = phone.transformed(by: CGAffineTransform(translationX: -phone.extent.minX - (phone.extent.width - CGFloat(w)) / 2,
                                                         y: -phone.extent.minY - (phone.extent.height - CGFloat(h)) / 2))
        let pe = CGRect(x: 0, y: 0, width: w, height: h)
        phone = phone.cropped(to: pe)
        let phoneCG = try XCTUnwrap(EditRenderer.context.createCGImage(phone, from: pe, format: .RGBA8, colorSpace: SRGB.space))

        let request = VNHomographicImageRegistrationRequest(targetedCGImage: phoneCG, options: [:])
        try VNImageRequestHandler(cgImage: viewCG, options: [:]).perform([request])
        let observation = try XCTUnwrap(request.results?.first as? VNImageHomographicAlignmentObservation)
        let m = observation.warpTransform
        let warp = (env["LIGHTSMITH_GAIN_INVERT"] == "1") ? m.inverse : m
        func mapped(_ p: CGPoint) -> CGPoint {
            let v = warp * SIMD3<Float>(Float(p.x), Float(p.y), 1)
            return CGPoint(x: CGFloat(v.x / v.z), y: CGFloat(v.y / v.z))
        }
        let corners = [CGPoint(x: pe.minX, y: pe.maxY), CGPoint(x: pe.maxX, y: pe.maxY), CGPoint(x: pe.minX, y: pe.minY), CGPoint(x: pe.maxX, y: pe.minY)].map(mapped)
        func moved(_ image: CIImage) -> CIImage {
            image.applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": CIVector(cgPoint: corners[0]), "inputTopRight": CIVector(cgPoint: corners[1]),
                "inputBottomLeft": CIVector(cgPoint: corners[2]), "inputBottomRight": CIVector(cgPoint: corners[3])])
        }
        try write(moved(phone), in: e, to: out.appendingPathComponent("iphone.png"))
        try write(moved(CIImage(color: .white).cropped(to: pe)), in: e, to: out.appendingPathComponent("cover.png"))
        let meta: [String: Any] = ["width": w, "height": h, "raf": raf.lastPathComponent, "phone": heic.lastPathComponent,
                                   "warp": [m.columns.0, m.columns.1, m.columns.2].map { [$0.x, $0.y, $0.z] }, "baseExposure": measuring.baseExposure,
                                   "auto": ["exposure": auto.exposure, "highlights": auto.highlights, "shadows": auto.shadows]]
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: out.appendingPathComponent("meta.json"))
        print("GAIN aligned into \(out.path) (\(w)x\(h)); corners \(corners)")
    }

    private func write(_ image: CIImage, in e: CGRect, to url: URL) throws {
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image.cropped(to: e), from: e, format: .RGBA8, colorSpace: SRGB.space))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
