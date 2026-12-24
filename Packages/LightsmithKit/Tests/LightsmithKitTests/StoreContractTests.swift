@testable import LightsmithKit
import XCTest

/// The `LibraryStore` contract, checked the same way on every store: in memory, a Local
/// folder, and Google Drive (on `FakeDrive`). Each check plays two devices on one store; a
/// "relaunch" makes a device's store again from what it saved.
final class StoreContractTests: XCTestCase {
    var temp: URL!

    /// One kind of store: `device(name)` makes that device's store (again, for a relaunch).
    struct Rig {
        var name: String
        var device: (String) throws -> LibraryStore
    }

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("StoreContractTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func rigs() throws -> [Rig] {
        let base = temp.appendingPathComponent(UUID().uuidString)
        let memory = MemoryStore()
        let root = base.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let drive = FakeDrive()
        return [
            Rig(name: "memory") { _ in memory.device() },
            Rig(name: "folder") { name in
                FolderStore(folder: LibraryFolder(root: root), stateDirectory: base.appendingPathComponent("\(name)-folder-state"))
            },
            Rig(name: "drive") { name in
                let client = DriveClient(transport: drive, tokens: FakeTokens(),
                                         retry: DriveRetryPolicy(maxAttempts: 2, baseDelay: 0.001, sleep: { _ in }))
                return DriveStore(client: client, stateDirectory: base.appendingPathComponent("\(name)-drive-state"),
                                  cacheDirectory: base.appendingPathComponent("\(name)-drive-cache"))
            },
        ]
    }

    // MARK: The contract

    func testWritingAfterARemoveBringsThePhotoBack() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone"), mac = try rig.device("MacBook")
            let (item, variant) = try await keep(1, on: phone)
            _ = try await mac.changes()
            try await phone.remove(item)
            try await phone.write(variant, as: .variant(item.mainVariant), of: item)

