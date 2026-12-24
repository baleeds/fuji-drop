@testable import LightsmithKit
import ImageIO
import XCTest

/// The engine's outbox and merge rules when writes, deletes and syncs overlap: a write that's
/// replaced while it's on its way, a delete during a flush, clocks that disagree, and a store
/// that reports an older copy than this device has.
final class LibraryOutboxTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryOutboxTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: Writes replaced or dropped mid-flush

    func testWriteReplacedWhileOnItsWayKeepsTheNewer() async throws {
        let (phone, gate) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let id = item.mainVariant

        await gate.hold()
        let first = Task { try await phone.updateVariant(id, of: request.key, settings: exposure(0.2)) }
        await gate.waitForHeldWrite()
        clock.advance(1)
        try await phone.updateVariant(id, of: request.key, settings: exposure(0.8))
        await gate.release()
        _ = try await first.value

        let local = await phone.variant(id, of: request.key)
        XCTAssertEqual(local?.settings.exposure, 0.8)
        let pending = await phone.pendingWriteCount
        XCTAssertEqual(pending, 0, "the newer write went in the same flush")
        let stored = try await storedVariant(id, of: item)
        XCTAssertEqual(stored?.settings.exposure, 0.8)

        // The next edit starts from the newer one.
        clock.advance(1)
        let renamed = try await phone.updateVariant(id, of: request.key, name: "Mine")
        XCTAssertEqual(renamed.settings.exposure, 0.8)
    }

    /// The editor closing: the recipe and preview are written here at once and the store gets
    /// them with the next flush, so the Library shows the edit without waiting on the network.
    func testUnflushedWritesAreHereAtOnceAndSentWithTheNextFlush() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let ref = VariantRef(key: request.key, id: item.mainVariant)

        clock.advance(1)
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: exposure(0.5), flush: false)
        try await phone.storePreview(previewBytes("edited"), for: ref, flush: false)

        let local = await phone.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(local?.settings.exposure, 0.5)
        let url = phone.fullPreviewURL(for: ref)
        XCTAssertEqual(try Data(contentsOf: url), previewBytes("edited"))
        let waiting = await phone.pendingWriteCount
        XCTAssertGreaterThan(waiting, 0, "not sent yet")
        let notYet = try await storedVariant(item.mainVariant, of: item)
        XCTAssertNotEqual(notYet?.settings.exposure, 0.5)

        let left = await phone.flushOutbox()
        XCTAssertEqual(left, 0)
        let stored = try await storedVariant(item.mainVariant, of: item)
        XCTAssertEqual(stored?.settings.exposure, 0.5)
    }

    func testPhotoDeletedDuringAFlushStaysDeleted() async throws {
        let (phone, gate) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)

        // Two writes waiting (offline), then a flush that stalls on the first.
        await gate.setFailWrites(true)
        clock.advance(1)
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: exposure(0.3))
        try await phone.createVariant(of: request.key, name: "B&W", settings: EditSettings())
        await gate.setFailWrites(false)
        await gate.hold()
        let flush = Task { await phone.flushOutbox() }
        await gate.waitForHeldWrite()
        try await phone.deletePhoto(request.key)
        await gate.release()
        _ = await flush.value
        await phone.flushOutbox()

        let local = await phone.item(request.key)
        XCTAssertNil(local)
        let count = await store.photoCount
        XCTAssertEqual(count, 0)
        let pending = await phone.pendingWriteCount
        XCTAssertEqual(pending, 0)
    }

    // MARK: Clocks

    func testEditWinsOverTheRecordItReplacesWhateverTheClocks() async throws {
        let ahead = TestClock(clock.now.addingTimeInterval(3600))
        let (phone, _) = try library("iPhone", clock: ahead)
        let (mac, _) = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let bw = try await phone.createVariant(of: request.key, name: "B&W", settings: EditSettings())
        try await mac.reconcile()

        // The Mac's clock is right, an hour behind the phone's stamps.
        clock.advance(10)
        try await mac.updateVariant(item.mainVariant, of: request.key, settings: exposure(0.7))
        try await mac.deleteVariant(bw.id, of: request.key)
        try await phone.reconcile()
        try await mac.reconcile()

        for library in [phone, mac] {
            let main = await library.variant(item.mainVariant, of: request.key)
            XCTAssertEqual(main?.settings.exposure, 0.7)
            let live = await library.variants(of: request.key).map(\.id)
            XCTAssertEqual(live, [item.mainVariant])
        }
        let stored = try await storedVariant(item.mainVariant, of: item)
        XCTAssertEqual(stored?.settings.exposure, 0.7)
    }

    // MARK: Deletes not yet in the store

    func testOfflineDeleteStaysGoneWhenAnEditArrives() async throws {
        let (phone, gate) = try library("iPhone")
        let (mac, _) = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await mac.reconcile()

        await gate.setFailWrites(true)
        try await phone.deletePhoto(request.key)
        clock.advance(10)
        try await mac.updateVariant(item.mainVariant, of: request.key, settings: exposure(0.4))
        try await phone.reconcile()
        let local = await phone.item(request.key)
        XCTAssertNil(local, "the delete is still on its way to the store")

        await gate.setFailWrites(false)
        try await phone.reconcile()
        let count = await store.photoCount
        XCTAssertEqual(count, 0)
        let after = await phone.item(request.key)
        XCTAssertNil(after)
    }

    func testKeptAgainAfterAnOfflineDelete() async throws {
        let (phone, gate) = try library("iPhone")
        let (mac, _) = try library("MacBook")
        let request = try keepRequest(1)
        let first = try await phone.keep(request)
        try await mac.reconcile()

        await gate.setFailWrites(true)
        try await phone.deletePhoto(request.key)
        clock.advance(10)
        let again = try await phone.keep(request)
        XCTAssertNotEqual(again.mainVariant, first.mainVariant, "kept afresh, not the doomed copy")
        XCTAssertEqual(again.name, first.name)

        await gate.setFailWrites(false)
        try await phone.reconcile()
        let local = await phone.item(request.key)
        XCTAssertEqual(local, again)
        let count = await store.photoCount
        XCTAssertEqual(count, 1)
        try await mac.reconcile()
        let shared = await mac.variants(of: request.key).map(\.id)
        XCTAssertEqual(shared, [again.mainVariant])
        let status = await mac.originalStatus(of: request.key)
        XCTAssertEqual(status, .onDevice)
    }

    // MARK: Reconcile merges by stamp

    func testAnOlderCopyFromTheStoreDoesNotWin() async throws {
        let (phone, gate) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await phone.reconcile()
        let before = try await store.device().changes().changed

        clock.advance(10)
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: exposure(0.6))
        await gate.replay(before)
        try await phone.reconcile()
        let local = await phone.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(local?.settings.exposure, 0.6)
    }

    // MARK: Staging

    func testStagedOriginalKeptWhenTheCatalogWasLost() async throws {
        let (phone, _) = try library("iPhone")
        await store.setHoldUploads(true)
        let request = try keepRequest(1)
        try await phone.keep(request)
        let pending = await phone.pendingWriteCount
        XCTAssertEqual(pending, 0)

        // The app quits before the catalog is saved.
        let (reopened, _) = try library("iPhone")
        let known = await reopened.count
        XCTAssertEqual(known, 0)
        await reopened.cleanStaging()
        let staged = await reopened.originalsWaitingToUpload
        XCTAssertEqual(staged, 1, "the store doesn't have it yet")

        await store.setHoldUploads(false)
        await reopened.cleanStaging()
        let left = await reopened.originalsWaitingToUpload
        XCTAssertEqual(left, 0)
    }

    func testSharedPreviewDueSurvivesARelaunch() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        try await phone.keep(request)
        let due = await phone.sharedPreviewsDue
        XCTAssertEqual(due, [request.key])
        try await phone.save()
        let (reopened, _) = try library("iPhone")
        let still = await reopened.sharedPreviewsDue
        XCTAssertEqual(still, [request.key])
    }

    // MARK: Find original

    func testFindOriginalSendsItBackToTheStore() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        await store.dropOriginal(named: item.original.fileName, key: request.key)
        let missing = await phone.originalStatus(of: request.key)
        XCTAssertEqual(missing, .missing)

        let other = temp.appendingPathComponent("other.RAF")
        try Data(repeating: 1, count: 10).write(to: other)
        do {
            try await phone.relinkOriginal(of: request.key, from: other)
            XCTFail("a file of another size was taken")
        } catch {
            XCTAssertEqual(error as? LibraryError, .notTheSameFile)
        }

        try await phone.relinkOriginal(of: request.key, from: request.original)
        let back = await phone.originalStatus(of: request.key)
        XCTAssertEqual(back, .onDevice)
        let staged = await phone.originalsWaitingToUpload
        XCTAssertEqual(staged, 0, "the store has it again")
    }

    // MARK: Camera details

    func testCameraDetailsAreKeptWithThePhoto() async throws {
        let (phone, _) = try library("iPhone")
        var request = try keepRequest(1)
        let jpeg = try cameraJPEG()
        request = KeepRequest(key: "DSCF1.JPG-1", name: "DSCF1", captureDate: request.captureDate, original: jpeg,
                              kind: .raf, settings: EditSettings(), variantName: "Auto")
        let item = try await phone.keep(request)
        XCTAssertEqual(item.camera?.model, "X-T1")
        XCTAssertEqual(item.camera?.aperture, 2)
        let stored = try await store.device().changes().changed.first { $0.item.key == request.key }
        XCTAssertEqual(stored?.item.camera?.model, "X-T1", "in the record, for other devices")
    }

    func testCameraDetailsFilledInLaterSurviveANewerChangeElsewhere() async throws {
        let (phone, _) = try library("iPhone")
        let (mac, _) = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        XCTAssertNil(item.camera)
        try await mac.reconcile()

        // The Mac makes another variant main; the phone fills in the camera details later.
        let bw = try await mac.createVariant(of: request.key, name: "B&W", settings: EditSettings())
        try await mac.setMainVariant(bw.id, of: request.key)
        await phone.recordCamera(of: request.key, from: try cameraJPEG())
        clock.advance(10)
        try await phone.reconcile()
        try await mac.reconcile()

        for library in [phone, mac] {
            let now = await library.item(request.key)
            XCTAssertEqual(now?.camera?.model, "X-T1")
        }
        let main = await phone.item(request.key)?.mainVariant
        XCTAssertNotNil(main)
    }

    func cameraJPEG() throws -> URL {
        let url = temp.appendingPathComponent("camera-\(UUID().uuidString).jpg")
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "FUJIFILM", kCGImagePropertyTIFFModel: "X-T1"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 2.0, kCGImagePropertyExifISOSpeedRatings: [400]],
        ]
        CGImageDestinationAddImage(dest, context.makeImage()!, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    // MARK: Previews on a new device

    func testANewDeviceFetchesTheSharedPreviews() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await phone.storePreview(previewBytes("preview"), for: VariantRef(key: request.key, id: item.mainVariant))

        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let missing = await mac.missingPreviews()
        XCTAssertEqual(missing, [request.key])
        let fetched = await mac.fetchSharedPreview(of: request.key)
        XCTAssertTrue(fetched)
        let url = mac.fullPreviewURL(for: VariantRef(key: request.key, id: item.mainVariant))
        XCTAssertEqual(try Data(contentsOf: url), previewBytes("preview"))
        let after = await mac.missingPreviews()
        XCTAssertEqual(after, [])
    }

    func testAPhotoWithNoPreviewAnywhereGetsOneRenderedHereAndSent() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let none = await mac.previewlessPhotos()
        XCTAssertEqual(none, [request.key])
        try await mac.storePreview(previewBytes("rendered"), for: VariantRef(key: request.key, id: item.mainVariant))
        let (pad, _) = try library("iPad")
        try await pad.reconcile()
        let missing = await pad.missingPreviews()
        XCTAssertEqual(missing, [request.key], "the Mac sent it to the store")
    }

    func testAPreviewWhoseSendWasLostIsSentLater() async throws {
        let (phone, gate) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        // The send fails and its outbox entry is lost (an old catalog, say).
        await gate.setFailWrites(true)
        try await phone.storePreview(previewBytes("mine"), for: VariantRef(key: request.key, id: item.mainVariant))
        await phone.dropAllOutboxForTests()
        await gate.setFailWrites(false)

        let sent = await phone.sendMissingSharedPreviews()
        XCTAssertEqual(sent, 1)
        let again = await phone.sendMissingSharedPreviews()
        XCTAssertEqual(again, 0, "sent once")
        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let missing = await mac.missingPreviews()
        XCTAssertEqual(missing, [request.key])
        _ = await mac.fetchSharedPreview(of: request.key)
        let url = mac.fullPreviewURL(for: VariantRef(key: request.key, id: item.mainVariant))
        XCTAssertEqual(try Data(contentsOf: url), previewBytes("mine"))
    }

    func testANewDeviceListsOtherVariantsToRender() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let bw = try await phone.createVariant(of: request.key, name: "B&W", settings: EditSettings())
        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let refs = await mac.variantsMissingPreviews()
        XCTAssertEqual(refs, [VariantRef(key: request.key, id: bw.id)], "not the main one: that's shared")
        _ = item
    }

    func testAVariantsPreviewTravelsWithItsRecipe() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let bw = try await phone.createVariant(of: request.key, name: "B&W", settings: exposure(0.5))
        try await phone.storePreview(previewBytes("bw"), for: VariantRef(key: request.key, id: bw.id))

        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let ref = VariantRef(key: request.key, id: bw.id)
        let got = await mac.fetchVariantPreview(ref)
        XCTAssertTrue(got)
        let url = mac.fullPreviewURL(for: ref)
        XCTAssertEqual(try Data(contentsOf: url), previewBytes("bw"))

        // Edited on the phone without a new preview yet: the Mac doesn't take the old one.
        clock.advance(1)
        try await phone.updateVariant(bw.id, of: request.key, settings: exposure(0.9))
        try await mac.reconcile()
        let stale = await mac.fetchVariantPreview(ref)
        XCTAssertFalse(stale)
        _ = item
    }

    func testAPreviewRenderedFromAnOlderRecipeIsNotShared() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        _ = try await phone.keep(request)
        let bw = try await phone.createVariant(of: request.key, name: "B&W", settings: exposure(0.5))
        let ref = VariantRef(key: request.key, id: bw.id)
        // Rendered from 0.9, but that edit never saved: the variant is still 0.5.
        try await phone.storePreview(previewBytes("edited"), for: ref, version: LibraryCoding.hash(exposure(0.9)))

        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let got = await mac.fetchVariantPreview(ref)
        XCTAssertFalse(got, "the 0.5 recipe mustn't get the 0.9 picture")
    }

    /// An editor closed twice in quick succession: the first close's picture, encoded last,
    /// mustn't replace the second's preview.
    func testAPictureOfAnOlderEditDoesNotReplaceANewerPreview() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        _ = try await phone.keep(request)
        let bw = try await phone.createVariant(of: request.key, name: "B&W", settings: exposure(0.5))
        let ref = VariantRef(key: request.key, id: bw.id)
        clock.advance(1)
        try await phone.updateVariant(bw.id, of: request.key, settings: exposure(0.9))
        let newer = try await phone.storePreview(previewBytes("0.9"), for: ref, version: LibraryCoding.hash(exposure(0.9)),
                                                 onlyIfCurrent: true)
        XCTAssertTrue(newer)
        let older = try await phone.storePreview(previewBytes("0.5"), for: ref, version: LibraryCoding.hash(exposure(0.5)),
                                                 onlyIfCurrent: true)
        XCTAssertFalse(older)
        let url = phone.fullPreviewURL(for: ref)
        XCTAssertEqual(try Data(contentsOf: url), previewBytes("0.9"))
    }

    func testAVariantJustMadeElsewhereWaitsForItsOwnPreview() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        _ = try await phone.keep(request)
        let bw = try await phone.createVariant(of: request.key, name: "B&W", settings: exposure(0.5))
        let ref = VariantRef(key: request.key, id: bw.id)

        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let soon = await mac.shouldRenderFromOriginal(ref)
        XCTAssertFalse(soon, "the phone sends its preview with the change")
        clock.advance(LightsmithLibrary.previewWait + 1)
        let later = await mac.shouldRenderFromOriginal(ref)
        XCTAssertTrue(later, "none came: the Mac makes it")
        let own = await phone.shouldRenderFromOriginal(ref)
        XCTAssertTrue(own)
    }

    func testAVariantPreviewTheStoreHasIsKnownWithoutAsking() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        _ = try await phone.keep(request)
        let bw = try await phone.createVariant(of: request.key, name: "B&W", settings: exposure(0.5))
        let ref = VariantRef(key: request.key, id: bw.id)
        let (mac, macStore) = try library("MacBook")
        try await mac.reconcile()
        // Nothing sent yet: not asked for.
        let before = await macStore.variantPreviewReads
        let none = await mac.fetchVariantPreview(ref)
        XCTAssertFalse(none)
        let after = await macStore.variantPreviewReads
        XCTAssertEqual(after, before, "no request when the store has none")
    }

    func testAPreviewSentFromElsewhereArrivesWhileAnEditorIsOpen() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        _ = try await phone.keep(request)
        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let hold = mac.holdPreviewRenders()

        let bw = try await phone.createVariant(of: request.key, name: "B&W", settings: exposure(0.5))
        let ref = VariantRef(key: request.key, id: bw.id)
        try await phone.storePreview(previewBytes("theirs"), for: ref)
        try await mac.reconcile()
        await mac.renderDuePreviews(with: StubRenderer())
        let local = mac.fullPreviewURL(for: ref)
        XCTAssertEqual(try Data(contentsOf: local), previewBytes("theirs"), "fetched: no render from the original needed")
        withExtendedLifetime(hold) {}
    }

    // MARK: Variants

    func testDuplicateCopiesTheRecipeUnderTheLooksName() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let stock = try XCTUnwrap(StockLibrary.all.first { $0.id != StockLibrary.standardID })
        var settings = exposure(0.5)
        settings.stock = stock.id
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: settings)

        let copy = try await phone.duplicateVariant(item.mainVariant, of: request.key)
        XCTAssertEqual(copy.settings, settings)
        XCTAssertEqual(copy.name, stock.name)
        let again = try await phone.duplicateVariant(item.mainVariant, of: request.key)
        XCTAssertEqual(again.name, "\(stock.name) 2")
        let live = await phone.variants(of: request.key).count
        XCTAssertEqual(live, 3)
        let stored = try await storedVariant(copy.id, of: item)
        XCTAssertEqual(stored?.settings, settings)
    }

    func testAutoBaselineIsSetClearedAndDuplicated() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let auto = exposure(0.3)
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: exposure(0.5), auto: .some(auto))
        let main = await phone.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(main?.auto, auto)
        let stored = try await storedVariant(item.mainVariant, of: item)
        XCTAssertEqual(stored?.auto, auto)

        // Left alone when not given; Duplicate copies it.
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: exposure(0.7))
        let kept = await phone.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(kept?.auto, auto)
        let copy = try await phone.duplicateVariant(item.mainVariant, of: request.key)
        XCTAssertEqual(copy.auto, auto)

        // Reset clears it: a change of the baseline alone is written.
        try await phone.updateVariant(item.mainVariant, of: request.key, auto: .some(nil))
        let cleared = try await storedVariant(item.mainVariant, of: item)
        XCTAssertNil(cleared?.auto)
        XCTAssertEqual(cleared?.settings, exposure(0.7))
    }

    func testDefaultNamesWithoutALookCount() async throws {
        let (phone, _) = try library("iPhone")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let second = try await phone.duplicateVariant(item.mainVariant, of: request.key)
        XCTAssertEqual(second.name, "Edit 2")
        let third = try await phone.duplicateVariant(second.id, of: request.key)
        XCTAssertEqual(third.name, "Edit 3")
        try await phone.deleteVariant(second.id, of: request.key)
        let name = await phone.defaultVariantName(for: EditSettings(), of: request.key)
        XCTAssertEqual(name, "Edit 4", "never a name a live variant has")
    }

    // MARK: Helpers

    func library(_ name: String, clock: TestClock? = nil) throws -> (LightsmithLibrary, GatedStore) {
        let gate = GatedStore(store.device())
        let library = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("\(name)-catalog"),
                                         device: DeviceID(name: name), now: (clock ?? self.clock).read)
        return (library, gate)
    }

    func exposure(_ value: Double) -> EditSettings {
        var settings = EditSettings()
        settings.exposure = value
        return settings
    }

    func storedVariant(_ id: UUID, of item: LibraryPhotoItem) async throws -> Variant? {
        guard let data = try await store.device().read(.variant(id), of: item) else { return nil }
        return try LibraryCoding.decoder().decode(Variant.self, from: data)
    }

    func keepRequest(_ n: Int) throws -> KeepRequest {
        let bytes = 1000 + n
        let dir = temp.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("DSCF\(n).RAF")
        try Data(repeating: UInt8(truncatingIfNeeded: bytes), count: bytes).write(to: url)
        return KeepRequest(key: "DSCF\(n).RAF-\(bytes)", name: "DSCF\(n)", captureDate: clock.now.addingTimeInterval(-3600),
                           original: url, kind: .raf, settings: EditSettings(), variantName: "Auto")
    }
}

