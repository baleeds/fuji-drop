@testable import FujiDropKit
import XCTest

/// The masks plan's baseline timings (`docs/MASKS-PLAN.md`, P0) on the Mac: `RenderTimings` on
/// the first of `AutoReference.selectedRAFs` (FUJIDROP_TEST_RAF, or FUJIDROP_SAMPLES=1 with
/// FUJIDROP_ONLY=name). Run optimised: `tools/auto-tests.sh RenderTimingsTests` with
/// FUJIDROP_ONLY=DSCF0765.
final class RenderTimingsTests: XCTestCase {
    func testBaseline() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set FUJIDROP_TEST_RAF.") }
        print(try RenderTimings.measure(EditRenderer.Source(url: url)))
    }
}
