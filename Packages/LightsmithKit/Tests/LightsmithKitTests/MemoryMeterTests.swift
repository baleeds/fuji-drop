@testable import LightsmithKit
import XCTest

final class MemoryMeterTests: XCTestCase {
    /// 200 MB touched and let go while the meter runs: its peak takes it in. Mapped fresh, not
    /// from the allocator, which may hand back pages already counted (after the matting tests).
    func testSeesMemoryUsedMeanwhile() throws {
        let meter = MemoryMeter.start()
        let size = 200 << 20
        let raw = try XCTUnwrap(mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0))
        XCTAssertNotEqual(raw, MAP_FAILED)
        let big = raw.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: size, by: 4096) { big[i] = 1 }
        usleep(50_000)
        XCTAssertEqual(big[4096], 1)
        munmap(raw, size)
        let reading = meter.stop()
        XCTAssertGreaterThan(reading.peakFootprint - reading.startFootprint, 150 << 20, "\(reading)")
        XCTAssertNil(reading.leastAvailable, "iOS only")
    }
}
