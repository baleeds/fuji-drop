import CoreImage
import XCTest
@testable import FujiDropKit

/// Sky edits along branches, treelines and ridges: renders a photo with Auto, and with the sky
/// pulled down a stop more, and writes the whole frame, the Sky mask and crops (2×: as Auto |
/// sky −1 | mask). Run once before a change and once after, with different labels, to compare.
///
/// `FUJIDROP_TEST_RAF`: the photo. `FUJIDROP_SKY_OFF`: set for the mask without `SkyRange`. `FUJIDROP_TEST_OUT`: the folder. `FUJIDROP_TEST_LABEL`: put in
/// the file names (default "now"). `FUJIDROP_TEST_CROPS`: "x,y,side;…", the crops' centres 0…1
/// from the top left and their side in pixels.
final class SkyEdgeProbeTests: XCTestCase {
    func testSkyEdges() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["FUJIDROP_TEST_RAF"], let out = env["FUJIDROP_TEST_OUT"] else {
            throw XCTSkip("Set FUJIDROP_TEST_RAF and FUJIDROP_TEST_OUT.")
        }
        let folder = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: path)
        let name = url.deletingPathExtension().lastPathComponent
        let label = env["FUJIDROP_TEST_LABEL"] ?? "now"

        let source = try EditRenderer.Source(url: url)
        let start = EditSettings.unedited(source)
        var masks = try EditMasks.measure(source, baseExposure: start.baseExposure)
        let auto = try AutoAdjust.solve(source, settings: start).withRegions(masks).settings
        // `FUJIDROP_SKY_OFF`: the Sky mask as fitted, without `SkyRange` (which runs only with
        // the classes); Auto has already read them.
        let classes = masks.classes
        if env["FUJIDROP_SKY_OFF"] != nil { masks.classes = [:] }
        print("SKYPROBE \(name): \(SceneClassifier.describe(classes)) → sky range \(SkyRange.mode(masks.classes))")
        var darker = auto
        darker[.sky].exposure = min(auto[.sky].exposure, 0) - 1

        let shot = try render(source, auto, masks).picture
        let (dark, guide) = try render(source, darker, masks)
        let mask = try XCTUnwrap(EditRenderer.maskImage(.sky, masks: masks, guide: guide))
            .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
        try writeJPEG(dark, long: 1600, to: folder.appendingPathComponent("\(name)-\(label)-sky.jpg"))
        try writeJPEG(mask, long: 1600, to: folder.appendingPathComponent("\(name)-\(label)-mask.jpg"))

        let crops: [(Double, Double, Double)] = (env["FUJIDROP_TEST_CROPS"] ?? "").split(separator: ";").compactMap {
            let v = $0.split(separator: ",").compactMap { Double($0) }
            return v.count == 3 ? (v[0], v[1], v[2]) : nil
        }
        for (i, c) in crops.enumerated() {
            try writeStrip([shot, dark, mask], at: c, to: folder.appendingPathComponent("\(name)-\(label)-crop\(i).png"))
        }
    }

    private func render(_ source: EditRenderer.Source, _ s: EditSettings, _ masks: EditMasks) throws -> (picture: CIImage, guide: CIImage) {
        let decoded = try EditRenderer.decodeLinear(source, settings: s)
        let r = EditRenderer.finishWithGuide(decoded, settings: s, masks: masks)
        return (EditRenderer.geometry(r.picture, settings: s).insertingIntermediate(), r.guide)
    }

    private func writeJPEG(_ image: CIImage, long: Double, to url: URL) throws {
        let e = image.extent, k = long / max(e.width, e.height)
        let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).scaledBy(x: k, y: k))
        try write(small, type: "public.jpeg", to: url)
    }

    private func writeStrip(_ images: [CIImage], at c: (Double, Double, Double), to url: URL) throws {
        let e = images[0].extent, zoom = 2.0
        let crop = CGRect(x: e.minX + e.width * c.0 - c.2 / 2, y: e.minY + e.height * (1 - c.1) - c.2 / 2,
                          width: c.2, height: c.2).integral.intersection(e)
        var strip = CIImage.empty()
        for (j, image) in images.enumerated() {
            strip = image.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)).samplingNearest()
                .transformed(by: CGAffineTransform(scaleX: zoom, y: zoom)
                    .concatenating(CGAffineTransform(translationX: CGFloat(j) * (crop.width * zoom + 8), y: 0)))
                .composited(over: strip)
        }
        try write(strip, type: "public.png", to: url)
    }

    private func write(_ image: CIImage, type: String, to url: URL) throws {
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
        let d = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(d, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(d))
    }
}
