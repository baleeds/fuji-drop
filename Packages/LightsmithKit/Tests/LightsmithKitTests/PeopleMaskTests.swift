import CoreImage
@testable import LightsmithKit
import ImageIO
import XCTest

/// Measures the People mask on a real group photo. Set `LIGHTSMITH_TEST_GROUP` to a JPEG
/// (and optionally `LIGHTSMITH_TEST_MIN_PEOPLE` to the share of the picture that's people,
/// e.g. 0.35); skipped otherwise.
final class PeopleMaskTests: XCTestCase {
    func testGroupPhotoFindsEveryone() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LIGHTSMITH_TEST_GROUP"] else {
            throw XCTSkip("Set LIGHTSMITH_TEST_GROUP to a group photo to run this test.")
        }
        let image = CIImage(contentsOf: URL(fileURLWithPath: path))!
        let scale = Double(EditAnalysis.decodeLongEdge) / max(image.extent.width, image.extent.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(small, from: small.extent, format: .RGBA8, colorSpace: SRGB.space))

        let started = Date()
        let mask = try XCTUnwrap(PeopleMask.measure(cg))
        print(String(format: "People %.1f%% of the photo, skin %.1f%%, %.1f s",
                     mask.personCoverage * 100, mask.skinCoverage * 100, Date().timeIntervalSince(started)))
        let minimum = env["LIGHTSMITH_TEST_MIN_PEOPLE"].flatMap(Double.init) ?? 0.3
        XCTAssertGreaterThan(mask.personCoverage, minimum)
    }
}
