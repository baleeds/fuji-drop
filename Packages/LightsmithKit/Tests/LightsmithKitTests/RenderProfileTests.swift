import XCTest
@testable import LightsmithKit

/// The render spike's profile on this Mac (docs/render-spike.md). Minutes: only with
/// LIGHTSMITH_PROFILE=1, on `samples/DSCF2065.RAF` (or LIGHTSMITH_TEST_RAF).
final class RenderProfileTests: XCTestCase {
    func testProfile() throws {
        guard ProcessInfo.processInfo.environment["LIGHTSMITH_PROFILE"] == "1" else { throw XCTSkip("Set LIGHTSMITH_PROFILE=1") }
        let raw = ProcessInfo.processInfo.environment["LIGHTSMITH_TEST_RAF"].map(URL.init(fileURLWithPath:))
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("samples/DSCF2065.RAF")
        try RenderProfile.run(raw: raw) { print("PROFILE \($0)") }
    }
}
