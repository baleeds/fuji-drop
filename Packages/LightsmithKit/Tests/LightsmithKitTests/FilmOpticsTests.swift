import CoreImage
@testable import LightsmithKit
import XCTest

/// Linear RGB of one pixel (x from the left, y from the top) of `image`.
func linearPixel(_ image: CIImage, x: Int, y: Int) -> SIMD3<Float> {
    let e = image.extent
    var px = [Float](repeating: 0, count: 4)
    EditRenderer.context.render(image, toBitmap: &px, rowBytes: 16,
                                bounds: CGRect(x: e.minX + CGFloat(x), y: e.maxY - CGFloat(y) - 1, width: 1, height: 1),
                                format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
    return SIMD3(px[0], px[1], px[2])
}

func flat(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, width: CGFloat = 600, height: CGFloat = 400) -> CIImage {
    CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
        .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
}

final class FilmOpticsTests: XCTestCase {
    func testSettingsRoundTrip() throws {
        var s = EditSettings()
        s.halation = 0.4
        s.vignette = -0.6
        s.look = CustomLookRef(id: "abc123", name: "My LUT")
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        // Version-6 film edits kept an imported look under its own key.
        let old = EditSettings.decode(Data(#"{"version":6,"customLook":{"id":"abc123","name":"My LUT"}}"#.utf8))
        XCTAssertEqual(old?.look, CustomLookRef(id: "abc123", name: "My LUT"))
        XCTAssertEqual(s.cleared, EditSettings().withNewEditDefaults)
    }

    /// A bright area against black: a red-orange glow on the dark side of the edge, fading with
    /// distance; nothing far away.
    func testHalationGlowsRedBesideHighlights() {
        let dark = flat(0, 0, 0, width: 1000, height: 600)
        let bright = flat(1.3, 1.3, 1.3, width: 500, height: 600).transformed(by: CGAffineTransform(translationX: 500, y: 0))
        let image = bright.composited(over: dark)
        let out = FilmOptics.halation(image, amount: 1)
        let near = linearPixel(out, x: 496, y: 300), farther = linearPixel(out, x: 470, y: 300)
        let away = linearPixel(out, x: 20, y: 300)
        XCTAssertGreaterThan(near.x, 0.01)
        XCTAssertGreaterThan(near.x, near.y * 2, "red")
        XCTAssertGreaterThan(near.y, near.z, "orange rather than magenta")
        XCTAssertGreaterThan(near.x, farther.x)
        XCTAssertLessThan(away.x, 0.002)
        // Inside the highlight nothing is added (it would only turn bright areas pink).
        let inside = linearPixel(out, x: 800, y: 300)
        XCTAssertEqual(inside.x, 1.3, accuracy: 0.02)
    }

    func testHalationLeavesMidtonesAlone() {
        let out = linearPixel(FilmOptics.halation(flat(0.18, 0.18, 0.18), amount: 1), x: 300, y: 200)
        XCTAssertEqual(out.x, 0.18, accuracy: 1e-3)
        XCTAssertEqual(out.z, 0.18, accuracy: 1e-3)
    }

    func testVignetteDarkensOrLightensCornersOnly() {
        let grey = flat(0.3, 0.3, 0.3)
        let dark = FilmOptics.vignette(grey, amount: -1), light = FilmOptics.vignette(grey, amount: 1)
        XCTAssertEqual(linearPixel(dark, x: 300, y: 200).y, 0.3, accuracy: 1e-3)
        XCTAssertEqual(linearPixel(dark, x: 0, y: 0).y, 0.3 * Float(pow(2, -1.5)), accuracy: 0.02)
        XCTAssertGreaterThan(linearPixel(light, x: 599, y: 399).y, 0.4)
        // Gradual: halfway along the diagonal it's between the two.
        let mid = linearPixel(dark, x: 105, y: 70).y
        XCTAssertLessThan(mid, 0.3)
        XCTAssertGreaterThan(mid, 0.12)
        XCTAssertEqual(FilmOptics.vignette(grey, amount: 0).extent, grey.extent)
    }

    /// The vignette follows the crop: the cropped picture's corner darkens, though it was the
    /// middle of the frame.
    func testVignetteFollowsTheCrop() {
        var s = EditSettings()
        s.vignette = -1
        s.crop = .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let out = EditRenderer.finish(flat(0.3, 0.3, 0.3), settings: s)
        var plain = s
        plain.vignette = 0
        // Through Standard: the centre as without a vignette, the corner far darker.
        let centre = linearPixel(EditRenderer.finish(flat(0.3, 0.3, 0.3), settings: plain), x: 150, y: 100).y
        XCTAssertEqual(out.extent.size, CGSize(width: 300, height: 200))
        XCTAssertLessThan(linearPixel(out, x: 0, y: 0).y, centre * 0.5)
        XCTAssertEqual(linearPixel(out, x: 150, y: 100).y, centre, accuracy: centre * 0.005)
    }
}
