import CoreGraphics
import XCTest
@testable import FujiDropKit

/// The keep queue's sequencing with a fake host: no camera, no Photos.
@MainActor
final class KeepQueueTests: XCTestCase {
    struct Denied: Error {}
    struct Broken: Error, LocalizedError { var errorDescription: String? { "broken" } }

    final class Host: KeepQueueHost {
        var files: [String: String] = [:]
        var kept: Set<String> = []
        var failing: [String: Error] = [:]
        var denied = false
        /// Keeps that started, in order, and their prefetches.
        var started: [String] = []
        var prefetched: [String] = []
        var running = 0, mostAtOnce = 0
        var log: [String] = []
        /// While set, keeps wait here, so a test can act mid-run.
        var hold: CheckedContinuation<Void, Never>?
        var holding = false

        init(_ ids: [String]) {
            for id in ids { files[id] = "cam/\(id)-1" }
        }

        func keepKey(of id: String) -> String? { files[id] }
        func isKept(_ id: String) -> Bool { kept.contains(id) }
        func keepThumbnail(of id: String) -> CGImage? { nil }
        func prefetch(_ id: String) async { prefetched.append(id) }
        func isAccessDenied(_ error: Error) -> Bool { error is Denied }
        var destinationName: String { "Test" }
        func record(_ text: String) { log.append(text) }

        func keep(id: String, key: String, prefetchNext: @escaping @MainActor () -> Void) async throws {
            started.append(id)
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            defer { running -= 1 }
            prefetchNext()
            if holding { await withCheckedContinuation { hold = $0 } }
            await Task.yield()
            try Task.checkCancellation()
            if denied { throw Denied() }
            if let error = failing[id] { throw error }
            kept.insert(id)
        }

        func release() {
            holding = false
            hold?.resume()
            hold = nil
        }
    }

    /// Lets the queue's tasks run until `done` holds (or fails after a while).
    private func settle(_ done: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 where !done() {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(done(), "timed out", file: file, line: line)
    }

    func testKeepsOneAtATimeInOrderAndPrefetchesTheNext() async {
        let host = Host(["a", "b", "c"])
        let queue = KeepQueue(host: host)
        queue.save(["a", "b", "c"])
        XCTAssertEqual(queue.progress?.total, 3)
        await settle { queue.progress?.state == .finished }
        XCTAssertEqual(host.started, ["a", "b", "c"])
        XCTAssertEqual(host.mostAtOnce, 1)
        XCTAssertEqual(host.kept, ["a", "b", "c"])
        XCTAssertEqual(queue.progress?.phase, .done)
        XCTAssertEqual(queue.progress?.savedCount, 3)
        await settle { host.prefetched.count == 2 }
        XCTAssertEqual(host.prefetched, ["b", "c"])
    }

    func testSkipsKeptUnknownAndAlreadyQueued() async {
        let host = Host(["a", "b"])
        host.kept = ["a"]
        host.holding = true
        let queue = KeepQueue(host: host)
        queue.save(["a", "b", "missing"])
        queue.save(["b"])
        XCTAssertEqual(queue.progress?.total, 1)
        await settle { host.hold != nil }
        // Being kept right now: not queued a second time.
        queue.save(["b"])
        XCTAssertEqual(queue.progress?.total, 1)
        host.release()
        await settle { queue.progress?.state == .finished }
        XCTAssertEqual(host.started, ["b"])
    }

    func testFailuresAreCountedAndRetried() async {
        let host = Host(["a", "b"])
        host.failing["a"] = Broken()
        let queue = KeepQueue(host: host)
        queue.save(["a", "b"])
        await settle { queue.progress?.state == .finished }
        XCTAssertEqual(queue.progress?.phase, .partial)
        XCTAssertEqual(queue.progress?.failures, [KeepQueue.Failure(id: "a", reason: "broken")])
        XCTAssertEqual(queue.progress?.savedCount, 1)

        host.failing = [:]
        queue.retryFailed()
        await settle { queue.progress?.state == .finished }
        XCTAssertEqual(queue.progress?.phase, .done)
        XCTAssertEqual(queue.progress?.total, 1)
        XCTAssertEqual(host.kept, ["a", "b"])
    }

    /// Queued again after failing: the old failure no longer counts.
    func testRequeueingForgetsTheFailure() async {
        let host = Host(["a"])
        host.failing["a"] = Broken()
        let queue = KeepQueue(host: host)
        queue.save(["a"])
        await settle { queue.progress?.state == .finished }
        host.failing = [:]
        queue.save(["a"])
        XCTAssertEqual(queue.progress?.failures, [])
        await settle { queue.progress?.state == .finished }
        XCTAssertEqual(queue.progress?.phase, .done)
        XCTAssertEqual(queue.progress?.total, 1)
        XCTAssertEqual(queue.progress?.done, 1)
    }

    func testAccessDeniedBlocksUntilResumed() async {
        let host = Host(["a", "b"])
        host.denied = true
        let queue = KeepQueue(host: host)
        queue.save(["a", "b"])
        await settle { queue.progress?.state == .blocked }
        XCTAssertEqual(queue.progress?.done, 0)
        XCTAssertEqual(host.log.last, "Save: Test access not granted.")

        host.denied = false
        queue.resume()
        await settle { queue.progress?.state == .finished }
        XCTAssertEqual(host.kept, ["a", "b"])
        XCTAssertEqual(queue.progress?.phase, .done)
    }

    func testCancelStopsTheRest() async {
        let host = Host(["a", "b", "c"])
        host.holding = true
        let queue = KeepQueue(host: host)
        queue.save(["a", "b", "c"])
        await settle { host.hold != nil }
        queue.cancel()
        XCTAssertEqual(queue.progress?.phase, .stopped)
        host.release()
        await settle { host.running == 0 }
        XCTAssertEqual(host.started, ["a"])
        XCTAssertEqual(queue.progress?.phase, .stopped)
    }

    func testUnqueueDropsAWaitingFrame() async {
        let host = Host(["a", "b"])
        host.holding = true
        let queue = KeepQueue(host: host)
        queue.save(["a", "b"])
        await settle { host.hold != nil }
        // "a" is being written: it stays. "b" hasn't started: it goes.
        queue.unqueue(key: "cam/a-1")
        queue.unqueue(key: "cam/b-1")
        XCTAssertEqual(queue.progress?.total, 1)
        host.release()
        await settle { queue.progress?.state == .finished }
        XCTAssertEqual(host.started, ["a"])
    }

    func testResetDropsEverything() async {
        let host = Host(["a"])
        host.holding = true
        let queue = KeepQueue(host: host)
        queue.save(["a"])
        await settle { host.hold != nil }
        queue.reset()
        XCTAssertNil(queue.progress)
        host.release()
        await settle { host.running == 0 }
        XCTAssertNil(queue.progress)
    }
}
