@testable import FujiDropKit
import XCTest

/// The culling model end to end on real RAFs from a folder (the Mac's card reader path):
/// days, moments, the Mac's day copy and keeping. Needs `FUJIDROP_TEST_RAF` (an X-T1 RAF),
/// linked into a folder under several names; skipped otherwise.
@MainActor
final class CullingModelTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUJIDROP_TEST_RAF"] else {
            throw XCTSkip("Set FUJIDROP_TEST_RAF to an X-T1 RAF to run this test.")
        }
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("Card-\(UUID().uuidString)", isDirectory: true)
        let dcim = folder.appendingPathComponent("DCIM/100_FUJI", isDirectory: true)
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        for n in 1...3 {
            try FileManager.default.linkOrCopy(URL(fileURLWithPath: path),
                                               to: dcim.appendingPathComponent(String(format: "DSCF%04d.RAF", n)))
        }
    }

    override func tearDown() async throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testFolderSessionCopiesTheOpenDayAndKeeps() async throws {
        let destination = RecordingDestination()
        let model = CullingModel(destination: destination, store: MemoryCullingStore(), configuration: .mac)
        model.importFiles([folder], folder: true)
        try await until("the card is read") { model.connection == .connected && model.days.count == 1 }
        XCTAssertEqual(model.shots.count, 3)

        // Opening the day reads its previews and groups it (three shots at one time are one
        // moment), and starts copying its RAFs.
        let day = try XCTUnwrap(model.days.first)
        model.select(dayID: day.id)
        try await until("previews and moments") { model.dayProcessed == 3 && !model.moments.isEmpty }
        XCTAssertEqual(model.moments.flatMap { $0 }.sorted(), model.order.sorted())

        // The day copy brings every RAF of the day into the cache, previews first.
        XCTAssertEqual(model.dayCopy.total, 3)
        try await until("the day copy", timeout: 120) { model.dayCopy.copied == 3 }
        for id in model.order { XCTAssertNotNil(model.cachedRawURL(id), "\(id) copied") }

        // Keeping goes straight to the destination from the copied RAF.
        let id = model.order[0]
        model.toggleSelection(id)
        XCTAssertTrue(model.isSelected(id), "counts as kept at once")
        try await until("the keep", timeout: 120) { model.isSaved(id) }
        let kept = await destination.frames
        XCTAssertEqual(kept.map(\.name), [id])
        XCTAssertEqual(kept.first?.moment, model.keepers[model.shots[id]!.key]?.moment)

        // Ejecting (ending the session on purpose) clears the copies.
        let copy = try XCTUnwrap(model.cachedRawURL(model.order[1]))
        model.endSession()
        try await until("the cache cleared") { !FileManager.default.fileExists(atPath: copy.path) }
    }

    /// A frame kept on the iPhone, where the camera was "X-T1", shows as kept from a card
    /// reader, where it's "Phone" (files) or the card's volume name.
    func testKeptOnAnotherDeviceMatchesByFile() async throws {
        let model = CullingModel(destination: RecordingDestination(), store: MemoryCullingStore(), configuration: .mac)
        model.importFiles([folder], folder: true)
        try await until("the card is read") { model.connection == .connected && model.days.count == 1 }
        let id = try XCTUnwrap(model.shots.keys.sorted().first)
        let here = try XCTUnwrap(model.shots[id]?.key)
        let there = "X-T1/" + CullingModel.Shot.fileIdentity(here)
        XCTAssertNotEqual(here, there)
        model.keptElsewhere = [there]
        XCTAssertTrue(model.isSelected(id))
        XCTAssertTrue(model.isSaved(id))
        XCTAssertEqual(model.keptElsewhereKey(here), there, "deselecting removes the library's keeper")
        XCTAssertEqual(model.shots.keys.filter(model.isSelected).count, 1, "only that file")
    }

    func testThePhoneCopiesNothing() async throws {
        let model = CullingModel(destination: RecordingDestination(), store: MemoryCullingStore(), configuration: .iPhone)
        model.importFiles([folder], folder: true)
        try await until("the card is read") { model.connection == .connected && model.days.count == 1 }
        model.select(dayID: try XCTUnwrap(model.days.first).id)
        XCTAssertEqual(model.dayCopy.total, 0)
        XCTAssertNil(model.copyWorker)
        model.endSession()
    }

    private func until(_ what: String, timeout: TimeInterval = 60, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// Records what was kept, as a library would.
private actor RecordingDestination: KeepDestination {
    private(set) var frames: [KeptFrame] = []

    nonisolated var name: String { "Test" }

    func keep(_ frame: KeptFrame) async throws -> String {
        frames.append(frame)
        return frame.key
    }

    func remove(id: String, key: String) async -> Bool { true }

    nonisolated func isAccessDenied(_ error: Error) -> Bool { false }
}
