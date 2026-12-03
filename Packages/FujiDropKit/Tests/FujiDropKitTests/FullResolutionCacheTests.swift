@testable import FujiDropKit
import XCTest

/// Compare's full-size renders: one render shared by callers asking at once, kept afterwards.
/// Needs `FUJIDROP_TEST_RAF` (an X-T1 RAF); skipped otherwise.
final class FullResolutionCacheTests: XCTestCase {
    func testSharesOneRenderAndKeepsIt() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUJIDROP_TEST_RAF"] else {
            throw XCTSkip("Set FUJIDROP_TEST_RAF to an X-T1 RAF to run this test.")
        }
        let raw = URL(fileURLWithPath: path)
        let cache = FullResolutionCache()
        XCTAssertNil(cache.cached(raw: raw))
        async let a = cache.load(raw: raw)
        async let b = cache.load(raw: raw)
        let (first, second) = await (a, b)
        let image = try XCTUnwrap(first)
        XCTAssertTrue(image === second, "one render for both")
        XCTAssertGreaterThan(image.width, 4000, "full resolution, not the 1920 px preview")
        XCTAssertTrue(cache.cached(raw: raw) === image)
    }
}
