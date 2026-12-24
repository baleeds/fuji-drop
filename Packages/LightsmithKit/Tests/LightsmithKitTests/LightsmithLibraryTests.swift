@testable import LightsmithKit
import XCTest

/// The library engine against real folders on disk: one library per simulated device, each
/// with its own catalog and its own copy of the library folder, and `FakeProvider` syncing
/// the two copies the way Google Drive or Dropbox does (including their conflict copies).
final class LightsmithLibraryTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("LightsmithLibraryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: Keeping

    func testKeepWritesTheLayoutAndIsIdempotent() async throws {
        let phone = try device("iPhone")
        let request = try keepRequest(1234)
        let item = try await phone.library.keep(request)
        let day = LibraryFolder.dayFolder(for: request.captureDate!)

        XCTAssertEqual(item.name, "DSCF1234")
        XCTAssertEqual(item.original, Original(fileName: "DSCF1234.RAF", kind: .raf, size: 2234))
        XCTAssertEqual(phone.files(), [
            "\(day)/DSCF1234.RAF",
            "\(day)/DSCF1234.keepers/item.json",
            "\(day)/DSCF1234.keepers/\(LibraryFolder.variantFileName(item.mainVariant))",
        ])
        let pending = await phone.library.pendingWriteCount
        XCTAssertEqual(pending, 0)
        // A plain local folder needs no staging copy.
        let waiting = await phone.library.originalsWaitingToUpload
        XCTAssertEqual(waiting, 0)
        let status = await phone.library.originalStatus(of: request.key)
        XCTAssertEqual(status, .onDevice)

        // Again: the same item, nothing new written.
        let before = try phone.snapshot()
        let again = try await phone.library.keep(request)
        XCTAssertEqual(again, item)
        XCTAssertEqual(try phone.snapshot(), before)
        let variants = await phone.library.variants(of: request.key)
        XCTAssertEqual(variants.count, 1)

        // A fresh catalog (a new device on the same folder) adopts the item.json it finds.
        let fresh = try LightsmithLibrary(folder: LibraryFolder(root: phone.root, fileSystem: phone.fs),
                                       catalogDirectory: temp.appendingPathComponent("fresh"),
                                       device: DeviceID(name: "iPad"), now: clock.read)
        let adopted = try await fresh.keep(request)
        XCTAssertEqual(adopted, item)
        XCTAssertEqual(try phone.snapshot(), before)
        let report = try await fresh.reconcile()
        XCTAssertTrue(report.added.isEmpty && report.updated.isEmpty, "\(report)")

        // A different frame with the same name on the same day gets its own name.
        var other = try keepRequest(1234, size: 999)
        other.key = "DSCF1234.RAF-999"
        let second = try await phone.library.keep(other)
        XCTAssertEqual(second.name, "DSCF1234-2")
        XCTAssertEqual(second.original.fileName, "DSCF1234-2.RAF")
    }

    func testKeepWithAKeptRAFAndPreview() async throws {
        let phone = try device("iPhone")
        var request = try keepRequest(2729, ext: "DNG")
        request.kind = .merged
        request.name = "DSCF2729-merged"
        request.keptRAF = try original("DSCF2729", ext: "RAF", size: 50)
        request.preview = Data([1, 2, 3])
        let item = try await phone.library.keep(request)
        let day = LibraryFolder.dayFolder(for: request.captureDate!)
        XCTAssertEqual(item.original.keptRAF, "DSCF2729-merged.RAF")
        XCTAssertEqual(Set(phone.files()), [
            "\(day)/DSCF2729-merged.DNG", "\(day)/DSCF2729-merged.RAF",
            "\(day)/DSCF2729-merged.keepers/item.json", "\(day)/DSCF2729-merged.keepers/preview.heic",
            "\(day)/DSCF2729-merged.keepers/\(LibraryFolder.variantFileName(item.mainVariant))",
        ])
    }

    // MARK: Two devices

    func testTwoDevicesEditingDifferentVariantsBothSurvive() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        try provider.sync()
        try await mac.library.reconcile()
        let shared = await mac.library.item(request.key)
        XCTAssertEqual(shared, item)

        clock.advance(10)
        var brighter = EditSettings()
        brighter.exposure = 0.5
        try await phone.library.updateVariant(item.mainVariant, of: request.key, settings: brighter)
        clock.advance(10)
        var darker = EditSettings()
        darker.exposure = -0.5
        let bw = try await mac.library.createVariant(of: request.key, name: "B&W", settings: darker)

        try await settle(phone, mac, provider)
        for library in [phone.library, mac.library] {
            let variants = await library.variants(of: request.key)
            XCTAssertEqual(variants.map(\.id), [item.mainVariant, bw.id])
            XCTAssertEqual(variants.map(\.settings.exposure), [0.5, -0.5])
        }
        XCTAssertEqual(phone.files(), mac.files())
        XCTAssertTrue(phone.files().allSatisfy { LibraryFolder.originalName(ofCopy: ($0 as NSString).lastPathComponent) == nil })
    }

    func testSameVariantEditedOnBothNewestWins() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        try provider.sync()
        try await mac.library.reconcile()

        // The phone's edit is older but lands on the canonical name; the Mac's newer one
        // becomes the provider's "(1)" copy, and must still win.
        clock.advance(10)
        var older = EditSettings()
        older.exposure = 0.2
        try await phone.library.updateVariant(item.mainVariant, of: request.key, settings: older)
        clock.advance(10)
        var newer = EditSettings()
        newer.exposure = 0.9
        try await mac.library.updateVariant(item.mainVariant, of: request.key, name: "Mine", settings: newer)
        try provider.sync()
        let copies = phone.files().filter { $0.hasSuffix(" (1).json") }
        XCTAssertEqual(copies.count, 1, "\(phone.files())")

        let report = try await phone.library.reconcile()
        XCTAssertEqual(report.conflictsResolved, 1)
        XCTAssertEqual(report.changedVariants, [VariantRef(key: request.key, id: item.mainVariant)])
        try await settle(phone, mac, provider)
        for library in [phone.library, mac.library] {
            let variant = await library.variant(item.mainVariant, of: request.key)
            XCTAssertEqual(variant?.settings.exposure, 0.9)
            XCTAssertEqual(variant?.name, "Mine")
            XCTAssertEqual(variant?.modified.device, mac.id)
        }
        XCTAssertFalse(phone.files().contains { $0.contains(" (1)") })
        XCTAssertEqual(try phone.snapshot(), try mac.snapshot())
    }

    func testDeletedVariantTombstonePropagates() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        clock.advance(1)
        let second = try await phone.library.createVariant(of: request.key, name: "Edit 2", settings: EditSettings())
        try await settle(phone, mac, provider)
        let both = await mac.library.variants(of: request.key)
        XCTAssertEqual(both.count, 2)

        // The last variant can't go.
        clock.advance(1)
        try await mac.library.deleteVariant(item.mainVariant, of: request.key)
        do {
            try await mac.library.deleteVariant(second.id, of: request.key)
            XCTFail("deleted the last variant")
        } catch {
            XCTAssertEqual(error as? LibraryError, .lastVariant)
        }
        // Deleting the main made the other one main.
        let main = await mac.library.item(request.key)?.mainVariant
        XCTAssertEqual(main, second.id)

        try await settle(phone, mac, provider)
        for library in [phone.library, mac.library] {
            let live = await library.variants(of: request.key)
            XCTAssertEqual(live.map(\.id), [second.id])
            let all = await library.variants(of: request.key, includingDeleted: true)
            XCTAssertEqual(all.count, 2)
            let mainNow = await library.mainVariant(of: request.key)?.id
            XCTAssertEqual(mainNow, second.id)
        }
        // The tombstone stays in the folder so a sync can't bring the variant back.
        let tombstone = LibraryFolder.variantFileName(item.mainVariant)
        XCTAssertTrue(phone.files().contains { $0.hasSuffix(tombstone) })
    }

    func testSameFrameKeptOnBothDevicesBeforeSync() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let a = try await phone.library.keep(request)
        clock.advance(5)
        let b = try await mac.library.keep(request)
        XCTAssertNotEqual(a.mainVariant, b.mainVariant)
        try provider.sync()
        let day = LibraryFolder.dayFolder(for: request.captureDate!)
        XCTAssertTrue(phone.files().contains("\(day)/DSCF1 (1).RAF"), "\(phone.files())")
        XCTAssertTrue(phone.files().contains("\(day)/DSCF1.keepers/item (1).json"), "\(phone.files())")

        let report = try await phone.library.reconcile()
        XCTAssertEqual(report.duplicateOriginalsRemoved, 1)
        try await settle(phone, mac, provider)
        for device in [phone, mac] {
            let variants = await device.library.variants(of: request.key)
            XCTAssertEqual(Set(variants.map(\.id)), [a.mainVariant, b.mainVariant])
            let item = await device.library.item(request.key)
            XCTAssertEqual(item?.modified.device, mac.id)   // the newer keep
            XCTAssertEqual(device.files().filter { $0.hasSuffix(".RAF") }, ["\(day)/DSCF1.RAF"])
            XCTAssertFalse(device.files().contains { $0.contains(" (1)") })
            let count = await device.library.count
            XCTAssertEqual(count, 1)
        }
    }

    func testSameFrameUnderTwoDayFoldersBecomesOne() async throws {
        // Two devices in different time zones file one frame under different days.
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        var elsewhere = request
        elsewhere.captureDate = request.captureDate!.addingTimeInterval(2 * 86_400)
        let a = try await phone.library.keep(request)
        clock.advance(5)
        let b = try await mac.library.keep(elsewhere)
        try provider.sync()
        try await settle(phone, mac, provider)
        for device in [phone, mac] {
            let libraryPhotos = device.files().filter { $0.hasSuffix("item.json") }
            XCTAssertEqual(libraryPhotos.count, 1, "\(device.files())")
            XCTAssertEqual(device.files().filter { $0.hasSuffix(".RAF") }.count, 1, "\(device.files())")
            let variants = await device.library.variants(of: request.key)
            XCTAssertEqual(Set(variants.map(\.id)), [a.mainVariant, b.mainVariant])
            let status = await device.library.originalStatus(of: request.key)
            XCTAssertEqual(status, .onDevice)
        }
    }

    /// Measured on the device whose day folder loses the merge: the measurement files move to
    /// the folder kept, so every device still reads the saved masks.
    func testMergingTwoDayFoldersKeepsMeasurementFiles() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        var elsewhere = request
        elsewhere.captureDate = request.captureDate!.addingTimeInterval(2 * 86_400)
        _ = try await phone.library.keep(request)
        clock.advance(5)
        _ = try await mac.library.keep(elsewhere)
        let source = try ZoomedRenderTests.fixture()
        let masks = PhotoMeasurementsTests.masks(source)
        let saved = await mac.library.saveMeasured(masks, source: source, of: request.key)
        for _ in 0..<500 where await mac.library.flushOutbox() > 0 { try await Task.sleep(for: .milliseconds(10)) }
        try provider.sync()
        try await settle(phone, mac, provider)
        XCTAssertEqual(phone.files().filter { $0.hasSuffix("item.json") }.count, 1, "\(phone.files())")
        let fresh = try LightsmithLibrary(folder: LibraryFolder(root: phone.root, fileSystem: phone.fs),
                                       catalogDirectory: temp.appendingPathComponent("fresh"),
                                       device: DeviceID(name: "iPad"), now: clock.read)
        try await fresh.reconcile()
        for library in [phone.library, mac.library, fresh] {
            let read = await library.savedMasks(of: request.key)
            XCTAssertEqual(try XCTUnwrap(read?.masks.snapshot(of: source)), try XCTUnwrap(saved.snapshot(of: source)))
        }
    }

    func testExportOnOneDeviceSurvivesAnEditOnTheOther() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        try await settle(phone, mac, provider)

        clock.advance(10)
        try await mac.library.recordExport(of: request.key, variant: item.mainVariant,
                                           destination: .photos(localIdentifier: "A/L0/001"), preset: .standard)
        let exported = await mac.library.exportState(of: request.key, variant: item.mainVariant)
        XCTAssertEqual(exported, .exported)
        clock.advance(10)
        var edit = EditSettings()
        edit.exposure = 1
        try await phone.library.updateVariant(item.mainVariant, of: request.key, settings: edit)

        try await settle(phone, mac, provider)
        for library in [phone.library, mac.library] {
            let variant = await library.variant(item.mainVariant, of: request.key)
            XCTAssertEqual(variant?.settings.exposure, 1)
            XCTAssertEqual(variant?.exports.map(\.destination), [.photos(localIdentifier: "A/L0/001")])
            let state = await library.exportState(of: request.key, variant: item.mainVariant)
            XCTAssertEqual(state, .changedSinceExport)
        }
    }

    func testDeletedPhotoGoesEverywhere() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        try await phone.library.keep(request)
        try await settle(phone, mac, provider)
        try await mac.library.deletePhoto(request.key)
        XCTAssertTrue(mac.files().isEmpty, "\(mac.files())")
        try provider.sync()
        let report = try await phone.library.reconcile()
        XCTAssertEqual(report.removed, [request.key])
        let count = await phone.library.count
        XCTAssertEqual(count, 0)
        XCTAssertTrue(phone.files().isEmpty, "\(phone.files())")
    }

    // MARK: Conflicts

    func testConflictCopiesAreMergedAndRemoved() async throws {
        let phone = try device("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        let folder = phone.root.appendingPathComponent("\(LibraryFolder.dayFolder(for: request.captureDate!))/DSCF1.keepers")
        let variantURL = folder.appendingPathComponent(LibraryFolder.variantFileName(item.mainVariant))

        // A Dropbox-style copy holding a newer edit from another device, and an older item copy.
        let other = DeviceID(name: "MacBook")
        var variant = try LibraryCoding.decoder().decode(Variant.self, from: Data(contentsOf: variantURL))
        variant.settings.exposure = 0.75
        variant.modified = Stamp(date: clock.now.addingTimeInterval(60), device: other)
        let copyName = variantURL.deletingPathExtension().lastPathComponent + " (MacBook's conflicted copy 2026-12-03).json"
        try LibraryCoding.encoder().encode(variant).write(to: folder.appendingPathComponent(copyName))
        var staleItem = item
        staleItem.name = "Old name"
        staleItem.modified = Stamp(date: clock.now.addingTimeInterval(-60), device: other)
        try LibraryCoding.encoder().encode(staleItem).write(to: folder.appendingPathComponent("item (1).json"))

        let report = try await phone.library.reconcile()
        XCTAssertEqual(report.conflictsResolved, 2)
        let merged = await phone.library.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(merged?.settings.exposure, 0.75)
        let kept = await phone.library.item(request.key)
        XCTAssertEqual(kept?.name, "DSCF1")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names, ["item.json", LibraryFolder.variantFileName(item.mainVariant)])
        let onDisk = try LibraryCoding.decoder().decode(Variant.self, from: Data(contentsOf: variantURL))
        XCTAssertEqual(onDisk.settings.exposure, 0.75)
    }

    func testFileVersionConflictsAreResolved() async throws {
        // iCloud keeps the loser as an NSFileVersion instead of a copy.
        let phone = try device("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        let path = "\(LibraryFolder.dayFolder(for: request.captureDate!))/DSCF1.keepers/\(LibraryFolder.variantFileName(item.mainVariant))"
        let current = await phone.library.variant(item.mainVariant, of: request.key)
        var variant = try XCTUnwrap(current)
        variant.settings.exposure = -1
        variant.modified = Stamp(date: clock.now.addingTimeInterval(30), device: DeviceID(name: "MacBook"))
        phone.fs.addVersion(try LibraryCoding.encoder().encode(variant), for: phone.root.appendingPathComponent(path))
        // iCloud touches the file when it has a conflict.
        try FileManager.default.setAttributes([.modificationDate: clock.now.addingTimeInterval(40)],
                                              ofItemAtPath: phone.root.appendingPathComponent(path).path)

        let report = try await phone.library.reconcile()
        XCTAssertEqual(report.conflictsResolved, 1)
        let merged = await phone.library.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(merged?.settings.exposure, -1)
        XCTAssertTrue(phone.fs.conflictVersions(of: phone.root.appendingPathComponent(path)).isEmpty)
    }

    func testNewerRecipeIsReadOnlyAndNeverRewritten() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        try await settle(phone, mac, provider)

        // A newer Lightsmith on the Mac rewrites the recipe with a version this app doesn't know.
        let path = "\(LibraryFolder.dayFolder(for: request.captureDate!))/DSCF1.keepers/\(LibraryFolder.variantFileName(item.mainVariant))"
        let url = mac.root.appendingPathComponent(path)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var settings = try XCTUnwrap(json["settings"] as? [String: Any])
        settings["version"] = EditSettings.currentVersion + 1
        settings["exposure"] = 0.6
        settings["futureSlider"] = 0.5
        json["settings"] = settings
        json["modified"] = ["date": "2026-12-03T11:00:00.000Z", "device": ["id": mac.id.id.uuidString, "name": "MacBook"]]
        let future = try JSONSerialization.data(withJSONObject: json)
        try future.write(to: url)
        try provider.sync()
        try await phone.library.reconcile()

        let read = await phone.library.variant(item.mainVariant, of: request.key)
        let variant = try XCTUnwrap(read)
        XCTAssertTrue(variant.isReadOnly)
        XCTAssertEqual(variant.settings.exposure, 0.6)
        await assertThrows(.readOnly) { try await phone.library.updateVariant(item.mainVariant, of: request.key, settings: EditSettings()) }
        await assertThrows(.readOnly) {
            try await phone.library.recordExport(of: request.key, variant: item.mainVariant, destination: .share, preset: .standard)
        }
        // An older conflicting copy beside it goes, and the newer recipe stays byte for byte.
        let copy = phone.root.appendingPathComponent(path.replacingOccurrences(of: ".json", with: " (1).json"))
        var stale = Variant(id: item.mainVariant, name: "Auto", settings: EditSettings(),
                            modified: Stamp(date: clock.now.addingTimeInterval(-100), device: phone.id))
        stale.settings.exposure = 0.1
        try LibraryCoding.encoder().encode(stale).write(to: copy)
        try await phone.library.reconcile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try Data(contentsOf: phone.root.appendingPathComponent(path)), future)
        // The catalog keeps the bytes too, so a reopened library still knows it's read-only.
        try await phone.library.save()
        let reopened = try LightsmithLibrary(folder: LibraryFolder(root: phone.root, fileSystem: phone.fs),
                                          catalogDirectory: phone.catalog, device: phone.id, now: clock.read)
        let again = await reopened.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(again?.isReadOnly, true)
    }

    // MARK: Originals

    func testRecordArrivesBeforeOriginal() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        try await phone.library.keep(request)
        // Only the small files have synced.
        try provider.sync { !$0.hasSuffix(".RAF") }
        try await mac.library.reconcile()
        let arriving = await mac.library.originalStatus(of: request.key)
        XCTAssertEqual(arriving, .notArrivedYet)
        let main = await mac.library.mainVariant(of: request.key)
        XCTAssertNotNil(main)

        try provider.sync()
        let arrived = await mac.library.originalStatus(of: request.key)
        XCTAssertEqual(arrived, .onDevice)

        // Seen, then gone: missing.
        let day = LibraryFolder.dayFolder(for: request.captureDate!)
        try FileManager.default.removeItem(at: mac.root.appendingPathComponent("\(day)/DSCF1.RAF"))
        let gone = await mac.library.originalStatus(of: request.key)
        XCTAssertEqual(gone, .missing)
    }

    func testOriginalNeverArrivingBecomesMissing() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        try await phone.library.keep(request)
        try provider.sync { !$0.hasSuffix(".RAF") }
        try await mac.library.reconcile()
        let grace = await mac.library.arrivalGrace
        clock.advance(grace + 1)
        let status = await mac.library.originalStatus(of: request.key)
        XCTAssertEqual(status, .missing)
    }

    func testStagingUntilUploaded() async throws {
        let phone = try device("iPhone")
        phone.fs.ubiquitous = true
        phone.fs.uploaded = false
        let request = try keepRequest(1)
        try await phone.library.keep(request)
        let waiting = await phone.library.originalStatus(of: request.key)
        XCTAssertEqual(waiting, .waitingToUpload)
        let count = await phone.library.originalsWaitingToUpload
        XCTAssertEqual(count, 1)
        let staged = await phone.library.originalURL(of: request.key)
        XCTAssertTrue(staged!.path.hasPrefix(phone.catalog.path), staged!.path)

        phone.fs.uploaded = true
        await phone.library.cleanStaging()
        let uploaded = await phone.library.originalStatus(of: request.key)
        XCTAssertEqual(uploaded, .onDevice)
        let left = await phone.library.originalsWaitingToUpload
        XCTAssertEqual(left, 0)
        let folderURL = await phone.library.originalURL(of: request.key)
        XCTAssertTrue(folderURL!.path.hasPrefix(phone.root.path))

        phone.fs.notDownloaded = ["DSCF1.RAF"]
        let cloud = await phone.library.originalStatus(of: request.key)
        XCTAssertEqual(cloud, .inCloud)
    }

    func testStagingGivesUpAfterTheLimitWhenTheProviderNeverSays() async throws {
        let phone = try device("iPhone")
        phone.fs.ubiquitous = true
        phone.fs.uploaded = false
        let request = try keepRequest(1)
        try await phone.library.keep(request)
        // Staged longer ago than the limit.
        let limit = await phone.library.stagingLimit
        let staging = phone.catalog.appendingPathComponent("Staging")
        for dir in try FileManager.default.contentsOfDirectory(atPath: staging.path) {
            try FileManager.default.setAttributes([.modificationDate: clock.now.addingTimeInterval(-limit - 60)],
                                                  ofItemAtPath: staging.appendingPathComponent("\(dir)/.key").path)
        }
        let before = await phone.library.originalsWaitingToUpload
        XCTAssertEqual(before, 1)
        await phone.library.cleanStaging()
        let left = await phone.library.originalsWaitingToUpload
        XCTAssertEqual(left, 0)
    }

    // MARK: Outbox

    func testOutboxHoldsWritesUntilTheFolderIsBack() async throws {
        let phone = try device("iPhone")
        phone.fs.failWrites = true
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        var edit = EditSettings()
        edit.exposure = 0.3
        try await phone.library.updateVariant(item.mainVariant, of: request.key, settings: edit)
        XCTAssertTrue(phone.files().isEmpty)
        let pending = await phone.library.pendingWriteCount
        XCTAssertEqual(pending, 3)   // original, variant, item
        let status = await phone.library.originalStatus(of: request.key)
        XCTAssertEqual(status, .waitingToUpload)

        // The app quits; the outbox is on disk.
        let reopened = try LightsmithLibrary(folder: LibraryFolder(root: phone.root, fileSystem: phone.fs),
                                          catalogDirectory: phone.catalog, device: phone.id, now: clock.read)
        phone.fs.failWrites = false
        let left = await reopened.flushOutbox()
        XCTAssertEqual(left, 0)
        XCTAssertEqual(phone.files().count, 3)
        try await reopened.reconcile()
        let variant = await reopened.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(variant?.settings.exposure, 0.3)
    }

    func testOutboxDoesNotUndoANewerWrite() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        try await settle(phone, mac, provider)

        // The phone edits offline; meanwhile the Mac makes a newer edit that syncs first.
        phone.fs.failWrites = true
        clock.advance(10)
        var mine = EditSettings()
        mine.exposure = 0.1
        try await phone.library.updateVariant(item.mainVariant, of: request.key, settings: mine)
        clock.advance(10)
        var theirs = EditSettings()
        theirs.exposure = 0.8
        try await mac.library.updateVariant(item.mainVariant, of: request.key, settings: theirs)
        try provider.sync()
        phone.fs.failWrites = false
        await phone.library.flushOutbox()
        let variant = await phone.library.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(variant?.settings.exposure, 0.8)
    }

    func testUnavailableFolderLeavesTheCatalogAlone() async throws {
        let phone = try device("iPhone")
        let request = try keepRequest(1)
        try await phone.library.keep(request)
        try await phone.library.reconcile()
        let moved = phone.root.deletingLastPathComponent().appendingPathComponent("away")
        try FileManager.default.moveItem(at: phone.root, to: moved)
        await assertThrows(.folderUnavailable) { try await phone.library.reconcile() }
        let count = await phone.library.count
        XCTAssertEqual(count, 1)
    }

    // MARK: Previews

    func testPreviewsDueAndTheSharedPreview() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        let ref = VariantRef(key: request.key, id: item.mainVariant)
        let due = await phone.library.previewsDue
        XCTAssertEqual(due, [ref])
        let owed = await phone.library.sharedPreviewsDue
        XCTAssertEqual(owed, [request.key])

        await phone.library.renderDuePreviews(with: StubRenderer())
        let after = await phone.library.previewsDue
        XCTAssertTrue(after.isEmpty)
        XCTAssertTrue(phone.files().contains { $0.hasSuffix("DSCF1.keepers/preview.heic") })
        let local = await phone.library.previewURL(for: ref)
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.path))

        try provider.sync()
        let report = try await mac.library.reconcile()
        XCTAssertEqual(report.previewsChanged, [request.key])
        // A variant from elsewhere needs a local preview here, but the shared one isn't owed.
        let macDue = await mac.library.previewsDue
        XCTAssertEqual(macDue, [ref])
        let macOwed = await mac.library.sharedPreviewsDue
        XCTAssertTrue(macOwed.isEmpty)
    }

    func testNoPreviewsRenderWhileAnEditorIsOpen() async throws {
        let phone = try device("iPhone")
        let open = try keepRequest(1), other = try keepRequest(2)
        let openItem = try await phone.library.keep(open)
        let otherItem = try await phone.library.keep(other)
        let openRef = VariantRef(key: open.key, id: openItem.mainVariant)
        let otherRef = VariantRef(key: other.key, id: otherItem.mainVariant)

        // Reopened before the last close finished: two holds.
        var holds = [phone.library.holdPreviewRenders(), phone.library.holdPreviewRenders()]
        var edit = EditSettings()
        edit.exposure = 0.4
        try await phone.library.updateVariant(openItem.mainVariant, of: open.key, settings: edit)
        try await phone.library.updateVariant(otherItem.mainVariant, of: other.key, settings: edit)
        await phone.library.renderDuePreviews(with: StubRenderer())
        let held = await phone.library.previewsDue
        XCTAssertEqual(held, [openRef, otherRef], "not the open photo's, nor any other's")
        let recover = await phone.library.shouldRenderFromOriginal(otherRef)
        XCTAssertFalse(recover)

        holds.removeFirst()
        XCTAssertTrue(phone.library.previewRendersHeld, "still open once more")
        holds.removeAll()
        XCTAssertFalse(phone.library.previewRendersHeld)
        await phone.library.renderDuePreviews(with: StubRenderer())
        let closed = await phone.library.previewsDue
        XCTAssertTrue(closed.isEmpty, "rendered once the editor closed")
    }

    // MARK: Scale

    func testReconcileTwoThousandPhotos() async throws {
        let (phone, mac, provider) = try pair()
        let sources = temp.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        var started = Date()
        for n in 0..<2000 {
            var request = try keepRequest(n, size: 64)
            request.captureDate = clock.now.addingTimeInterval(-Double(n % 120) * 86_400 - Double(n))
            try await phone.library.keep(request)
        }
        let keeping = Date().timeIntervalSince(started)
        try await phone.library.save()
        try provider.sync()

        started = Date()
        let first = try await mac.library.reconcile()
        let full = Date().timeIntervalSince(started)
        XCTAssertEqual(first.added.count, 2000)
        XCTAssertEqual(first.filesRead, 4000)

        started = Date()
        let second = try await mac.library.reconcile()
        let quiet = Date().timeIntervalSince(started)
        XCTAssertEqual(second.filesRead, 0)
        XCTAssertTrue(second.added.isEmpty && second.updated.isEmpty && second.removed.isEmpty)

        // One change among 2,000.
        let key = try keepRequest(7, size: 64).key
        let found = await phone.library.mainVariant(of: key)
        let main = try XCTUnwrap(found)
        var edit = main.settings
        edit.exposure = 0.25
        try await phone.library.updateVariant(main.id, of: key, settings: edit)
        try provider.sync()
        started = Date()
        let third = try await mac.library.reconcile()
        let one = Date().timeIntervalSince(started)
        XCTAssertEqual(third.filesRead, 2)   // the changed folder's item and variant
        XCTAssertEqual(third.updated, [key])

        started = Date()
        let reopened = try LightsmithLibrary(folder: LibraryFolder(root: mac.root, fileSystem: mac.fs),
                                          catalogDirectory: mac.catalog, device: mac.id, now: clock.read)
        let loaded = await reopened.count
        let load = Date().timeIntervalSince(started)
        XCTAssertEqual(loaded, 2000)

        let line = String(format: "Library timing, 2,000 photos: keep %.2f s, first reconcile %.2f s, "
                          + "unchanged reconcile %.2f s, one change %.2f s, catalog load %.2f s",
                          keeping, full, quiet, one, load)
        print(line)
        XCTAssertLessThan(quiet, 30)
    }

    // MARK: Helpers

    func assertThrows(_ expected: LibraryError, file: StaticString = #filePath, line: UInt = #line,
                      _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("didn't throw \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? LibraryError, expected, file: file, line: line)
        }
    }

    /// One device: its own catalog and its own copy of the library folder.
    struct Device {
        let id: DeviceID
        let root: URL
        let catalog: URL
        let fs: TestFileSystem
        let library: LightsmithLibrary

        /// Every file in the folder, relative, sorted.
        func files() -> [String] { FakeProvider.files(in: root).keys.sorted() }
        func snapshot() throws -> [String: Data] { FakeProvider.files(in: root) }
    }

    func device(_ name: String) throws -> Device {
        let id = DeviceID(name: name)
        let root = temp.appendingPathComponent("\(name)-folder")
        let catalog = temp.appendingPathComponent("\(name)-catalog")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fs = TestFileSystem()
        let library = try LightsmithLibrary(folder: LibraryFolder(root: root, fileSystem: fs), catalogDirectory: catalog,
                                         device: id, now: clock.read)
        return Device(id: id, root: root, catalog: catalog, fs: fs, library: library)
    }

    func pair() throws -> (Device, Device, FakeProvider) {
        let phone = try device("iPhone"), mac = try device("MacBook")
        return (phone, mac, FakeProvider(phone.root, mac.root))
    }

    /// Both devices reconcile with syncs between until neither changes anything.
    func settle(_ a: Device, _ b: Device, _ provider: FakeProvider) async throws {
        for _ in 0..<3 {
            try provider.sync()
            try await a.library.reconcile()
            try provider.sync()
            try await b.library.reconcile()
        }
        try provider.sync()
    }

    func original(_ name: String, ext: String = "RAF", size: Int) throws -> URL {
        let dir = temp.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).\(ext)")
        try Data(repeating: UInt8(truncatingIfNeeded: size), count: size).write(to: url)
        return url
    }

    /// DSCF<n>, kept with Auto (here: no change).
    func keepRequest(_ n: Int, ext: String = "RAF", size: Int? = nil) throws -> KeepRequest {
        let bytes = size ?? 1000 + n
        let url = try original("DSCF\(n)", ext: ext, size: bytes)
        return KeepRequest(key: "DSCF\(n).\(ext)-\(bytes)", name: "DSCF\(n)", captureDate: clock.now.addingTimeInterval(-3600),
                           original: url, kind: .raf, settings: EditSettings(), variantName: "Auto")
    }
}

