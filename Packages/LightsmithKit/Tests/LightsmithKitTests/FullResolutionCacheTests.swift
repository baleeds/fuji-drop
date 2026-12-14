@testable import LightsmithKit
import XCTest

/// Compare's full-size renders: one render shared by callers asking at once, kept afterwards.
/// Needs `LIGHTSMITH_TEST_RAF` (an X-T1 RAF); skipped otherwise.
final class FullResolutionCacheTests: XCTestCase {
    func testSharesOneRenderAndKeepsIt() async throws {
        guard let path = ProcessInfo.processInfo.environment["LIGHTSMITH_TEST_RAF"] else {
            throw XCTSkip("Set LIGHTSMITH_TEST_RAF to an X-T1 RAF to run this test.")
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
        cache.removeAll()
        XCTAssertNil(cache.cached(raw: raw))
    }

    /// Frames passed over in compare don't hold up the one on screen: a render nobody waits
    /// for any more is dropped before it starts, and the next caller gets a fresh one.
    func testDropsARenderNobodyWaitsFor() async throws {
        guard let path = ProcessInfo.processInfo.environment["LIGHTSMITH_TEST_RAF"] else {
            throw XCTSkip("Set LIGHTSMITH_TEST_RAF to an X-T1 RAF to run this test.")
        }
        let raw = URL(fileURLWithPath: path)
        let cache = FullResolutionCache()
        // Hold the render queue so the render can't start before its caller leaves.
        let busy = Task { await Background.raw { Thread.sleep(forTimeInterval: 0.5) } }
        let passed = Task { await cache.load(raw: raw) }
        try await Task.sleep(for: .milliseconds(100))
        passed.cancel()
        let dropped = await passed.value
        XCTAssertNil(dropped)
        await busy.value
        XCTAssertNil(cache.cached(raw: raw), "never rendered")
        let image = await cache.load(raw: raw)
        XCTAssertNotNil(image, "a later caller renders it")
    }
}
