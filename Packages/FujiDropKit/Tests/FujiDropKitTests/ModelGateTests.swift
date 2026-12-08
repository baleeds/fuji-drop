import Foundation
import XCTest
@testable import FujiDropKit

/// M4bM: every model call through one gate (`ModelGate`).
final class ModelGateTests: XCTestCase {
    /// Calls on many threads, each noting how many of each kind run at once.
    private final class Running: @unchecked Sendable {
        let lock = NSLock()
        var heavy = 0, mostHeavy = 0, lightBesideHeavy = false
    }

    func testHeavyCallsTakeTurnsAndLightOnesRunBeside() {
        let running = Running()
        DispatchQueue.concurrentPerform(iterations: 8) { i in
            if i % 2 == 0 {
                ModelGate.run("test heavy", .heavy) {
                    running.lock.withLock { running.heavy += 1; running.mostHeavy = max(running.mostHeavy, running.heavy) }
                    usleep(20_000)
                    running.lock.withLock { running.heavy -= 1 }
                }
            } else {
                for _ in 0..<20 {
                    ModelGate.run("test light", .light) {
                        running.lock.withLock { if running.heavy > 0 { running.lightBesideHeavy = true } }
                    }
                    usleep(2_000)
                }
            }
        }
        XCTAssertEqual(running.mostHeavy, 1, "two heavy calls ran at once")
        XCTAssertTrue(running.lightBesideHeavy, "light calls waited for a heavy one")
    }

    func testEachCallIsCountedAndLogged() {
        let lines = Counter()
        ModelGate.log = { lines.add($0) }
        defer { ModelGate.log = nil }
        for _ in 0..<3 { ModelGate.run("test counted", .light) { _ = [UInt8](repeating: 1, count: 1 << 20) } }
        XCTAssertEqual(ModelGate.stats["test counted"]?.calls, 3)
        XCTAssertEqual(lines.values.filter { $0.hasPrefix("model test counted: footprint") }.count, 3, "\(lines.values)")
    }

    func testAKeptModelLetGoLoadsAgain() throws {
        let kept = GatedModel("FaceBlendshapes")
        XCTAssertFalse(kept.release(), "not loaded yet")
        let first = try kept.loaded()
        XCTAssertTrue(try kept.loaded() === first, "kept between calls")
        ModelGate.releaseKept(because: "test")
        XCTAssertFalse(kept.release(), "let go by the gate")
        XCTAssertFalse(try kept.loaded() === first, "loaded again")
    }

    func testAModelThatCantLoadIsntTriedAgain() {
        let missing = GatedModel("NoSuchModel")
        XCTAssertThrowsError(try missing.loaded()) { XCTAssertTrue($0 is GatedModel.LoadFailed) }
        ModelGate.resetStats()
        XCTAssertThrowsError(try missing.loaded())
        XCTAssertNil(ModelGate.stats["NoSuchModel load"], "tried again")
    }
}
