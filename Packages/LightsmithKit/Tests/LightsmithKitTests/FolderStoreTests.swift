@testable import LightsmithKit
import XCTest

/// The Local folder store when files can't be copied, read or written, and its claims.
extension LightsmithLibraryTests {
    func testOriginalCopyKeptWhenMovingItFails() async throws {
        let phone = try device("iPhone")
        let request = try keepRequest(1)
        try await phone.library.keep(request)
        try await phone.library.reconcile()
        // Only a provider's copy of the original is there, and copying it into place fails.
        let day = phone.root.appendingPathComponent(LibraryFolder.dayFolder(for: request.captureDate!))
        try FileManager.default.moveItem(at: day.appendingPathComponent("DSCF1.RAF"), to: day.appendingPathComponent("DSCF1 (1).RAF"))
        phone.fs.failWritesTo = { $0.lastPathComponent == "DSCF1.RAF" }
        try await phone.library.reconcile()
        XCTAssertTrue(FileManager.default.fileExists(atPath: day.appendingPathComponent("DSCF1 (1).RAF").path))

        phone.fs.failWritesTo = nil
        try await phone.library.reconcile()
        XCTAssertTrue(FileManager.default.fileExists(atPath: day.appendingPathComponent("DSCF1.RAF").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: day.appendingPathComponent("DSCF1 (1).RAF").path))
    }

    func testUnreadableFolderIsNotTakenAsDeleted() async throws {
        let phone = try device("iPhone")
        let one = try keepRequest(1), two = try keepRequest(2)
        try await phone.library.keep(one)
        try await phone.library.keep(two)
        try await phone.library.reconcile()

        // DSCF1's item changes, and can't be read this time.
        let folder = phone.root.appendingPathComponent(LibraryFolder.dayFolder(for: one.captureDate!))
            .appendingPathComponent("DSCF1.keepers")
        let itemURL = folder.appendingPathComponent(LibraryFolder.itemFileName)
        try FileManager.default.setAttributes([.modificationDate: clock.now.addingTimeInterval(60)], ofItemAtPath: itemURL.path)
        phone.fs.failReadsOf = { $0.deletingLastPathComponent().lastPathComponent == "DSCF1.keepers" }
        let report = try await phone.library.reconcile()
        XCTAssertTrue(report.removed.isEmpty, "\(report.removed)")
        let keys = await phone.library.keys
        XCTAssertEqual(keys, [one.key, two.key])

        phone.fs.failReadsOf = nil
        let after = try await phone.library.reconcile()
        XCTAssertTrue(after.removed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: itemURL.path))
    }

    func testCopyOfItemAloneIsMerged() async throws {
        let phone = try device("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        try await phone.library.reconcile()

        // A provider leaves "item (1).json" with a newer item beside the canonical one.
        var newer = item
        newer.moment = "Beach"
        newer.modified = Stamp(date: clock.now.addingTimeInterval(30), device: DeviceID(name: "MacBook"))
        let folder = phone.root.appendingPathComponent(LibraryFolder.dayFolder(for: request.captureDate!))
            .appendingPathComponent("DSCF1.keepers")
        try LibraryCoding.encoder().encode(newer).write(to: folder.appendingPathComponent("item (1).json"))
        let report = try await phone.library.reconcile()
        XCTAssertEqual(report.conflictsResolved, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("item (1).json").path))
        let merged = await phone.library.item(request.key)
        XCTAssertEqual(merged?.moment, "Beach")
    }

    func testMergingTwoFoldersKeepsTheLoserWhenAWriteFails() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        var elsewhere = request
        elsewhere.captureDate = request.captureDate!.addingTimeInterval(2 * 86_400)
        let a = try await phone.library.keep(request)
        clock.advance(5)
        let b = try await mac.library.keep(elsewhere)
        try provider.sync()

        // The phone merges the Mac's folder into its own, but can't write the Mac's variant.
        let blocked = LibraryFolder.variantFileName(b.mainVariant)
        phone.fs.failWritesTo = { $0.lastPathComponent == blocked }
        try await phone.library.reconcile()
        XCTAssertEqual(phone.files().filter { $0.hasSuffix("item.json") }.count, 2, "\(phone.files())")

        phone.fs.failWritesTo = nil
        try await phone.library.reconcile()
        XCTAssertEqual(phone.files().filter { $0.hasSuffix("item.json") }.count, 1, "\(phone.files())")
        let variants = await phone.library.variants(of: request.key)
        XCTAssertEqual(Set(variants.map(\.id)), [a.mainVariant, b.mainVariant])
    }

    func testClaimFindsTheKeyFiledUnderAnotherDay() async throws {
        let phone = try device("iPhone")
        let request = try keepRequest(1)
        try await phone.library.keep(request)
        let store = phone.library.store
        let later = request.captureDate!.addingTimeInterval(3 * 86_400)
        let claim = try await store.claim(key: request.key, name: request.name, date: later, fileExtension: "RAF")
        guard case .existing(let stored) = claim else { return XCTFail("claimed afresh: \(claim)") }
        XCTAssertEqual(stored.item.key, request.key)
    }

    func testClaimSurvivesChangesBeforeTheKeeperIsWritten() async throws {
        let phone = try device("iPhone")
        let store = phone.library.store
        let claim = try await store.claim(key: "DSCF9.RAF-9", name: "DSCF9", date: clock.now, fileExtension: "RAF")
        guard case .new(let name) = claim else { return XCTFail("\(claim)") }
        let changes = try await store.changes()
        XCTAssertTrue(changes.removed.isEmpty, "\(changes.removed)")
        let again = try await store.claim(key: "DSCF9.RAF-9", name: "DSCF9", date: clock.now, fileExtension: "RAF")
        guard case .new(let same) = again else { return XCTFail("\(again)") }
        XCTAssertEqual(same, name)
    }

    func testWritingAVariantOfADeletedKeeperBringsItBack() async throws {
        let phone = try device("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        let store = phone.library.store
        let data = try await store.read(.variant(item.mainVariant), of: item)!
        try await store.remove(item)
        try await store.write(data, as: .variant(item.mainVariant), of: item)
        let back = try await store.read(.item, of: item)
        XCTAssertNotNil(back)
        let changes = try await store.changes()
        XCTAssertFalse(changes.removed.contains(request.key))
    }
}