/// One device's view of a store that can go offline on its own, hold writes until released
/// (a slow network), and replay an old copy from `changes()`.
actor GatedStore: LibraryStore {
    let base: LibraryStore
    private var failWrites = false
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var heldWatchers: [CheckedContinuation<Void, Never>] = []
    private var replayed: [StoredPhoto] = []

    init(_ base: LibraryStore) { self.base = base }

    func setFailWrites(_ fail: Bool) { failWrites = fail }
    /// Only the library's own records fail (presets, refined stocks).
    private var failSharedWrites = false
    func setFailSharedWrites(_ fail: Bool) { failSharedWrites = fail }
    /// Only measurement files fail (an upload blip while the rest goes through).
    private var failMeasurementFiles = false
    func setFailMeasurementFiles(_ fail: Bool) { failMeasurementFiles = fail }
    /// Reads of measurement files fail (offline).
    private var failMeasurementReads = false
    func setFailMeasurementReads(_ fail: Bool) { failMeasurementReads = fail }
    func hold() { holding = true }
    func release() {
        holding = false
        held.forEach { $0.resume() }
        held = []
    }
    /// Returns once a write is held.
    func waitForHeldWrite() async {
        if !held.isEmpty { return }
        await withCheckedContinuation { heldWatchers.append($0) }
    }
    /// Shared-preview reads wait until `releaseReads` (a slow download).
    private var holdingReads = false
    private var heldReads: [CheckedContinuation<Void, Never>] = []
    private var readWatchers: [CheckedContinuation<Void, Never>] = []
    func holdReads() { holdingReads = true }
    func releaseReads() {
        holdingReads = false
        heldReads.forEach { $0.resume() }
        heldReads = []
    }
    /// Returns once a read is held.
    func waitForHeldRead() async {
        if !heldReads.isEmpty { return }
        await withCheckedContinuation { readWatchers.append($0) }
    }

    /// The next `changes()` reports these as well.
    func replay(_ libraryPhotos: [StoredPhoto]) { replayed = libraryPhotos }

    private func gate() async throws {
        if failWrites { throw CocoaError(.fileWriteNoPermission) }
        guard holding else { return }
        await withCheckedContinuation {
            held.append($0)
            heldWatchers.forEach { $0.resume() }
            heldWatchers = []
        }
    }

    func claim(key: String, name: String, date: Date, fileExtension: String) async throws -> StoreClaim {
        try await base.claim(key: key, name: name, date: date, fileExtension: fileExtension)
    }

    func changes() async throws -> StoreChanges {
        var changes = try await base.changes()
        changes.changed += replayed
        replayed = []
        return changes
    }

    func read(_ record: RecordName, of item: LibraryPhotoItem) async throws -> Data? {
        try await base.read(record, of: item)
    }

    func write(_ data: Data, as record: RecordName, of item: LibraryPhotoItem) async throws {
        try await gate()
        try await base.write(data, as: record, of: item)
    }

    func putOriginal(_ file: URL, named fileName: String, of item: LibraryPhotoItem) async throws {
        try await gate()
        try await base.putOriginal(file, named: fileName, of: item)
    }

    func originalState(named fileName: String, of item: LibraryPhotoItem) async -> OriginalState {
        await base.originalState(named: fileName, of: item)
    }

    func originalURL(named fileName: String, of item: LibraryPhotoItem) async -> URL? {
        await base.originalURL(named: fileName, of: item)
    }

    func readPreview(of item: LibraryPhotoItem) async throws -> Data? {
        if holdingReads {
            await withCheckedContinuation {
                heldReads.append($0)
                readWatchers.forEach { $0.resume() }
                readWatchers = []
            }
        }
        return try await base.readPreview(of: item)
    }

    func putSmallPreview(_ data: Data, of item: LibraryPhotoItem) async throws {
        try await gate()
        try await base.putSmallPreview(data, of: item)
    }

    private(set) var smallPreviewReads = 0

    func readSmallPreview(of item: LibraryPhotoItem) async throws -> Data? {
        smallPreviewReads += 1
        return try await base.readSmallPreview(of: item)
    }

    func putVariantPreview(_ data: Data, variant: UUID, version: String, of item: LibraryPhotoItem) async throws {
        try await gate()
        try await base.putVariantPreview(data, variant: variant, version: version, of: item)
    }

    private(set) var variantPreviewReads = 0

    func readVariantPreview(variant: UUID, version: String, of item: LibraryPhotoItem) async throws -> Data? {
        variantPreviewReads += 1
        return try await base.readVariantPreview(variant: variant, version: version, of: item)
    }

    func putPreview(_ data: Data, of item: LibraryPhotoItem) async throws {
        try await gate()
        try await base.putPreview(data, of: item)
    }

    func putMeasurementFile(_ data: Data, named name: String, of item: LibraryPhotoItem) async throws {
        try await gate()
        if failMeasurementFiles { throw CocoaError(.fileWriteNoPermission) }
        try await base.putMeasurementFile(data, named: name, of: item)
    }

    func readMeasurementFile(named name: String, of item: LibraryPhotoItem) async throws -> Data? {
        if failMeasurementReads { throw URLError(.notConnectedToInternet) }
        return try await base.readMeasurementFile(named: name, of: item)
    }

    func remove(_ item: LibraryPhotoItem) async throws {
        try await gate()
        try await base.remove(item)
    }

    func readShared(_ record: SharedRecord) async throws -> Data? {
        try await base.readShared(record)
    }

    func writeShared(_ data: Data, as record: SharedRecord) async throws {
        try await gate()
        if failSharedWrites { throw CocoaError(.fileWriteNoPermission) }
        try await base.writeShared(data, as: record)
    }

    func saveState() async throws { try await base.saveState() }
    func forgetReads() async throws { try await base.forgetReads() }
    func forgetSharedReads() async throws { try await base.forgetSharedReads() }
}