/// A settable clock, so "newest" is up to the test.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
    var read: @Sendable () -> Date { { [unowned self] in self.now } }
}

/// The real coordinated file system, with a provider's states, failures and conflict
/// versions faked on top.
final class TestFileSystem: LibraryFileSystem, @unchecked Sendable {
    private let base = CoordinatedFileSystem()
    private let lock = NSLock()
    private var _failWrites = false
    private var _ubiquitous = false
    private var _uploaded = true
    private var _notDownloaded: Set<String> = []
    private var versions: [String: [Data]] = [:]

    var failWrites: Bool { get { lock.withLock { _failWrites } } set { lock.withLock { _failWrites = newValue } } }
    /// Files report being in a sync provider.
    var ubiquitous: Bool { get { lock.withLock { _ubiquitous } } set { lock.withLock { _ubiquitous = newValue } } }
    /// …and uploaded.
    var uploaded: Bool { get { lock.withLock { _uploaded } } set { lock.withLock { _uploaded = newValue } } }
    /// File names reported as not downloaded.
    var notDownloaded: Set<String> { get { lock.withLock { _notDownloaded } } set { lock.withLock { _notDownloaded = newValue } } }

    private var _failWritesTo: (@Sendable (URL) -> Bool)?
    private var _failReadsOf: (@Sendable (URL) -> Bool)?
    /// Writes and copies to matching files fail (a full disk, a provider refusing).
    var failWritesTo: (@Sendable (URL) -> Bool)? { get { lock.withLock { _failWritesTo } } set { lock.withLock { _failWritesTo = newValue } } }
    /// Reads of matching files fail.
    var failReadsOf: (@Sendable (URL) -> Bool)? { get { lock.withLock { _failReadsOf } } set { lock.withLock { _failReadsOf = newValue } } }

