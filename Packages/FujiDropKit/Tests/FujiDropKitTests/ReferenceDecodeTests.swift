@testable import FujiDropKit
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
            XCTAssertEqual(reading.reference, ReferenceDecode.key(for: source), name)
            XCTAssertEqual(Array(try XCTUnwrap(EditRenderer.rgba8Bytes(try reading.picture))), expected, name)
        }
        // The old edit's own decode is still at its base exposure: brighter than the models'.
        let old = edits[1].1
        XCTAssertGreaterThan(try Self.mean(old.decoded), try Self.mean(reference.decoded) * 2)
    }

    /// `EditMasks.measure` is the reference decode's, and render keeps given masks whatever the
    /// edit's exposure, white balance and noise reduction (it used to measure again when the
    /// edit's base exposure differed).
    func testMasksAreTheReferenceDecodesWhateverTheEdit() throws {
        let source = try ZoomedRenderTests.fixture()
        let masks = try EditMasks.measure(source, scene: false, faces: false, subject: false)
        XCTAssertEqual(masks.reference, ReferenceDecode.key(for: source))

        // A hand-made mask over the left half, which no measurement would give.
        let (w, h) = (Int(source.size.width), Int(source.size.height))
        let left = EditRenderer.maskImage((0..<w * h).map { $0 % w < w / 2 ? 1 : 0 }, width: w, height: h)
        let none = EditRenderer.maskImage([Float](repeating: 0, count: w * h), width: w, height: h)
        let given = EditMasks(people: PeopleMask(person: left, skin: none,
                                                 personCoverage: 0.5, skinCoverage: 0, personTones: RegionTones(midtone: 0.5)),
                              scene: nil, sceneError: nil, reference: masks.reference)
        for change in [{ (s: inout EditSettings) in s.baseExposure += 1 }, { $0.exposure = 0.7 }, { $0.temperature = 3500 },
                       { $0.noise = .init(luminance: 0.9, color: 0.2, sharpness: 0.1) }] {
            var s = EditSettings.unedited(source)
            s.peopleExposure = 1
            change(&s)
            let withGiven = try EditRenderer.render(source, settings: s, scale: 0.5, masks: given)
            let measured = try EditRenderer.render(source, settings: s, scale: 0.5)
            // The given mask lifts only the left half; measured ones (no people here) lift nothing.
            let e = withGiven.extent
            let leftLift = try Self.mean(withGiven.cropped(to: CGRect(x: e.minX, y: e.minY, width: e.width / 4, height: e.height)))
                / Self.mean(measured.cropped(to: CGRect(x: e.minX, y: e.minY, width: e.width / 4, height: e.height)))
            XCTAssertGreaterThan(leftLift, 1.2, "\(s)")
        }
    }

    static func mean(_ image: CIImage) throws -> Double {
        var px = [Float](repeating: 0, count: 4)
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        EditRenderer.context.render(average, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: nil)
        return Double(px[0] + px[1] + px[2]) / 3
    }
}
