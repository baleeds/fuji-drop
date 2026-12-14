@testable import LightsmithKit
import CoreImage
import XCTest

/// Masks come from the photo's reference decode (`ReferenceDecode`, docs/MASKS-PLAN.md M1): the
/// same whatever the edit's exposure, white balance or noise reduction.
final class ReferenceDecodeTests: XCTestCase {
    /// A reading made for any edit gives the models the reference decode's picture, and its masks
    /// say so; its own decode (Auto's, the analysis') is still the edit's.
    func testTheModelsSeeTheReferenceDecodeWhateverTheEdit() throws {
        let source = try ZoomedRenderTests.fixture()
        let reference = PhotoReading(reference: source)
        let expected = Array(try XCTUnwrap(EditRenderer.rgba8Bytes(try reference.picture)))
        let base = source.filmBaseExposure
        let edits: [(String, PhotoReading)] = [
            ("the reference", PhotoReading(source, baseExposure: base)),
            ("an old edit's base exposure", PhotoReading(source, baseExposure: base + 1.5)),
            ("the edit's own noise reduction", PhotoReading(source, baseExposure: base,
                                                            noise: .some(.init(luminance: 0.8, color: 0.1, sharpness: 0.2)))),
        ]
        for (name, reading) in edits {
            XCTAssertEqual(Array(try XCTUnwrap(EditRenderer.rgba8Bytes(try reading.picture))), expected, name)
        }
        // The old edit's own decode is still at its base exposure: brighter than the models'.
        let old = edits[1].1
        XCTAssertGreaterThan(EditRenderer.mean(try old.decoded), EditRenderer.mean(try reference.decoded) * 2)
    }

    /// Render keeps given masks whatever the edit's exposure, white balance and noise reduction
    /// (it used to measure again when the edit's base exposure differed).
    func testMasksAreTheReferenceDecodesWhateverTheEdit() throws {
        let source = try ZoomedRenderTests.fixture()

        // A hand-made mask over the left half, which no measurement would give.
        let (w, h) = (Int(source.size.width), Int(source.size.height))
        let left = EditRenderer.maskImage((0..<w * h).map { $0 % w < w / 2 ? 1 : 0 }, width: w, height: h)
        let none = EditRenderer.maskImage([Float](repeating: 0, count: w * h), width: w, height: h)
        let given = EditMasks(people: PeopleMask(person: left, skin: none,
                                                 personCoverage: 0.5, skinCoverage: 0, personTones: RegionTones(midtone: 0.5)),
                              scene: nil, sceneError: nil)
        for change in [{ (s: inout EditSettings) in s.baseExposure += 1 }, { $0.exposure = 0.7 }, { $0.temperature = 3500 },
                       { $0.noise = .init(luminance: 0.9, color: 0.2, sharpness: 0.1) }] {
            var s = EditSettings.unedited(source)
            s[.person].exposure = 1
            change(&s)
            let withGiven = try EditRenderer.render(source, settings: s, scale: 0.5, masks: given)
            let measured = try EditRenderer.render(source, settings: s, scale: 0.5)
            // The given mask lifts only the left half; measured ones (no people here) lift nothing.
            let e = withGiven.extent
            let quarter = CGRect(x: e.minX, y: e.minY, width: e.width / 4, height: e.height)
            let leftLift = EditRenderer.mean(withGiven.cropped(to: quarter)) / EditRenderer.mean(measured.cropped(to: quarter))
            XCTAssertGreaterThan(leftLift, 1.2, "\(s)")
        }
    }

    /// The matting decode fits the matting model's input as it is: an X-T1's half (2448×1632),
    /// and a D7200's (6000×4000, half 3000 px) brought down to 2448×1632, landscape or portrait.
    func testTheMattingDecodeFitsTheModel() throws {
        XCTAssertEqual(ReferenceDecode.mattingFit.long, Double(SubjectMatting.functions[0].width))
        XCTAssertEqual(ReferenceDecode.mattingFit.short, Double(SubjectMatting.functions[0].height))
        for (w, h) in [(4896, 3264), (6000, 4000), (4000, 6000)] {
            let source = try ZoomedRenderTests.fixture(width: w, height: h)
            let decoded = try ReferenceDecode.mattingDecode(source)
            let (long, short) = (max(decoded.extent.width, decoded.extent.height), min(decoded.extent.width, decoded.extent.height))
            XCTAssertLessThanOrEqual(long, 2464, "\(w)×\(h)")
            XCTAssertLessThanOrEqual(short, 1632, "\(w)×\(h)")
            XCTAssertEqual(long, 2448, accuracy: 1, "\(w)×\(h)")
        }
    }
}