    func addVersion(_ data: Data, for url: URL) { lock.withLock { versions[url.path, default: []].append(data) } }

    private func check(_ url: URL? = nil) throws {
        if failWrites { throw CocoaError(.fileWriteNoPermission) }
        if let url, failWritesTo?(url) == true { throw CocoaError(.fileWriteOutOfSpace) }
    }

    func list(_ directory: URL) throws -> [LibraryFileEntry] { try base.list(directory) }
    func exists(_ url: URL) -> Bool { base.exists(url) }
    func read(_ url: URL) throws -> Data {
        if failReadsOf?(url) == true { throw CocoaError(.fileReadUnknown) }
        return try base.read(url)
    }
    func write(_ data: Data, to url: URL) throws { try check(url); try base.write(data, to: url) }
    func copy(_ source: URL, to destination: URL) throws { try check(destination); try base.copy(source, to: destination) }
    func remove(_ url: URL) throws { try check(); try base.remove(url) }

    func state(of url: URL) -> LibraryFileState {
        var state = base.state(of: url)
        guard state.exists else { return state }
        if ubiquitous {
            state.isUbiquitous = true
            state.isUploaded = uploaded
        }
        if notDownloaded.contains(url.lastPathComponent) { state.isDownloaded = false }
        return state
    }

    func conflictVersions(of url: URL) -> [Data] { lock.withLock { versions[url.path] ?? [] } }
    func resolveConflicts(of url: URL) { lock.withLock { versions[url.path] = nil } }
}

