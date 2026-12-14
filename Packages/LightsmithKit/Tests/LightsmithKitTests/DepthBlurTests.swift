import CoreImage
import XCTest
@testable import LightsmithKit

/// Lens Blur's blur from the photo's depth (`DepthBlur`; docs/depth-spike.md): the distance in
/// depth from the Subject, scaled by the defocus map's readings, each side filled in past the
/// subject's edge from its own.
final class DepthBlurTests: XCTestCase {
    let w = 64, h = 48

    /// A subject (x < 24, near) in front of a background that recedes to the right; the depth's
    /// edge soft over 4 px, as the model's is once stretched. The defocus map reads the
    /// background's blur as half its distance in depth, and the subject (and a sharp patch of
    /// soft texture on it) as it likes.
    private func scene(subjectTexture: Float = 0) -> (depth: [Float], matte: [Float], measured: [Float]) {
        var depth = [Float](), matte = [Float](), measured = [Float]()
        for _ in 0..<h {
            for x in 0..<w {
                let back = 0.6 - 0.5 * Float(x) / Float(w)
                let t = min(max((Float(x) - 22) / 4, 0), 1)
                depth.append(0.9 * (1 - t) + back * t)
                matte.append(x < 24 ? 1 : 0)
                measured.append(x < 24 ? subjectTexture : 0.5 * (0.9 - back))
            }
        }
        return (depth, matte, measured)
    }

    /// The background blurred by its distance from the subject's depth, the subject not at all.
    func testBlurFollowsTheDistanceFromTheSubject() throws {
        let (d, m, s) = scene()
        let (rest, near) = try XCTUnwrap(DepthBlur.sigmas(depth: d, matte: m, measured: s, width: w, height: h))
        let row = 20 * w
        XCTAssertEqual(try XCTUnwrap(near)[row + 8], 0, accuracy: 0.01, "the subject sharp")
        XCTAssertGreaterThan(rest[row + 60], rest[row + 40], "farther, more blur")
        let far = 0.6 - 0.5 * Float(60) / Float(w)
        XCTAssertEqual(rest[row + 60], 0.5 * (0.9 - far), accuracy: 0.03, "scaled to the defocus map's readings")
    }

    /// Soft texture on the subject (the defocus map's blotches on a sweater) doesn't blur it:
    /// the subject is one depth.
    func testTextureOnTheSubjectStaysSharp() throws {
        let (d, m, s) = scene(subjectTexture: 0.4)
        let (_, near) = try XCTUnwrap(DepthBlur.sigmas(depth: d, matte: m, measured: s, width: w, height: h))
        XCTAssertEqual(try XCTUnwrap(near)[20 * w + 10], 0, accuracy: 0.01)
    }

    /// Just past the subject's edge the background has its own blur, not the subject's depth's:
    /// no sharp ring round the subject.
    func testNoSharpRingRoundTheSubject() throws {
        let (d, m, s) = scene()
        let (rest, _) = try XCTUnwrap(DepthBlur.sigmas(depth: d, matte: m, measured: s, width: w, height: h))
        let row = 20 * w
        // At x 24…25 the depth is still mostly the subject's; the rest's blur there is the
        // background's, about as at x 30.
        XCTAssertGreaterThan(rest[row + 24], 0.8 * rest[row + 30])
    }

    /// Without a Subject the focus plane is what the defocus map reads as in focus.
    func testWithoutASubjectTheFocusIsWhatsSharp() throws {
        let (d, _, s) = scene()
        let (rest, near) = try XCTUnwrap(DepthBlur.sigmas(depth: d, matte: nil, measured: s, width: w, height: h))
        XCTAssertNil(near)
        XCTAssertLessThan(rest[20 * w + 8], 0.02)
        XCTAssertGreaterThan(rest[20 * w + 60], 0.1)
    }

    /// No depth away from the focus plane (a flat picture): nothing to scale by, so none.
    func testAFlatPictureHasNoScale() {
        let d = [Float](repeating: 0.5, count: w * h), s = [Float](repeating: 0.2, count: w * h)
        XCTAssertNil(DepthBlur.sigmas(depth: d, matte: nil, measured: s, width: w, height: h))
    }

    /// Filling keeps what's known and fills the rest from it smoothly.
    func testFillingKeepsWhatsKnown() {
        var v = [Float](), known = [Bool]()
        for y in 0..<h { for x in 0..<w { v.append(Float(x + y)); known.append(x >= 32) } }
        let f = DepthBlur.filled(v, known: known, width: w, height: h)
        XCTAssertEqual(f[10 * w + 40], 50)
        XCTAssertEqual(f[10 * w + 31], 10 + 32, accuracy: 2, "next to the known: about the nearest")
        XCTAssertTrue(f.allSatisfy { $0.isFinite })
    }

    /// The bake measures the depth once, and a record without it is baked again.
    func testTheBakeMeasuresTheDepth() {
        let decoded = CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.4)).cropped(to: CGRect(x: 0, y: 0, width: 96, height: 64))
        let made = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 518, height: 392))
        var calls = 0
        let none = EditMasks.unmeasured
        XCTAssertTrue(none.needsBaking, "no depth yet")
        let baked = none.baking(reference: decoded, half: { nil }, depth: { _ in calls += 1; return made })
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(baked.depth)
        XCTAssertFalse(baked.needsBaking)
        _ = baked.baking(reference: decoded, half: { nil }, depth: { _ in calls += 1; return made })
        XCTAssertEqual(calls, 1, "kept, not measured again")
    }
}
