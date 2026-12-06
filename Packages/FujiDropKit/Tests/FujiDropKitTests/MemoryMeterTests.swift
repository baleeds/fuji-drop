@testable import FujiDropKit
import XCTest

final class MemoryMeterTests: XCTestCase {
    /// 200 MB touched and let go while the meter runs: its peak takes it in.
    func testSeesMemoryUsedMeanwhile() {
        let meter = MemoryMeter.start()
        do {
            var big = [UInt8](repeating: 0, count: 200 << 20)
            for i in stride(from: 0, to: big.count, by: 4096) { big[i] = 1 }
            usleep(50_000)
            XCTAssertEqual(big[4096], 1)
        }
        let reading = meter.stop()
        XCTAssertGreaterThan(reading.peakFootprint - reading.startFootprint, 150 << 20, "\(reading)")
        XCTAssertNil(reading.leastAvailable, "iOS only")
    }
}