/// Syncs two folders the way a file provider does: changes on one side are copied to the
/// other, deletions follow, and when both sides changed the same file (or both made it), one
/// side's version keeps the name and the other's becomes "name (1).ext" on both.
final class FakeProvider {
    let a: URL, b: URL
    private var last: [String: Data] = [:]

    init(_ a: URL, _ b: URL) {
        self.a = a
        self.b = b
    }

    static func files(in root: URL) -> [String: Data] {
        var files: [String: Data] = [:]
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents.count
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [:] }
        for case let url as URL in walk {
            guard !url.lastPathComponent.hasPrefix("."),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let parts = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.dropFirst(base)
            files[parts.joined(separator: "/")] = try? Data(contentsOf: url)
        }
        return files
    }

    func sync(_ include: (String) -> Bool = { _ in true }) throws {
        let fa = Self.files(in: a), fb = Self.files(in: b)
        for path in Set(fa.keys).union(fb.keys).sorted() where include(path) {
            let x = fa[path], y = fb[path], before = last[path]
            if let x, let y, before == nil, last.keys.contains(path) == false {
                // Made on both sides before they synced.
                if x == y && path.hasSuffix(".json") { last[path] = x; continue }
                try conflict(path, x, y)
            } else if x == y {
                last[path] = x
            } else if x == before {
                try put(y, path, in: a)
                last[path] = y
            } else if y == before {
                try put(x, path, in: b)
                last[path] = x
            } else if x == nil {
                try put(y, path, in: a)
                last[path] = y
            } else if y == nil {
                try put(x, path, in: b)
                last[path] = x
            } else {
                try conflict(path, x!, y!)
            }
        }
        prune(a)
        prune(b)
    }

    private func conflict(_ path: String, _ x: Data, _ y: Data) throws {
        try put(x, path, in: b)
        let ext = (path as NSString).pathExtension
        let copy = "\((path as NSString).deletingPathExtension) (1).\(ext)"
        try put(y, copy, in: a)
        try put(y, copy, in: b)
        last[path] = x
        last[copy] = y
    }

    private func put(_ data: Data?, _ path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        if let data {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Folders left empty by deletions go too.
    private func prune(_ root: URL) {
        let fm = FileManager.default
        guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        let dirs = walk.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.path.count > $1.path.count }
        for dir in dirs where ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).isEmpty {
            try? fm.removeItem(at: dir)
        }
    }
}

struct StubRenderer: LibraryPreviewRendering {
    func preview(of variant: Variant, item: LibraryPhotoItem, original: URL?, masks: EditMasks?) async throws -> Data {
        previewBytes("preview of \(variant.id)")
    }
}
