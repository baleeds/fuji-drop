import CoreImage
@testable import LightsmithKit
import XCTest

/// For the part-fill prototype (tools/hair-fill): one photo as the editor renders it under Auto
/// (Face Enhance's hair off, so the hair is as shot), its hair mask laid over it as the renderer
/// lays it, and the faces' boxes, into `build/hair-fill/`. Needs LIGHTSMITH_HAIR_FILL=<raw path>.
final class HairFillProbeTests: XCTestCase {
    func testExport() throws {
        guard let path = ProcessInfo.processInfo.environment["LIGHTSMITH_HAIR_FILL"] else {
            throw XCTSkip("Set LIGHTSMITH_HAIR_FILL to a raw file.")
        }
        let url = URL(fileURLWithPath: path)
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/hair-fill", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let name = url.deletingPathExtension().lastPathComponent
        let source = try EditRenderer.Source(url: url)
        let masks = try EditMasks.measure(source)
        let faces = try XCTUnwrap(masks.faces)
        let small = try XCTUnwrap(faces.mask(.hair), "no hair mask")
        var s = try AutoAdjust.solve(source, settings: EditSettings.unedited(source)).withRegions(masks).settings
        (s.faceHairDefinition, s.faceHairColor) = (0, 0)
        let decoded = try EditRenderer.decode(source, settings: s, scale: 1)
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let (picture, guide) = EditRenderer.finishWithGuide(decoded, settings: s, analysis: analysis, masks: masks,
                                                            noise: source.frameNoise, keepGuide: true)
        let e = picture.extent.integral
        let mask = EditRenderer.heldMask(small, guide: guide)
        func write(_ image: CIImage, _ file: String, space: CGColorSpace) throws {
            try EditRenderer.context.writePNGRepresentation(of: image.cropped(to: e), to: out.appendingPathComponent(file),
                                                             format: .RGBA16, colorSpace: space)
        }
        try write(picture, "\(name).png", space: SRGB.space)
        try write(mask, "\(name)-hair.png", space: EditRenderer.linearSRGB)
        // Face boxes: top-left origin, in the hair mask's pixels → the picture's.
        let k = e.width / small.extent.width
        let boxes = faces.faces.map { f in
            [f.bounds.minX, f.bounds.minY, f.bounds.width, f.bounds.height].map { Double($0 * k) }
        }
        try JSONSerialization.data(withJSONObject: ["faces": boxes, "width": e.width, "height": e.height])
            .write(to: out.appendingPathComponent("\(name).json"))
    }
}
