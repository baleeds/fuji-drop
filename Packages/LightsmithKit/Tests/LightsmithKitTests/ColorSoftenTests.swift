import CoreImage
@testable import LightsmithKit
import XCTest

/// Soften (`ColorSoften`, `EditSettings.soften`).
final class ColorSoftenTests: XCTestCase {
    /// A flat linear sRGB colour through the kernel, read back as linear sRGB (extended).
    func kernel(_ c: SIMD3<Double>, amount: Double) -> SIMD3<Double> {
        let image = CIImage(color: CIColor(red: c.x, green: c.y, blue: c.z, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        let out = ColorSoften.apply(image, amount: amount)
        var px = [Float](repeating: 0, count: 4)
        EditRenderer.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 1, y: 1, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        return SIMD3(Double(px[0]), Double(px[1]), Double(px[2]))
    }

    /// The largest of a colour's three distances from its brightest channel (1 = sRGB's edge).
    func distance(_ c: SIMD3<Double>) -> Double { ((SIMD3(repeating: c.max()) - c) / c.max()).max() }

    let samples: [SIMD3<Double>] = [
        SIMD3(0.5, 0.5, 0.5), SIMD3(0.9, 0.05, 0.04), SIMD3(0.02, 0.4, 0.6), SIMD3(0.3, 0.25, 0.2),
        SIMD3(0.8, -0.05, 0.1), SIMD3(-0.03, 0.2, 0.7), SIMD3(2.5, 0.2, 0.1), SIMD3(0.6, 0.55, 0.08), SIMD3(0.2, -0.3, 1.0),
    ]

    func testKernelMatchesReference() {
        for amount in [0.25, 0.5, 1.0] {
            for c in samples {
                let want = ColorSoften.reference(c, amount: amount), got = kernel(c, amount: amount)
                for i in 0..<3 {
                    XCTAssertEqual(got[i], want[i], accuracy: 0.002 * max(1, c.max()), "\(c) at \(amount), channel \(i)")
                }
            }
        }
    }

    /// A softened colour keeps its luminance (the curve alone would lighten it); one under the
    /// threshold is untouched.
    func testKeepsLuminance() {
        let leash = SIMD3(1, 0.14, 0.14), soft = ColorSoften.reference(leash, amount: 1)
        XCTAssertEqual(SRGB.luma(soft.x, soft.y, soft.z), SRGB.luma(leash.x, leash.y, leash.z), accuracy: 1e-9)
        XCTAssertLessThan(distance(soft), distance(leash) - 0.05)
        XCTAssertLessThan(soft.x, leash.x, "the brightest channel comes down to keep the luminance")
        let skin = SIMD3(1, 0.5, 0.46)
        XCTAssertEqual(ColorSoften.reference(skin, amount: 1), skin, "untouched colours stay exactly")
        // No luminance to keep (far outside sRGB): softened, not blacked out.
        let deep = SIMD3(0.2, -0.3, 1.0)
        let softened = ColorSoften.reference(deep, amount: 1)
        XCTAssertGreaterThan(softened.max(), 0.5)
        XCTAssertLessThan(distance(softened), distance(deep))
    }

    func testNoneChangesNothing() {
        for c in samples { XCTAssertEqual(ColorSoften.reference(c, amount: 0), c) }
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        XCTAssertTrue(ColorSoften.apply(image, amount: 0) === image)
    }

    /// The default: nothing below 0.775, 1.5 lands on sRGB's edge; a channel under the threshold
    /// keeps its share of the brightest. And at 100 skin (under 0.55) is left alone.
    func testDefaultCurve() {
        let (t, l) = ColorSoften.curve(EditSettings.defaultSoften)
        XCTAssertEqual(t, 0.775, accuracy: 1e-9)
        XCTAssertEqual(l, 1.5, accuracy: 1e-9)
        let below = SIMD3(1.0, 0.3, 0.25) // distance 0.75
        XCTAssertEqual(ColorSoften.reference(below, amount: 0.5), below)
        let atLimit = SIMD3(1.0, -0.5, 0.5) // distance 1.5
        let soft = ColorSoften.reference(atLimit, amount: 0.5)
        XCTAssertEqual(distance(soft), 1, accuracy: 1e-6)
        XCTAssertEqual(soft.z / soft.x, 0.5, accuracy: 1e-9, "a channel under the threshold keeps its share")
        // The table the curve was picked from: the leash's 0.86 → 0.84 at 50, 0.76 at 100.
        let leash = SIMD3(1, 0.14, 0.5)
        XCTAssertEqual(distance(ColorSoften.reference(leash, amount: 0.5)), 0.84, accuracy: 0.005)
        XCTAssertEqual(distance(ColorSoften.reference(leash, amount: 1)), 0.76, accuracy: 0.005)
        let skin = SIMD3(1, 0.5, 0.46) // distance 0.54
        XCTAssertEqual(ColorSoften.reference(skin, amount: 1), skin)
    }

    /// More Soften never makes a colour more saturated, and never moves one past grey.
    func testStrongerIsSofter() {
        for c in samples where c.max() > 0 {
            var last = distance(c)
            for amount in stride(from: 0.1, through: 1.0, by: 0.1) {
                let d = distance(ColorSoften.reference(c, amount: amount))
                XCTAssertLessThanOrEqual(d, last + 1e-9, "\(c) at \(amount)")
                XCTAssertGreaterThanOrEqual(d, 0)
                last = d
            }
        }
    }

    func testNewEditsStartSoftenedEarlierEditsDoNot() throws {
        XCTAssertEqual(EditSettings().soften, 0, "what Auto and the masks measure on")
        XCTAssertEqual(EditSettings().cleared.soften, EditSettings.defaultSoften, "a new edit (Reset)")
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":27,"saturation":0.2}"#.utf8)))
        XCTAssertEqual(old.soften, 0, "an earlier edit renders as it did")
    }

    func testOnlyAnEditThatSoftensSavesAsVersion28() throws {
        var s = EditSettings()
        XCTAssertLessThan(s.forStorage.version, EditSettings.softenVersion)
        s.soften = 0.3
        XCTAssertEqual(s.forStorage.version, EditSettings.softenVersion)
        XCTAssertEqual(try XCTUnwrap(EditSettings.decode(s.encoded())).soften, 0.3)
    }

    func testColorPartCarriesIt() {
        var s = EditSettings(), o = EditSettings()
        o.soften = 0.8
        s.copy(.color, from: o)
        XCTAssertEqual(s.soften, 0.8)
        XCTAssertTrue(EditSettings().differs(in: .color, from: o))
    }
}
