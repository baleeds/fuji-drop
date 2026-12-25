import GRDB
@testable import LightsmithKit
import XCTest

/// The index (`PhotoAnalysis`, `LibraryIndexer`) and the filters it answers (`LibraryFilter`).
final class LibraryIndexTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryIndexTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: Which row wins

    func testARowForTheCurrentEditWinsThenVersionThenSizeThenDate() {
        let base = analysis("a", change: "now", pixels: 640, at: 10)
        XCTAssertTrue(base.isBetter(than: analysis("a", change: "before", pixels: 1920, at: 20), currentChange: "now"),
                      "the current edit beats a bigger, newer row of an older edit")
        var newer = base
        newer.version = PhotoAnalysis.currentVersion + 1
        XCTAssertTrue(newer.isBetter(than: analysis("a", change: "now", pixels: 1920, at: 20), currentChange: "now"))
        XCTAssertTrue(analysis("a", change: "now", pixels: 1920, at: 5).isBetter(than: base, currentChange: "now"),
                      "within a version, the bigger preview")
        XCTAssertFalse(analysis("a", change: "now", pixels: 640, at: 5).isBetter(than: base, currentChange: "now"))
        XCTAssertTrue(analysis("a", change: "now", pixels: 640, at: 11).isBetter(than: base, currentChange: "now"))
    }

    func testEachDeviceKeepsItsRowAndReadersTakeTheBest() async throws {
        let phone = try library("iPhone")
        let item = try await phone.keep(try keepRequest(1))
        await phone.updateMirror()
        let change = try XCTUnwrap(phone.mirroredPhotos()[item.key]?.main?.change)
        func dog() throws -> Set<String>? {
            var filter = LibraryFilter()
            filter.keywords = ["dog"]
            return try phone.database.keys(matching: filter)
        }

        try phone.database.write(analysis(item.key, change: change, pixels: 1920, at: 10, device: "Mac", keywords: ["beach": 0.9]))
        try phone.database.write(analysis(item.key, change: change, pixels: 640, at: 20, device: "iPhone", keywords: ["dog": 0.9]))
        XCTAssertEqual(try phone.database.analysis(of: item.key)?.device, "Mac", "the bigger preview's row is read")
        XCTAssertEqual(try phone.database.analysis(of: item.key, by: "iPhone")?.previewPixels, 640, "each device keeps its own")
        XCTAssertEqual(try dog(), [], "filters read the best row's keywords")

        // The Mac's row is of an older edit: the iPhone's, of the current one, is read.
        try phone.database.write(analysis(item.key, change: "before", pixels: 1920, at: 30, device: "Mac", keywords: ["beach": 0.9]))
        XCTAssertEqual(try phone.database.analysis(of: item.key)?.device, "iPhone")
        XCTAssertEqual(try dog(), [item.key])
    }

    // MARK: Due and measured

    func testDuePhotosAndTheIndexerMeasuresThem() async throws {
        let mac = try library("Mac")
        let device = mac.device.id.uuidString
        var keys: [String] = []
        for n in 1...3 {
            let item = try await mac.keep(try keepRequest(n))
            try await mac.storePreview(previewBytes("p\(n)"), for: VariantRef(key: item.key, id: item.mainVariant))
            keys.append(item.key)
        }
        await mac.updateMirror()
        func due() throws -> [String] { try mac.database.dueAnalyses(limit: 10, device: device, pixels: 1920).map(\.key) }
        XCTAssertEqual(try due().count, 3)
        XCTAssertEqual(try mac.database.indexProgress().done, 0)

        // Another device's rows: a full preview's will do, a small one's won't.
        let photos = try mac.mirroredPhotos()
        try mac.database.write(analysis(keys[1], change: photos[keys[1]]!.main!.change, pixels: 1920, at: 1, device: "iPhone"))
        try mac.database.write(analysis(keys[2], change: photos[keys[2]]!.main!.change, pixels: 640, at: 1, device: "iPhone"))
        XCTAssertEqual(Set(try due()), [keys[0], keys[2]])
        XCTAssertEqual(try mac.database.indexProgress().done, 2)

        // A print made with another revision can't be compared, so the row doesn't count.
        var older = analysis(keys[1], change: photos[keys[1]]!.main!.change, pixels: 1920, at: 1, device: "iPhone")
        older.print = Data([1])
        older.printRevision = FeaturePrinter.revision - 1
        try mac.database.write(older)
        XCTAssertEqual(Set(try due()), Set(keys))
        XCTAssertEqual(try mac.database.indexProgress().done, 1)
        older.printRevision = FeaturePrinter.revision
        try mac.database.write(older)
        XCTAssertEqual(Set(try due()), [keys[0], keys[2]])

        let indexer = await LibraryIndexer()
        await indexer.setAllowed(true)
        await indexer.open(mac)
        try await waitFor { await indexer.done == 3 && !indexer.running }
        XCTAssertEqual(try due(), [], "a row of its own, whatever its size, isn't measured again")
        let measured = try XCTUnwrap(mac.database.analysis(of: keys[0]))
        XCTAssertEqual(measured.previewPixels, 48)
        XCTAssertEqual(measured.device, device)
        XCTAssertEqual(measured.faceCount, 0)
        XCTAssertGreaterThan(measured.brightness, 0)
        XCTAssertEqual(try mac.database.analysis(of: keys[2], by: device)?.previewPixels, 48)

        // An edit makes the row out of date.
        clock.advance(1)
        var settings = EditSettings()
        settings.exposure = 0.5
        let main = try await mac.item(keys[0])!.mainVariant
        try await mac.updateVariant(main, of: keys[0], settings: settings)
        await mac.updateMirror()
        XCTAssertEqual(try due(), [keys[0]])
        XCTAssertEqual(try mac.database.indexProgress().done, 2)

        // One that can't be measured waits until it changes.
        let edited = try mac.mirroredPhotos()[keys[0]]!.main!.change
        try mac.database.recordFailure(keys[0], change: edited)
        XCTAssertEqual(try due(), [])
        clock.advance(1)
        settings.exposure = 0.7
        try await mac.updateVariant(main, of: keys[0], settings: settings)
        await mac.updateMirror()
        XCTAssertEqual(try due(), [keys[0]])
    }

    /// Culling's measurements are the first row, and stand in for measuring them again.
    func testASeedIsTheFirstRowAndItsScoreIsUsed() async throws {
        let mac = try library("Mac")
        let device = mac.device.id.uuidString
        let item = try await mac.keep(try keepRequest(1))
        try await mac.storePreview(previewBytes("p1"), for: VariantRef(key: item.key, id: item.mainVariant))
        await mac.updateMirror()
        let change = try XCTUnwrap(mac.mirroredPhotos()[item.key]?.main?.change)
        var score = ShotScore(sharpness: 0.7)
        score.aesthetics = 0.4
        try mac.database.write(XCTUnwrap(PhotoAnalysis.seed(key: item.key, change: change, device: device, score: score, print: nil)))
        XCTAssertEqual(try mac.database.dueAnalyses(limit: 10, device: device, pixels: 1920).count, 1, "a seed is still to measure")
        var filter = LibraryFilter()
        filter.quality = .good
        XCTAssertEqual(try mac.database.keys(matching: filter), [item.key], "filters use it meanwhile")

        let indexer = await LibraryIndexer()
        await indexer.setAllowed(true)
        await indexer.open(mac)
        try await waitFor { await indexer.done == 1 && !indexer.running }
        let row = try XCTUnwrap(mac.database.analysis(of: item.key))
        XCTAssertEqual(row.version, PhotoAnalysis.currentVersion)
        XCTAssertEqual(row.sharpness, 0.7, "the seed's score, not measured again")
    }

    // MARK: Filters

    func testFiltersByCameraKeywordQualityAndEdits() async throws {
        let phone = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1))
        let b = try await phone.keep(try keepRequest(2))
        let c = try await phone.keep(try keepRequest(3))
        await phone.updateMirror()
        let photos = try phone.mirroredPhotos()
        func change(_ key: String) -> String { photos[key]!.main!.change }
        try phone.database.write(analysis(a.key, change: change(a.key), pixels: 640, at: 1, keywords: ["shore": 0.8], aesthetics: 0.5))
        try phone.database.write(analysis(b.key, change: change(b.key), pixels: 640, at: 1, keywords: ["dog": 0.9], aesthetics: -0.2,
                                          faces: 2))
        // c has no row yet.

        func keys(_ change: (inout LibraryFilter) -> Void) throws -> Set<String>? {
            var filter = LibraryFilter()
            change(&filter)
            return try phone.database.keys(matching: filter)
        }
        XCTAssertNil(try keys { _ in })
        XCTAssertEqual(try keys { $0.keywords = ["beach"] }, [a.key], "beach finds shore")
        XCTAssertEqual(try keys { $0.keywords = ["Dog"] }, [b.key])
        XCTAssertEqual(try keys { $0.quality = .good }, [a.key])
        XCTAssertEqual(try keys { $0.faces = .with }, [b.key])
        XCTAssertEqual(try keys { $0.faces = .without }, [a.key], "photos not measured yet don't match index filters")
        XCTAssertEqual(try keys { $0.edited = .unedited }, [a.key, b.key, c.key])
        XCTAssertEqual(try keys { $0.cameras = ["X-T1"] }, [], "no camera details recorded")
        XCTAssertEqual(try keys { $0.to = clock.now.addingTimeInterval(-86400 * 2) }, [])
        XCTAssertEqual(try keys { $0.from = clock.now.addingTimeInterval(-86400) }, [a.key, b.key, c.key])

        let facets = try phone.database.facets()
        XCTAssertEqual(Set(facets.keywords.map(\.value)), ["shore", "dog"])
        XCTAssertEqual(LibraryKeywords.name("water_body"), "Water Body")

        let listing = LibraryListing(libraryPhotos: photos)
        let filtered = try keys { $0.keywords = ["dog"] }
        XCTAssertEqual(listing.days(matching: LibraryQuery(), filtered: filtered).flatMap(\.libraryPhotos), [b.key])
    }

    /// Edit state from the records (step 6): Auto only or by hand, masks, Auto Miss, variants.
    func testFiltersByEditState() async throws {
        let phone = try library("iPhone")
        let plain = try await phone.keep(try keepRequest(1))
        let auto = try await phone.keep(try keepRequest(2))
        let hand = try await phone.keep(try keepRequest(3))
        var autoSettings = EditSettings()
        autoSettings.exposure = 0.4
        clock.advance(1)
        try await phone.updateVariant(auto.mainVariant, of: auto.key, settings: autoSettings, auto: .some(autoSettings))
        var handSettings = autoSettings
        handSettings.contrast = 0.2
        handSettings.layers.append(Mask(id: UUID(), mask: AutoMaskRef(.sky), adjustments: .init(temperature: 0.3)))
        let miss = AutoMiss(auto: autoSettings, fixed: handSettings, counted: [], note: "", marked: clock.now, app: "test")
        try await phone.updateVariant(hand.mainVariant, of: hand.key, settings: handSettings, auto: .some(autoSettings),
                                      autoMiss: .some(miss))
        try await phone.createVariant(of: plain.key, name: "B&W", settings: EditSettings())
        await phone.updateMirror()

        func keys(_ change: (inout LibraryFilter) -> Void) throws -> Set<String>? {
            var filter = LibraryFilter()
            change(&filter)
            return try phone.database.keys(matching: filter)
        }
        XCTAssertEqual(try keys { $0.edited = .autoOnly }, [auto.key])
        XCTAssertEqual(try keys { $0.edited = .byHand }, [hand.key])
        XCTAssertEqual(try keys { $0.edited = .edited }, [auto.key, hand.key])
        XCTAssertEqual(try keys { $0.hasMasks = true }, [hand.key])
        XCTAssertEqual(try keys { $0.autoMissed = true }, [hand.key])
        XCTAssertEqual(try keys { $0.hasVariants = true }, [plain.key])
    }

    /// More Like This (step 6): the nearest photos by feature print, the photo itself first.
    func testMoreLikeThisRanksByFeaturePrint() async throws {
        let phone = try library("iPhone")
        let items = [try await phone.keep(try keepRequest(1)), try await phone.keep(try keepRequest(2)),
                     try await phone.keep(try keepRequest(3)), try await phone.keep(try keepRequest(4))]
        await phone.updateMirror()
        let photos = try phone.mirroredPhotos()
        // Two near-alike pictures, one unlike them; the fourth photo isn't measured.
        let pictures = [try picture(red: 0.8, split: 32), try picture(red: 0.78, split: 34), try picture(red: 0.1, split: 8, checks: true)]
        for (item, image) in zip(items, pictures) {
            let print = try FeaturePrinter.featurePrint(of: image)
            var row = analysis(item.key, change: photos[item.key]!.main!.change, pixels: 640, at: 1)
            row.printRevision = print.revision
            row.print = print.archived()
            try phone.database.write(row)
        }
        let all = try await phone.database.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT key, device, analysedAt FROM best").reduce(into: [String: LibraryDatabase.PrintSource]()) {
                $0[$1[0]] = LibraryDatabase.PrintSource(device: $1[1], analysedAt: $1[2])
            }
        }
        let nearest = try await phone.database.pool.read { try phone.database.nearest(to: items[0].key, among: all, limit: 2, $0) }
        XCTAssertEqual(nearest, [items[0].key, items[1].key])
        // Again: from the decoded prints kept since.
        let again = try await phone.database.pool.read { try phone.database.nearest(to: items[0].key, among: all, limit: 3, $0) }
        XCTAssertEqual(again, [items[0].key, items[1].key, items[2].key])

        var filter = LibraryFilter()
        filter.similar = items[0].key
        XCTAssertEqual(try phone.database.keys(matching: filter), Set(items.prefix(3).map(\.key)), "not the unmeasured photo")
        // Shown as one group, closest first rather than by date.
        let matches = try XCTUnwrap(try phone.database.matches(filter))
        let ranked = items.prefix(3).map(\.key)
        XCTAssertEqual(matches.ranked, ranked)
        let shown = LibraryListing(libraryPhotos: photos).days(matching: LibraryQuery(), filtered: matches.keys,
                                                               ranked: matches.ranked, samples: 2)
        XCTAssertEqual(shown.map(\.id), [LibraryListing.similarDayID])
        XCTAssertEqual(shown.first?.libraryPhotos, ranked)
        XCTAssertEqual(shown.first?.sampleIDs, Array(ranked.prefix(2)))
        XCTAssertEqual(shown.first?.title, "Like \(photos[items[0].key]!.name)")
        // From the last-taken photo: it comes first, though by date it would be last.
        filter.similar = items[2].key
        let fromLast = try XCTUnwrap(try phone.database.matches(filter)?.ranked)
        XCTAssertEqual(fromLast.first, items[2].key)
        XCTAssertEqual(LibraryListing(libraryPhotos: photos).days(matching: LibraryQuery(), filtered: Set(fromLast), ranked: fromLast)
                        .first?.libraryPhotos, fromLast)
        filter.similar = items[0].key
        filter.similar = items[3].key
        XCTAssertEqual(try phone.database.keys(matching: filter), [], "unmeasured: the index filter leaves it out too")
    }

    private func picture(red: CGFloat, split: Int, checks: Bool = false) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1 - red, green: 0.9, blue: red, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        ctx.setFillColor(CGColor(red: red, green: 0.2, blue: 0.1, alpha: 1))
        if checks {
            for x in stride(from: 0, to: 64, by: split) {
                for y in stride(from: 0, to: 64, by: split) where (x / split + y / split) % 2 == 0 {
                    ctx.fill(CGRect(x: x, y: y, width: split, height: split))
                }
            }
        } else {
            ctx.fill(CGRect(x: 0, y: 0, width: split, height: 64))
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    /// The feed answers its filters, and asks again after any change (an edit: Edited) and as
    /// the index is written.
    @MainActor
    func testTheFeedFiltersAndFollowsChanges() async throws {
        let phone = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1))
        let b = try await phone.keep(try keepRequest(2))
        let feed = LibraryFeed()
        feed.open(phone)
        try await waitFor { feed.loaded && !feed.updating }
        feed.filter.edited = .edited
        try await waitFor { feed.filtered == [] }

        clock.advance(1)
        var settings = EditSettings()
        settings.exposure = 0.5
        try await phone.updateVariant(a.mainVariant, of: a.key, settings: settings)
        feed.changed()
        try await waitFor { feed.filtered == [a.key] }

        feed.filter = LibraryFilter()
        feed.filter.faces = .with
        try await waitFor { feed.filtered == [] }
        let change = try XCTUnwrap(phone.mirroredPhotos()[b.key]?.main?.change)
        try phone.database.write(analysis(b.key, change: change, pixels: 640, at: 1, faces: 1))
        feed.indexChanged()
        try await waitFor { feed.filtered == [b.key] }
        XCTAssertEqual(feed.lastChange.refiltered, true)
    }

    // MARK: Sync

    /// A device's rows go out as its month files, and the other device takes them in.
    func testRowsTravelAsMonthFiles() async throws {
        let mac = try library("Mac"), phone = try library("iPhone")
        let item = try await mac.keep(try keepRequest(1))
        await mac.updateMirror()
        let change = try XCTUnwrap(mac.mirroredPhotos()[item.key]?.main?.change)
        let macID = mac.device.id.uuidString
        try mac.database.write(analysis(item.key, change: change, pixels: 1920, at: 10, device: macID, keywords: ["dog": 0.9]))
        XCTAssertEqual(try mac.database.indexMonthsToSend().count, 1)

        try await mac.reconcile()
        XCTAssertEqual(try mac.database.indexMonthsToSend().count, 0, "sent")
        // A change that leaves the rows as they were sends nothing.
        clock.advance(1)
        try await mac.storePreview(previewBytes("again"), for: VariantRef(key: item.key, id: item.mainVariant))
        await mac.updateMirror()
        XCTAssertEqual(try mac.database.indexMonthsToSend().count, 0)
        let report = try await phone.reconcile()
        XCTAssertEqual(report.indexRowsRead, 1)
        await phone.updateMirror()
        let row = try XCTUnwrap(phone.database.analysis(of: item.key))
        XCTAssertEqual(row.device, macID)
        XCTAssertEqual(row.keywords, ["dog": 0.9])
        var filter = LibraryFilter()
        filter.keywords = ["dog"]
        XCTAssertEqual(try phone.database.keys(matching: filter), [item.key])
        XCTAssertEqual(try phone.database.dueAnalyses(limit: 10, device: phone.device.id.uuidString, pixels: 640).count, 0,
                       "the Mac's full-preview row will do for the iPhone")

        // Deleted on the Mac: the photo and what the index knew of it go on both.
        try await mac.deletePhoto(item.key)
        await mac.updateMirror()
        XCTAssertNil(try mac.database.analysis(of: item.key))
        try await mac.reconcile()
        try await phone.reconcile()
        await phone.updateMirror()
        XCTAssertNil(try phone.database.analysis(of: item.key))
    }

    /// A file read again drops the photos it no longer holds; a newer file elsewhere keeps them.
    func testAFileReadAgainDropsWhatItNoLongerHolds() throws {
        let phone = try library("iPhone")
        let mac = UUID()
        func file(_ month: String, _ keys: [String]) throws -> Data {
            try IndexMonthFile.encoder().encode(IndexMonthFile(rows: keys.map {
                analysis($0, change: "c", pixels: 1920, at: 1, device: mac.uuidString)
            }))
        }
        XCTAssertEqual(try phone.database.adoptIndexMonth(file("2026-03", ["a", "b"]), device: mac, month: "2026-03"), 2)
        // b moved to April, read first; then March without it.
        try phone.database.adoptIndexMonth(file("2026-04", ["b"]), device: mac, month: "2026-04")
        XCTAssertEqual(try phone.database.adoptIndexMonth(file("2026-03", ["a"]), device: mac, month: "2026-03"), 0)
        XCTAssertNotNil(try phone.database.analysis(of: "b", by: mac.uuidString), "still in April's file")
        try phone.database.adoptIndexMonth(file("2026-03", []), device: mac, month: "2026-03")
        XCTAssertNil(try phone.database.analysis(of: "a", by: mac.uuidString))
        XCTAssertNil(try phone.database.adoptIndexMonth(Data("{}".utf8), device: mac, month: "2026-03"), "unreadable")
    }

    /// A database lost: the store reports everything again, the other device's rows come back
    /// and so do this device's own (from its files).
    func testALostDatabaseGetsTheRowsBack() async throws {
        let mac = try library("Mac"), phone = try library("iPhone")
        let item = try await mac.keep(try keepRequest(1))
        try await mac.reconcile()
        try await phone.reconcile()
        await mac.updateMirror()
        await phone.updateMirror()
        let change = try XCTUnwrap(mac.mirroredPhotos()[item.key]?.main?.change)
        let macID = mac.device.id.uuidString, phoneID = phone.device.id.uuidString
        try mac.database.write(analysis(item.key, change: change, pixels: 1920, at: 10, device: macID))
        try phone.database.write(analysis(item.key, change: change, pixels: 640, at: 10, device: phoneID))
        try await mac.reconcile()
        try await phone.reconcile()
        XCTAssertNotNil(try phone.database.analysis(of: item.key, by: macID))
        try await phone.save()

        let url = phone.database.url
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        let reopened = try LightsmithLibrary(store: store.device(), catalogDirectory: url.deletingLastPathComponent(),
                                             device: phone.device, now: clock.read)
        XCTAssertTrue(reopened.database.isNew)
        try await reopened.reconcile()
        await reopened.updateMirror()
        XCTAssertNotNil(try reopened.database.analysis(of: item.key, by: macID))
        XCTAssertNotNil(try reopened.database.analysis(of: item.key, by: phoneID), "its own, from its file")
    }

    // MARK: Helpers

    private func analysis(_ key: String, change: String, pixels: Int, at seconds: TimeInterval, device: String = "Test",
                          keywords: [String: Float] = [:], aesthetics: Float? = nil, faces: Int = 0) -> PhotoAnalysis {
        PhotoAnalysis(key: key, version: PhotoAnalysis.currentVersion, change: change, previewPixels: pixels,
                      analysedAt: Date(timeIntervalSince1970: seconds), device: device, aesthetics: aesthetics,
                      isUtility: false, sharpness: 1, faceQuality: nil, faceCount: faces, eyesOpen: nil,
                      shadowsClipped: 0, highlightsClipped: 0, brightness: 0.5, saturation: 0.2, hue: nil, light: nil,
                      keywords: keywords, printRevision: nil, print: nil)
    }

    private func waitFor(_ condition: @escaping @MainActor () async -> Bool) async throws {
        for _ in 0..<1000 where !(await condition()) { try await Task.sleep(for: .milliseconds(20)) }
        let met = await condition()
        XCTAssertTrue(met)
    }

    func library(_ name: String) throws -> LightsmithLibrary {
        try LightsmithLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("\(name)-catalog"),
                              device: DeviceID(name: name), now: clock.read)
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
