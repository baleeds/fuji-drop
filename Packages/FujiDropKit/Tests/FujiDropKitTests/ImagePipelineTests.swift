@testable import FujiDropKit
import CoreGraphics
import XCTest

/// The pipeline the photo viewers page through: one decode per key, the photo on screen ahead
/// of its neighbours, neighbours dropped when they scroll away, and a cache bounded by bytes.
final class ImagePipelineTests: XCTestCase {
    func testTwoCallersShareOneDecode() async throws {
        let decodes = Counter()
        let gate = Gate()
        let pipeline = ImagePipeline(costLimit: 1_000_000, concurrency: 2, run: gate.run)
        let request = ImagePipeline.Request(key: "a", priority: .visible) {
            decodes.add("a")
            return Self.image(10)
        }
        async let first = pipeline.image(for: request)
        async let second = pipeline.image(for: request)
        await gate.waitForRunning(1)
        await gate.releaseAll()
        let (a, b) = await (first, second)
        XCTAssertNotNil(a)
        XCTAssertTrue(a === b)
        XCTAssertEqual(decodes.values, ["a"])
    }

    func testTheVisiblePhotoGoesAheadOfNeighbours() async throws {
        let decodes = Counter()
        let gate = Gate()
        let pipeline = ImagePipeline(costLimit: 1_000_000, concurrency: 1, run: gate.run)
        @Sendable func request(_ key: String, _ priority: ImagePipeline.Priority) -> ImagePipeline.Request {
            ImagePipeline.Request(key: key, priority: priority) { decodes.add(key); return Self.image(10) }
        }
        async let busy = pipeline.image(for: request("busy", .visible))
        await gate.waitForRunning(1)
        async let near = pipeline.image(for: request("near", .nearby))
        await pipeline.waitForQueued(1)
        async let shown = pipeline.image(for: request("shown", .visible))
        await pipeline.waitForQueued(2)
        await gate.releaseAll()
        _ = await (busy, near, shown)
        XCTAssertEqual(decodes.values, ["busy", "shown", "near"])
    }

    func testCancelledNeighboursAreNotDecoded() async throws {
        let decodes = Counter()
        let gate = Gate()
        let pipeline = ImagePipeline(costLimit: 1_000_000, concurrency: 1, run: gate.run)
        async let busy = pipeline.image(for: .init(key: "busy", priority: .visible) { decodes.add("busy"); return Self.image(10) })
        await gate.waitForRunning(1)
        async let gone = pipeline.image(for: .init(key: "gone", priority: .nearby) { decodes.add("gone"); return Self.image(10) })
        await pipeline.waitForQueued(1)
        await pipeline.cancel(keys: ["gone"])
        let dropped = await gone
        XCTAssertNil(dropped)
        await gate.releaseAll()
        _ = await busy
        XCTAssertEqual(decodes.values, ["busy"])
    }

    func testACancelledTaskDropsItsNeighbour() async throws {
        let decodes = Counter()
        let gate = Gate()
        let pipeline = ImagePipeline(costLimit: 1_000_000, concurrency: 1, run: gate.run)
        async let busy = pipeline.image(for: .init(key: "busy", priority: .visible) { decodes.add("busy"); return Self.image(10) })
        await gate.waitForRunning(1)
        let task = Task { await pipeline.image(for: .init(key: "gone", priority: .nearby) { decodes.add("gone"); return Self.image(10) }) }
        await pipeline.waitForQueued(1)
        task.cancel()
        let dropped = await task.value
        XCTAssertNil(dropped)
        await gate.releaseAll()
        _ = await busy
        XCTAssertEqual(decodes.values, ["busy"])
    }

    func testTheCacheKeepsTheMostRecentWithinItsCost() async throws {
        // A 10×10 image costs 400 bytes: room for two.
        let pipeline = ImagePipeline(costLimit: 800, concurrency: 2)
        for key in ["a", "b"] {
            _ = await pipeline.image(for: .init(key: key, priority: .visible) { Self.image(10) })
        }
        _ = await pipeline.cached("a")   // a is used again: b is now the oldest
        _ = await pipeline.image(for: .init(key: "c", priority: .visible) { Self.image(10) })
        let a = await pipeline.cached("a"), b = await pipeline.cached("b"), c = await pipeline.cached("c")
        XCTAssertNotNil(a)
        XCTAssertNil(b)
        XCTAssertNotNil(c)
    }

    // MARK: Helpers

    static func image(_ side: Int) -> CGImage {
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }
}

/// Records decodes in order, from any thread.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ key: String) { lock.withLock { list.append(key) } }
    var values: [String] { lock.withLock { list } }
}

/// Holds decodes until released, so tests can line requests up behind a busy one.
private actor Gate {
    private var running = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var watchers: [(Int, CheckedContinuation<Void, Never>)] = []

    nonisolated var run: @Sendable (@escaping @Sendable () -> CGImage?) async -> CGImage? {
        { work in
            await self.enter()
            return work()
        }
    }

    private func enter() async {
        running += 1
        for (n, c) in watchers where running >= n { c.resume() }
        watchers.removeAll { running >= $0.0 }
        if released { return }
        await withCheckedContinuation { held.append($0) }
    }

    func waitForRunning(_ n: Int) async {
        if running >= n { return }
        await withCheckedContinuation { watchers.append((n, $0)) }
    }

    func releaseAll() {
        released = true
        held.forEach { $0.resume() }
        held = []
    }
}