            let back = try await phone.read(.item, of: item)
            XCTAssertNotNil(back, rig.name)
            let seen = try await mac.changes()
            XCTAssertFalse(seen.removed.contains(item.key) && !seen.changed.contains { $0.item.key == item.key },
                           "\(rig.name): reported removed")
            let read = try await mac.read(.variant(item.mainVariant), of: item)
            XCTAssertEqual(read, variant, rig.name)
        }
    }

    func testClaimingAKeyTheStoreHasAdoptsIt() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone"), mac = try rig.device("MacBook")
            let (item, _) = try await keep(1, on: phone)
            _ = try await mac.changes()
            // Claimed on the Mac under another day (another time zone).
            let claim = try await mac.claim(key: item.key, name: item.name, date: Self.date.addingTimeInterval(2 * 86_400),
                                            fileExtension: "RAF")
            guard case .existing(let stored) = claim else {
                XCTFail("\(rig.name): claimed afresh")
                continue
            }
            XCTAssertEqual(stored.item.key, item.key, rig.name)
            XCTAssertEqual(stored.variants.keys.sorted(), [item.mainVariant], rig.name)

            // A claim not yet written gives the same name again.
            let first = try await mac.claim(key: "DSCF9.RAF-9", name: "DSCF9", date: Self.date, fileExtension: "RAF")
            _ = try await mac.changes()
            let second = try await mac.claim(key: "DSCF9.RAF-9", name: "DSCF9", date: Self.date, fileExtension: "RAF")
            guard case .new(let a) = first, case .new(let b) = second else {
                XCTFail("\(rig.name): \(first) \(second)")
                continue
            }
            XCTAssertEqual(a, b, rig.name)
        }
    }

    func testAnOriginalIsNeverReplaced() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone")
            let (item, _) = try await keep(1, on: phone)
            try await settleUploads(phone)
            let other = try file("other", size: 2 * Self.originalSize)
            try await phone.putOriginal(other, named: item.original.fileName, of: item)
            try await settleUploads(phone)
            let state = await phone.originalState(named: item.original.fileName, of: item)
            XCTAssertEqual(state.size, Int64(Self.originalSize), rig.name)
        }
    }

    func testChangesComeAgainAfterARelaunchWithoutSavingState() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone")
            let (item, _) = try await keep(1, on: phone)
            let mac = try rig.device("MacBook")
            let first = try await mac.changes()
            XCTAssertEqual(first.changed.map(\.item.key), [item.key], rig.name)

            let relaunched = try rig.device("MacBook")
            let again = try await relaunched.changes()
            XCTAssertEqual(again.changed.map(\.item.key), [item.key], "\(rig.name): not saved, so it comes again")
        }
    }

    func testRemoveIsReportedToTheOtherDeviceOnly() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone"), mac = try rig.device("MacBook")
            let (item, _) = try await keep(1, on: phone)
            _ = try await phone.changes()
            _ = try await mac.changes()
            try await phone.remove(item)

            let own = try await phone.changes()
            XCTAssertFalse(own.changed.contains { $0.item.key == item.key }, rig.name)
            let other = try await mac.changes()
            XCTAssertEqual(other.removed, [item.key], rig.name)
            let gone = try await mac.read(.item, of: item)
            XCTAssertNil(gone, rig.name)
        }
    }

    func testOriginalURLIsNilWhenTheOriginalIsMissing() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone")
            let (item, _) = try await keep(1, on: phone, withOriginal: false)
            let url = await phone.originalURL(named: item.original.fileName, of: item)
            XCTAssertNil(url, rig.name)
            let state = await phone.originalState(named: item.original.fileName, of: item)
            XCTAssertFalse(state.exists, rig.name)
        }
    }

    func testVariantPreviewsAreReadBackOnlyForTheirVersion() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone"), mac = try rig.device("MacBook")
            let (item, _) = try await keep(1, on: phone)
            try await phone.putVariantPreview(Data("v1".utf8), variant: item.mainVariant, version: "a", of: item)
            try await settleUploads(phone)
            // The feed says which variants have a preview, and for which recipe.
            let changes = try await mac.changes()
            XCTAssertEqual(changes.changed.first { $0.item.key == item.key }?.variantPreviews, [item.mainVariant: "a"], rig.name)
            let first = try await mac.readVariantPreview(variant: item.mainVariant, version: "a", of: item)
            XCTAssertEqual(first, Data("v1".utf8), rig.name)
            try await phone.putVariantPreview(Data("v2".utf8), variant: item.mainVariant, version: "b", of: item)
            _ = try await mac.changes()
            let stale = try await mac.readVariantPreview(variant: item.mainVariant, version: "a", of: item)
            XCTAssertNil(stale, "\(rig.name): an older recipe's preview")
            let second = try await mac.readVariantPreview(variant: item.mainVariant, version: "b", of: item)
            XCTAssertEqual(second, Data("v2".utf8), rig.name)
            // Not mistaken for the photo's shared preview.
            let shared = try await mac.readPreview(of: item)
            XCTAssertNil(shared, rig.name)
        }
    }

    /// The shared preview's small copy: its own tag in the feed, read back apart from the
    /// shared preview, and gone with the photo.
    func testSmallPreviewsTravelBesideTheSharedOnes() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone"), mac = try rig.device("MacBook")
            let (item, _) = try await keep(1, on: phone)
            try await phone.putPreview(Data("full".utf8), of: item)
            try await settleUploads(phone)
            let before = try await mac.changes()
            XCTAssertNil(before.changed.first { $0.item.key == item.key }?.smallPreviewTag, "\(rig.name): none yet")
            let none = try await mac.readSmallPreview(of: item)
            XCTAssertNil(none, rig.name)

            try await phone.putSmallPreview(Data("small".utf8), of: item)
            try await phone.putPreview(Data("full 2".utf8), of: item)
            let changes = try await mac.changes()
            let first = changes.changed.first { $0.item.key == item.key }?.smallPreviewTag
            XCTAssertNotNil(first, rig.name)
            let small = try await mac.readSmallPreview(of: item)
            XCTAssertEqual(small, Data("small".utf8), rig.name)
            let full = try await mac.readPreview(of: item)
            XCTAssertEqual(full, Data("full 2".utf8), "\(rig.name): not mistaken for the shared one")

            try await phone.putSmallPreview(Data("small 2".utf8), of: item)
            let again = try await mac.changes()
            let second = again.changed.first { $0.item.key == item.key }?.smallPreviewTag
            XCTAssertNotNil(second, rig.name)
            XCTAssertNotEqual(first, second, "\(rig.name): a new tag")
            let newer = try await mac.readSmallPreview(of: item)
            XCTAssertEqual(newer, Data("small 2".utf8), rig.name)

            try await phone.remove(item)
            _ = try await mac.changes()
            let gone = try await mac.readSmallPreview(of: item)
            XCTAssertNil(gone, "\(rig.name): gone with the photo")
        }
    }

    /// Measurement files (docs/MASKS-PLAN.md M2): written once by name, read on another device
    /// by name, never mistaken for a preview, and gone with the photo.
    func testMeasurementFilesAreWrittenOnceAndReadByName() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone"), mac = try rig.device("MacBook")
            let (item, _) = try await keep(1, on: phone)
            try await phone.putMeasurementFile(Data("record".utf8), named: "aaa.json", of: item)
            try await phone.putMeasurementFile(Data("mask".utf8), named: "bbb.png", of: item)
            try await mac.putMeasurementFile(Data("again".utf8), named: "bbb.png", of: item)
            _ = try await mac.changes()
            let record = try await mac.readMeasurementFile(named: "aaa.json", of: item)
            XCTAssertEqual(record, Data("record".utf8), rig.name)
            let mask = try await mac.readMeasurementFile(named: "bbb.png", of: item)
            XCTAssertEqual(mask, Data("mask".utf8), "\(rig.name): written once")
            let missing = try await mac.readMeasurementFile(named: "ccc.png", of: item)
            XCTAssertNil(missing, rig.name)
            let shared = try await mac.readPreview(of: item)
            XCTAssertNil(shared, rig.name)
            try await phone.remove(item)
            let gone = try await mac.readMeasurementFile(named: "aaa.json", of: item)
            XCTAssertNil(gone, "\(rig.name): removed with the photo")
        }
    }

    /// Library-wide records (presets): read back, reported to the other device, replaced in
    /// place, and reported again after a relaunch that didn't save state.
    func testSharedRecordsReachTheOtherDevice() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone"), mac = try rig.device("MacBook")
            let record = SharedRecord.preset(UUID())
            let missing = try await mac.readShared(record)
            XCTAssertNil(missing, rig.name)
            _ = try await mac.changes()
            try await phone.writeShared(Data("one".utf8), as: record)
            let first = try await mac.changes()
            XCTAssertEqual(first.shared, [record: Data("one".utf8)], rig.name)
            XCTAssertTrue(first.changed.isEmpty, "\(rig.name): not a photo")

            try await phone.writeShared(Data("two".utf8), as: record)
            let second = try await mac.changes()
            XCTAssertEqual(second.shared, [record: Data("two".utf8)], rig.name)
            let read = try await mac.readShared(record)
            XCTAssertEqual(read, Data("two".utf8), rig.name)
            let quiet = try await mac.changes()
            XCTAssertNil(quiet.shared[record], "\(rig.name): nothing new")

            // Written on the Mac over the phone's: one record, the Mac's bytes.
            try await mac.writeShared(Data("three".utf8), as: record)
            let back = try await phone.changes()
            XCTAssertEqual(back.shared[record], Data("three".utf8), rig.name)
            let again = try await phone.readShared(record)
            XCTAssertEqual(again, Data("three".utf8), rig.name)

            let relaunched = try rig.device("iPad")
            let all = try await relaunched.changes()
            XCTAssertEqual(all.shared, [record: Data("three".utf8)], "\(rig.name): a new device gets every record")
        }
    }

    func testForgettingReadsBringsEveryRecordAgain() async throws {
        for rig in try rigs() {
            let phone = try rig.device("iPhone"), mac = try rig.device("MacBook")
            let (item, _) = try await keep(1, on: phone)
            let record = SharedRecord.preset(UUID())
            try await phone.writeShared(Data("one".utf8), as: record)
            _ = try await mac.changes()
            try await mac.saveState()
            let quiet = try await mac.changes()
            XCTAssertTrue(quiet.changed.isEmpty && quiet.shared.isEmpty, "\(rig.name): nothing new")

            // The catalog was lost: the store reports everything again.
            try await mac.forgetReads()
            let again = try await mac.changes()
            XCTAssertEqual(again.changed.map(\.item.key), [item.key], rig.name)
            XCTAssertEqual(again.shared, [record: Data("one".utf8)], rig.name)
        }
    }

    // MARK: Helpers

    static let date = Date(timeIntervalSince1970: 1_796_292_000)
    static let originalSize = 1200

    /// Keeps DSCF<n> as the library would: claim, original, variant, item.
    func keep(_ n: Int, on store: LibraryStore, withOriginal: Bool = true) async throws -> (LibraryPhotoItem, Data) {
        let key = "DSCF\(n).RAF-\(Self.originalSize)"
        guard case .new(let name) = try await store.claim(key: key, name: "DSCF\(n)", date: Self.date, fileExtension: "RAF") else {
            throw LibraryError.unknownItem(key)
        }
        let stamp = Stamp(date: Self.date, device: DeviceID(name: "iPhone"))
        let variant = Variant(name: "Auto", settings: EditSettings(), modified: stamp)
        let item = LibraryPhotoItem(key: key, name: name, captureDate: Self.date, moment: nil,
                              original: Original(fileName: "\(name).RAF", kind: .raf, size: Int64(Self.originalSize)),
                              mainVariant: variant.id, modified: stamp)
        if withOriginal {
            try await store.putOriginal(try file(name, size: Self.originalSize), named: item.original.fileName, of: item)
        }
        let variantData = try LibraryCoding.encoder().encode(variant)
        try await store.write(variantData, as: .variant(variant.id), of: item)
        try await store.write(try LibraryCoding.encoder().encode(item), as: .item, of: item)
        try await settleUploads(store)
        return (item, variantData)
    }

    func settleUploads(_ store: LibraryStore) async throws {
        if let drive = store as? DriveStore {
            await drive.waitForUploads()
            _ = try await drive.changes()
        }
    }

    func file(_ name: String, size: Int) throws -> URL {
        let dir = temp.appendingPathComponent("sources-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).RAF")
        try Data(repeating: 7, count: size).write(to: url)
        return url
    }
}
