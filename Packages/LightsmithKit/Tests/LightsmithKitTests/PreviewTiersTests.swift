@testable import LightsmithKit
import ImageIO
import os
import XCTest

/// A preview's file for tests: a tiny real picture, the same bytes for the same `label`, so a
/// library can make its small preview from it.
func previewBytes(_ label: String) -> Data {
    previewCache.withLock { cache in
        if let data = cache[label] { return data }
        let grey = CGFloat(label.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xFF }) / 255
        let context = CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(gray: grey, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
        let data = LibraryKeeping.heic(context.makeImage()!)!
        cache[label] = data
        return data
    }
}

private let previewCache = OSAllocatedUnfairLock(initialState: [String: Data]())

/// The phone's two sizes of preview (`PreviewTiers`): a small one of every photo, full ones only
/// for photos looked at in the gallery, under a cap.
extension LibraryOutboxTests {
    func tiered(_ name: String, fullBytes: Int64 = 100 << 20) throws -> LightsmithLibrary {
        try tieredWithGate(name, fullBytes: fullBytes).0
    }

    /// A phone-style library (`PreviewTiers.capped`, or `fullBytes`) and its store's gate.
    func tieredWithGate(_ name: String, fullBytes: Int64 = 100 << 20) throws -> (LightsmithLibrary, GatedStore) {
        let gate = GatedStore(store.device())
        let library = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("\(name)-catalog"),
                                            device: DeviceID(name: name), tiers: PreviewTiers(fullBytes: fullBytes), now: clock.read)
        return (library, gate)
    }

    /// A full preview's HEIC, 1920 × 1280, of one grey.
    func fullPreviewData(_ grey: CGFloat = 0.5) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1920, height: 1280, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: grey, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1920, height: 1280))
        return try XCTUnwrap(LibraryKeeping.heic(try XCTUnwrap(context.makeImage())))
    }

    func longSide(_ url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return max(w, h)
    }

    /// Keeps photo `n` on a Mac-style library, with its shared preview.
    func keptWithPreview(_ n: Int, on mac: LightsmithLibrary) async throws -> VariantRef {
        let request = try keepRequest(n)
        let item = try await mac.keep(request)
        let ref = VariantRef(key: request.key, id: item.mainVariant)
        try await mac.storePreview(try fullPreviewData(), for: ref)
        return ref
    }

    func testThePhoneKeepsASmallPreviewOfEveryPhotoAndAFullOneOnlyWhenLookedAt() async throws {
        let (mac, _) = try library("MacBook")
        let ref = try await keptWithPreview(1, on: mac)
        let fileExists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        XCTAssertTrue(fileExists(mac.fullPreviewURL(for: ref)), "the Mac keeps every full one")
        XCTAssertEqual(longSide(mac.previewURL(for: ref)), 640, "and a small one, as every device")

        let (phone, gate) = try tieredWithGate("iPhone")
        try await phone.reconcile()
        let missing = await phone.missingPreviews()
        XCTAssertEqual(missing, [ref.key])
        let fetched = await phone.fetchSharedPreview(of: ref.key)
        XCTAssertTrue(fetched)
        let smallReads = await gate.smallPreviewReads
        XCTAssertEqual(smallReads, 1, "the store's small copy, not the full one")
        XCTAssertEqual(longSide(phone.previewURL(for: ref)), 640)
        XCTAssertFalse(fileExists(phone.fullPreviewURL(for: ref)), "no full one until the gallery asks")
        let after = await phone.missingPreviews()
        XCTAssertEqual(after, [])

        let full = await phone.fullPreview(for: ref)
        XCTAssertEqual(full, phone.fullPreviewURL(for: ref))
        XCTAssertEqual(full.flatMap(longSide), 1920)
    }

    func testFullPreviewsStayUnderTheirCapTheLeastRecentlyUsedGoing() async throws {
        let (mac, _) = try library("MacBook")
        let refs = [try await keptWithPreview(1, on: mac), try await keptWithPreview(2, on: mac), try await keptWithPreview(3, on: mac)]
        let size = Int64(try fullPreviewData().count)
        let phone = try tiered("iPhone", fullBytes: 2 * size)
        try await phone.reconcile()
        let fileExists = { (ref: VariantRef) in FileManager.default.fileExists(atPath: phone.fullPreviewURL(for: ref).path) }

        _ = await phone.fullPreview(for: refs[0])
        clock.advance(1)
        _ = await phone.fullPreview(for: refs[1])
        clock.advance(1)
        _ = await phone.fullPreview(for: refs[0])   // looked at again: now the newest
        clock.advance(1)
        _ = await phone.fullPreview(for: refs[2])
        XCTAssertTrue(fileExists(refs[0]))
        XCTAssertFalse(fileExists(refs[1]), "the least recently used went")
        XCTAssertTrue(fileExists(refs[2]))
    }

    func testAFetchedPreviewRemovesAnOlderFullOneAndOneMadeHereKeepsItsOwn() async throws {
        let (mac, _) = try library("MacBook")
        let ref = try await keptWithPreview(1, on: mac)
        let phone = try tiered("iPhone")
        try await phone.reconcile()
        _ = await phone.fullPreview(for: ref)
        let small = try Data(contentsOf: phone.previewURL(for: ref))

        // Edited on the Mac: its new shared preview arrives.
        clock.advance(1)
        try await mac.updateVariant(ref.id, of: ref.key, settings: exposure(0.5))
        try await mac.storePreview(try fullPreviewData(0.9), for: ref)
        try await phone.reconcile()
        _ = await phone.fetchSharedPreview(of: ref.key)
        XCTAssertFalse(FileManager.default.fileExists(atPath: phone.fullPreviewURL(for: ref).path),
                       "the old full preview never shows over the new small one")
        XCTAssertNotEqual(try Data(contentsOf: phone.previewURL(for: ref)), small)

        // Made here (the editor, a render in the background): its full one stays, as nothing
        // else may have it yet.
        try await phone.storePreview(try fullPreviewData(0.2), for: ref)
        XCTAssertTrue(FileManager.default.fileExists(atPath: phone.fullPreviewURL(for: ref).path))
    }

    func testAPreviewBegunEarlierNeverReplacesOneStoredSince() async throws {
        let (phone, _) = try library("iPhone")
        let ref = try await keptWithPreview(1, on: phone)
        let gate = GatedStore(store.device())
        let mac = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("MacBook-catalog"),
                                        device: DeviceID(name: "MacBook"), now: clock.read)
        try await mac.reconcile()
        // The shared preview downloads slowly; meanwhile the Mac renders its own.
        await gate.holdReads()
        let fetch = Task { await mac.fetchSharedPreview(of: ref.key) }
        await gate.waitForHeldRead()
        let mine = try fullPreviewData(0.8)
        try await mac.storePreview(mine, for: ref, share: false)
        await gate.releaseReads()
        let fetched = await fetch.value
        XCTAssertFalse(fetched)
        XCTAssertEqual(try Data(contentsOf: mac.fullPreviewURL(for: ref)), mine, "the one stored since stays")
    }

    func testAnOlderLibraryGetsSmallPreviewsMadeFromItsFullOnes() async throws {
        let (mac, _) = try library("MacBook")
        let ref = try await keptWithPreview(1, on: mac)
        let (before, _) = try library("iPhone")
        try await before.reconcile()
        _ = await before.fetchSharedPreview(of: ref.key)
        XCTAssertTrue(FileManager.default.fileExists(atPath: before.fullPreviewURL(for: ref).path))
        // From before small previews: only the full one.
        try FileManager.default.removeItem(at: before.previewURL(for: ref))

        let phone = try tiered("iPhone")
        let missing = await phone.missingPreviews()
        XCTAssertEqual(missing, [ref.key], "the small one isn't there yet")
        let made = await phone.makeSmallPreviews()
        XCTAssertEqual(made, 1)
        XCTAssertEqual(longSide(phone.previewURL(for: ref)), 640)
        let after = await phone.missingPreviews()
        XCTAssertEqual(after, [])
        let again = await phone.makeSmallPreviews()
        XCTAssertEqual(again, 0)
    }

    func testASharedPreviewThePhoneLostIsMadeOnTheMac() async throws {
        let gate = GatedStore(store.device())
        let phone = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("iPhone-catalog"),
                                          device: DeviceID(name: "iPhone"), tiers: .capped, now: clock.read)
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        let ref = VariantRef(key: request.key, id: item.mainVariant)
        // The send fails and its outbox entry is lost.
        await gate.setFailWrites(true)
        try await phone.storePreview(try fullPreviewData(), for: ref)
        await phone.dropAllOutboxForTests()
        await gate.setFailWrites(false)
        // Made here, so its full preview is kept, but here it has gone past the cap since.
        try FileManager.default.removeItem(at: phone.fullPreviewURL(for: ref))

        let sent = await phone.sendMissingSharedPreviews()
        XCTAssertEqual(sent, 0, "no full preview here to send")
        let phoneDue = await phone.previewlessPhotos()
        XCTAssertEqual(phoneDue, [], "the phone doesn't download the original for it")
        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let macDue = await mac.previewlessPhotos()
        XCTAssertEqual(macDue, [request.key], "the Mac has none, so makes it")
    }

    func testAPreviewThePhoneMadeIsSentAgainAfterALostSend() async throws {
        let gate = GatedStore(store.device())
        let phone = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("iPhone-catalog"),
                                          device: DeviceID(name: "iPhone"), tiers: .capped, now: clock.read)
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        await gate.setFailWrites(true)
        try await phone.storePreview(try fullPreviewData(), for: VariantRef(key: request.key, id: item.mainVariant))
        await phone.dropAllOutboxForTests()
        await gate.setFailWrites(false)
        let sent = await phone.sendMissingSharedPreviews()
        XCTAssertEqual(sent, 1, "its full preview is still here")
    }

    func testTheGalleryNeverShowsASharedPreviewOlderThanTheOneMadeHere() async throws {
        let (mac, _) = try library("MacBook")
        let ref = try await keptWithPreview(1, on: mac)
        let gate = GatedStore(store.device())
        let phone = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("iPhone-catalog"),
                                          device: DeviceID(name: "iPhone"), tiers: .capped, now: clock.read)
        try await phone.reconcile()
        _ = await phone.fetchSharedPreview(of: ref.key)
        // Edited here and its preview made, still to go up (offline): the store's are older.
        await gate.setFailWrites(true)
        _ = try? await phone.updateVariant(ref.id, of: ref.key, settings: exposure(0.5))
        let mine = try fullPreviewData(0.2)
        try await phone.storePreview(mine, for: ref)
        let kept = await phone.fullPreview(for: ref)
        XCTAssertEqual(kept.flatMap { try? Data(contentsOf: $0) }, mine, "made here: its own")
        // Gone past the cap since: the store's older one isn't taken instead.
        try FileManager.default.removeItem(at: phone.fullPreviewURL(for: ref))
        let full = await phone.fullPreview(for: ref)
        XCTAssertNil(full, "the small one made here stands in")
    }

    func testPhotosSharedBeforeSmallPreviewsGetThemFromTheMac() async throws {
        // Shared before small previews were: the store has the full one only.
        let (old, _) = try library("Old")
        let request = try keepRequest(1)
        let item = try await old.keep(request)
        let ref = VariantRef(key: request.key, id: item.mainVariant)
        let found = await old.item(request.key)
        let kept = try XCTUnwrap(found)
        try await store.device().putPreview(try fullPreviewData(), of: kept)

        let (phone, gate) = try tieredWithGate("iPhone")
        try await phone.reconcile()
        let phoneSent = await phone.sendMissingSmallPreviews()
        XCTAssertEqual(phoneSent, 0, "the phone never spends its data on it")
        _ = await phone.fetchSharedPreview(of: request.key)
        XCTAssertEqual(longSide(phone.previewURL(for: ref)), 640, "made here from the full one meanwhile")

        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        await mac.renderDuePreviews(with: StubRenderer())   // its preview here, as it is
        let sent = await mac.sendMissingSmallPreviews()
        XCTAssertEqual(sent, 1)
        let again = await mac.sendMissingSmallPreviews()
        XCTAssertEqual(again, 0, "sent once")

        try FileManager.default.removeItem(at: phone.previewURL(for: ref))
        try await phone.reconcile()
        _ = await phone.fetchSharedPreview(of: request.key)
        let smallReads = await gate.smallPreviewReads
        XCTAssertEqual(smallReads, 1, "now the store's small copy")
        XCTAssertEqual(try Data(contentsOf: phone.previewURL(for: ref)), try Data(contentsOf: mac.previewURL(for: ref)))
    }
}
