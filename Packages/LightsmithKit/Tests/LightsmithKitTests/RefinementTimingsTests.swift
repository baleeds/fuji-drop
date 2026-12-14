@testable import LightsmithKit
import XCTest

/// The masks plan's M4b measurement 1 on the Mac: `RefinementTimings` on the first of
/// `AutoReference.selectedRAFs` (LIGHTSMITH_TEST_RAF). Run optimised: `tools/auto-tests.sh RefinementTimingsTests`.
final class RefinementTimingsTests: XCTestCase {
    func testRefinements() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
        print(try RefinementTimings.measure(EditRenderer.Source(url: url)))
    }
}
