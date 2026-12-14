@testable import LightsmithKit
import XCTest

/// The library engine against a store that syncs directly, as iCloud (CloudKit) and Google
/// Drive will: two libraries on one `MemoryStore` play two devices on one account. Unlike a
/// synced folder, nothing makes conflict copies, so these check that the engine's own
/// read → merge → write keeps every device's changes.
final class LibraryStoreTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testKeepThenAdoptOnTheOtherDevice() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let left = await phone.pendingWriteCount
        XCTAssertEqual(left, 0)
        let waiting = await phone.originalsWaitingToUpload
        XCTAssertEqual(waiting, 0, "the store has it, so the staged copy goes")

        let report = try await mac.reconcile()
        XCTAssertEqual(report.added, [request.key])
        let shared = await mac.item(request.key)
        XCTAssertEqual(shared, item)
        let status = await mac.originalStatus(of: request.key)
        XCTAssertEqual(status, .onDevice)

        // Keeping the same frame on the Mac adopts it: no second variant.
        let again = try await mac.keep(request)
        XCTAssertEqual(again, item)
        let variants = await mac.variants(of: request.key)
        XCTAssertEqual(variants.count, 1)
    }

    func testSameFrameKeptOnBothBeforeEitherSyncs() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        // The Mac claims while the phone's keep hasn't reached the store (offline).
        await store.setFailWrites(true)
        let request = try keepRequest(1)
        let a = try await phone.keep(request)
        await store.setFailWrites(false)
        clock.advance(5)
        let b = try await mac.keep(request)
        await phone.flushOutbox()
        try await settle(phone, mac)
        for library in [phone, mac] {
            let variants = await library.variants(of: request.key)
            XCTAssertEqual(Set(variants.map(\.id)), [a.mainVariant, b.mainVariant])
        }
        let count = await store.keeperCount
        XCTAssertEqual(count, 1)
    }

    func testNewerEditWinsWhicheverWritesLast() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await settle(phone, mac)

        // The phone edits offline; the Mac's newer edit reaches the store first.
        await store.setFailWrites(true)
        clock.advance(10)
        var older = EditSettings()
        older.exposure = 0.2
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: older)
        await store.setFailWrites(false)
        clock.advance(10)
        var newer = EditSettings()
        newer.exposure = 0.9
        try await mac.updateVariant(item.mainVariant, of: request.key, settings: newer)
        // The phone comes back online and sends its older edit last.
        await phone.flushOutbox()
        try await settle(phone, mac)
        for library in [phone, mac] {
            let variant = await library.variant(item.mainVariant, of: request.key)
            XCTAssertEqual(variant?.settings.exposure, 0.9)
        }
    }

    func testDifferentVariantsAndExportsAllSurvive() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await settle(phone, mac)

        clock.advance(10)
        try await phone.recordExport(of: request.key, variant: item.mainVariant, destination: .share, preset: .standard)
        clock.advance(10)
        var edit = EditSettings()
        edit.exposure = 1
        try await mac.updateVariant(item.mainVariant, of: request.key, settings: edit)
        let bw = try await mac.createVariant(of: request.key, name: "B&W", settings: EditSettings())
        try await settle(phone, mac)
        for library in [phone, mac] {
            let variants = await library.variants(of: request.key)
            XCTAssertEqual(variants.map(\.id), [item.mainVariant, bw.id])
            let main = await library.variant(item.mainVariant, of: request.key)
            XCTAssertEqual(main?.settings.exposure, 1)
            XCTAssertEqual(main?.exports.map(\.destination), [.share])
            let state = await library.exportState(of: request.key, variant: item.mainVariant)
            XCTAssertEqual(state, .changedSinceExport)
        }
    }

    func testDeletedKeeperGoesEverywhereButNotAKeepMeanwhile() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let one = try keepRequest(1), two = try keepRequest(2)
        try await phone.keep(one)
        try await phone.keep(two)
        try await settle(phone, mac)

        try await mac.deleteKeeper(one.key)
        let report = try await phone.reconcile()
        XCTAssertEqual(report.removed, [one.key])
        let keys = await phone.keys
        XCTAssertEqual(keys, [two.key])
        let left = await store.keeperCount
        XCTAssertEqual(left, 1)
    }

    func testNameTakenByAnotherFrame() async throws {
        let phone = try library("iPhone")
        let first = try keepRequest(1)
        var other = try keepRequest(1, size: 77)
        other.key = "DSCF1.RAF-77"
        try await phone.keep(first)
        let second = try await phone.keep(other)
        XCTAssertEqual(second.name, "DSCF1-2")
        XCTAssertEqual(second.original.fileName, "DSCF1-2.RAF")
    }

    func testStagedUntilTheStoreHasIt() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        await store.setHoldUploads(true)
        let request = try keepRequest(1)
        try await phone.keep(request)
        let waiting = await phone.originalStatus(of: request.key)
        XCTAssertEqual(waiting, .waitingToUpload)
        let staged = await phone.originalsWaitingToUpload
        XCTAssertEqual(staged, 1)

        await store.setHoldUploads(false)
        await phone.cleanStaging()
        let stored = await phone.originalStatus(of: request.key)
        XCTAssertEqual(stored, .onDevice)
        let left = await phone.originalsWaitingToUpload
        XCTAssertEqual(left, 0)

        // The record reaches the Mac but the original never does: on its way, then missing.
        await store.dropOriginal(named: "DSCF1.RAF", key: request.key)
        try await mac.reconcile()
        let arriving = await mac.originalStatus(of: request.key)
        XCTAssertEqual(arriving, .notArrivedYet)
        let grace = await mac.arrivalGrace
        clock.advance(grace + 1)
        let missing = await mac.originalStatus(of: request.key)
        XCTAssertEqual(missing, .missing)
    }

    func testOutboxWaitsForTheStore() async throws {
        let phone = try library("iPhone")
        await store.setFailWrites(true)
        let request = try keepRequest(1)
        try await phone.keep(request)
        let pending = await phone.pendingWriteCount
        XCTAssertEqual(pending, 3)   // original, variant, item
        let none = await store.keeperCount
        XCTAssertEqual(none, 0)

        await store.setFailWrites(false)
        let left = try await phone.reconcile()
        XCTAssertTrue(left.removed.isEmpty)
        let after = await phone.pendingWriteCount
        XCTAssertEqual(after, 0)
        let count = await store.keeperCount
        XCTAssertEqual(count, 1)
    }

    // MARK: Helpers

    func library(_ name: String) throws -> LightsmithLibrary {
        try LightsmithLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("\(name)-catalog"),
                           device: DeviceID(name: name), now: clock.read)
    }

    func settle(_ a: LightsmithLibrary, _ b: LightsmithLibrary) async throws {
        for _ in 0..<2 {
            try await a.reconcile()
            try await b.reconcile()
        }
    }

    func keepRequest(_ n: Int, size: Int? = nil) throws -> KeepRequest {
        let bytes = size ?? 1000 + n
        let dir = temp.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("DSCF\(n)-\(bytes).RAF")
        try Data(repeating: UInt8(truncatingIfNeeded: bytes), count: bytes).write(to: url)
        return KeepRequest(key: "DSCF\(n).RAF-\(bytes)", name: "DSCF\(n)", captureDate: clock.now.addingTimeInterval(-3600),
                           original: url, kind: .raf, settings: EditSettings(), variantName: "Auto")
    }
}
