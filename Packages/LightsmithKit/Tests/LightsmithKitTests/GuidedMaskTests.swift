import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import LightsmithKit

/// The scene masks' colour-guided upsampling (`GuidedMask`).
final class GuidedMaskTests: XCTestCase {
    /// A picture split down the middle into red and grey of the same luminance, and a coarse mask
    /// of its left half, soft over a few cells as the scene model's is.
    private func fixture() -> (guide: CIImage, map: CIImage) {
        let w = 1152, h = 768, gw = 144, gh = 96
        // Linear red (0.6, 0.05, 0.05) and a grey of the same luminance.
        let y = Float(0.2126 * 0.6 + 0.7152 * 0.05 + 0.0722 * 0.05)
        let red = CIImage(color: CIColor(red: 0.6, green: 0.05, blue: 0.05)).cropped(to: CGRect(x: 0, y: 0, width: w / 2, height: h))
        let grey = CIImage(color: CIColor(red: CGFloat(y), green: CGFloat(y), blue: CGFloat(y)))
            .cropped(to: CGRect(x: w / 2, y: 0, width: w / 2, height: h))
        let guide = red.composited(over: grey).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        // Soft over 4 cells around the middle (cells 70…73 of 144).
        let values = (0..<(gw * gh)).map { i -> Float in
            let x = Float(i % gw) + 0.5
            return min(max((74 - x) / 4, 0), 1)
        }
        return (guide, EditRenderer.lumaImage(values, width: gw, height: gh))
    }

    /// The scene map over the picture, as the renderer lays it (its guide is sRGB-encoded).
    private func guided(_ map: CIImage, _ guide: CIImage) throws -> CIImage {
        try XCTUnwrap(GuidedMask(guide: guide, gridWidth: map.extent.width)?.refine(map))
    }

    /// Pixels across the middle row whose mask is between 0.1 and 0.9: the edge's width.
    private func edgeWidth(_ mask: CIImage) -> Int {
        let e = mask.extent
        let row = EditRenderer.rgbaFloats(mask, bounds: CGRect(x: e.minX, y: e.midY.rounded(), width: e.width, height: 1), colorSpace: nil)
        return stride(from: 0, to: row.count, by: 4).filter { row[$0] > 0.1 && row[$0] < 0.9 }.count
    }

    func testFollowsAColourEdgeOfEqualBrightness() throws {
        let (linear, map) = fixture()
        let guide = linear.applyingFilter("CILinearToSRGBToneCurve")
        let luma = EditRenderer.upsample(map, guide: guide)
        let colour = try guided(map, guide)
        XCTAssertEqual(colour.extent, guide.extent)
        let before = edgeWidth(luma), after = edgeWidth(colour)
        print("GuidedMask: edge \(before) px (luma only) → \(after) px (colour guided)")
        XCTAssertLessThanOrEqual(after, 8, "snaps to the colour edge")
        XCTAssertGreaterThan(before, after * 3)
        // Inside each half the mask holds: 1 on the left, 0 on the right.
        let px = EditRenderer.rgbaFloats(colour, bounds: CGRect(x: 100, y: 384, width: 1, height: 1), colorSpace: nil)
        let px2 = EditRenderer.rgbaFloats(colour, bounds: CGRect(x: 1050, y: 384, width: 1, height: 1), colorSpace: nil)
        XCTAssertEqual(px[0], 1, accuracy: 0.03)
        XCTAssertEqual(px2[0], 0, accuracy: 0.03)
    }

    /// LIGHTSMITH_MASK_DUMP=<dir> with LIGHTSMITH_MASK_INPUT=<png>: writes each scene mask of the
    /// picture, luma-only and colour-guided, for looking at.
    func testDumpMasks() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["LIGHTSMITH_MASK_DUMP"], let input = env["LIGHTSMITH_MASK_INPUT"] else { throw XCTSkip("set LIGHTSMITH_MASK_DUMP and LIGHTSMITH_MASK_INPUT") }
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: input) as CFURL, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let scene = try XCTUnwrap(try SceneMask.measure(cg))
        let guide = CIImage(cgImage: cg).applyingFilter("CILinearToSRGBToneCurve")
        for (group, map) in scene.maps where scene.has(group) {
            for (name, mask) in [("luma", EditRenderer.upsample(map, guide: guide)), ("guided", try guided(map, guide))] {
                let out = URL(fileURLWithPath: dir).appendingPathComponent("\(group.rawValue)-\(name).png")
                let image = try XCTUnwrap(EditRenderer.context.createCGImage(mask, from: guide.extent, format: .RGBA8, colorSpace: SRGB.space))
                let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(dest, image, nil)
                XCTAssertTrue(CGImageDestinationFinalize(dest))
            }
        }
    }
}
