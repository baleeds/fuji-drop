import GRDB
@testable import LightsmithKit
import XCTest

/// The database's mirror of the catalog (`LibraryDatabase`, `LightsmithLibrary.updateMirror`)
/// and the feed the Library screens show (`LibraryFeed`).
final class LibraryDatabaseTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryDatabaseTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testMirrorListsWhatTheCatalogHas() async throws {
        let phone = try library("iPhone")
        var keys: [String] = []
        for n in 1...3 {
            let item = try await phone.keep(try keepRequest(n))
            keys.append(item.key)
        }
        let first = try await phone.item(keys[0])!
        try await phone.storePreview(previewBytes("one"), for: VariantRef(key: keys[0], id: first.mainVariant))
        clock.advance(1)
        _ = try await phone.duplicateVariant(first.mainVariant, of: keys[0], name: "Warm")

        let written = await phone.updateMirror(everything: true)
        XCTAssertEqual(written, Set(keys))
        let mirrored = try phone.mirroredPhotos()
        XCTAssertEqual(mirrored.count, 3)
        for key in keys { try await assertMirrors(phone, key, mirrored[key]) }
        let one = try XCTUnwrap(mirrored[keys[0]])
        XCTAssertEqual(one.variants.map(\.name), ["Auto", "Warm"])
        XCTAssertNotNil(one.main?.aspect, "the preview's shape, read when it was mirrored")
        XCTAssertEqual(one.main?.previewURL, phone.previewURL(for: VariantRef(key: keys[0], id: first.mainVariant)))

        // Nothing changed: nothing written.
        let again = await phone.updateMirror(everything: true)
        XCTAssertEqual(again, [])
    }

    func testOnlyChangedPhotosAreRewritten() async throws {
        let phone = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1))
        let b = try await phone.keep(try keepRequest(2))
        await phone.updateMirror()

        clock.advance(1)
        try await phone.updateVariant(a.mainVariant, of: a.key, name: "Renamed")
        let changed = await phone.updateMirror()
        XCTAssertEqual(changed, [a.key])
        let mirrored = try phone.mirroredPhotos([a.key])
        XCTAssertEqual(mirrored[a.key]?.main?.name, "Renamed")

        try await phone.deletePhoto(b.key)
        let removed = await phone.updateMirror()
        XCTAssertEqual(removed, [b.key])
        XCTAssertEqual(Set(try phone.mirroredPhotos().keys), [a.key])
    }

    /// A preview arriving changes the photo's row though its records didn't.
    func testAPreviewWrittenRewritesItsPhoto() async throws {
        let phone = try library("iPhone")
        let item = try await phone.keep(try keepRequest(1))
        await phone.updateMirror()
        XCTAssertNil(try phone.mirroredPhotos()[item.key]?.main?.aspect)

        try await phone.storePreview(previewBytes("edited"), for: VariantRef(key: item.key, id: item.mainVariant))
        let changed = await phone.updateMirror()
        XCTAssertEqual(changed, [item.key])
        let main = try XCTUnwrap(phone.mirroredPhotos()[item.key]?.main)
        XCTAssertEqual(main.aspect ?? 0, 1.5, accuracy: 0.01)
    }

    /// Reopened on the same catalog: the database is already up to date, so nothing is written,
    /// and one deleted (or unreadable) is made again from the catalog.
    func testReopeningWritesNothingAndALostDatabaseIsRebuilt() async throws {
        let item: LibraryPhotoItem
        let url: URL
        do {
            let phone = try library("iPhone")
            item = try await phone.keep(try keepRequest(1))
            await phone.updateMirror()
            try await phone.save()
            url = phone.database.url
        }
        do {
            let phone = try library("iPhone")
            let unchanged = await phone.updateMirror(everything: true)
            XCTAssertEqual(unchanged, [])
        }
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        try Data("not a database".utf8).write(to: url)
        // The catalog went with it: the store brings the photo back.
        let phone = try library("iPhone")
        let empty = await phone.count
        XCTAssertEqual(empty, 0)
        _ = try await phone.reconcile()
        let rebuilt = await phone.updateMirror(everything: true)
        XCTAssertEqual(rebuilt, [item.key])
        XCTAssertNotNil(try phone.mirroredPhotos()[item.key])
    }

    /// A migration that rebuilds the mirror (v5) keeps the rest of the database: the catalog
    /// and the index aren't lost with it.
    func testAMirrorRebuildKeepsTheCatalog() async throws {
        let url = temp.appendingPathComponent("old.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path)
            try LibraryDatabase.migrator.migrate(queue, upTo: "v4: catalog")
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO photo (key, name, mainVariant, originalStatus) VALUES ('k', 'DSCF1', 'v', 'here')")
                try db.execute(sql: """
                    INSERT INTO variant (id, key, position, name, change, previewVersion, previewIsStandIn, exportState, isMain, isEdited)
                    VALUES ('v', 'k', 0, 'Auto', 'c', 'p', 0, 'never', 1, 0)
                    """)
                try db.execute(sql: "INSERT INTO catalogList (kind, id) VALUES ('stored', '')")
            }
        }
        let database = try LibraryDatabase(url: url, device: "Test")
        XCTAssertFalse(database.isNew, "not deleted and made again")
        XCTAssertNotNil(try database.catalog())
        XCTAssertEqual(try database.mirrored(nil).count, 0, "the mirror is rebuilt from the catalog")
    }

    /// The catalog in the database (step 5): a save writes what changed, deletes included.
    func testCatalogKeepsChangesAndDeletes() async throws {
        let first: LibraryPhotoItem
        do {
            let phone = try library("iPhone")
            first = try await phone.keep(try keepRequest(1))
            _ = try await phone.keep(try keepRequest(2))
            try await phone.save()
            try await phone.deletePhoto(first.key)
            clock.advance(1)
            let second = try keepRequest(2).key
            let found = await phone.item(second)
            let main = try XCTUnwrap(found?.mainVariant)
            try await phone.updateVariant(main, of: second, name: "Renamed")
            try await phone.save()
        }
        let phone = try library("iPhone")
        let count = await phone.count
        XCTAssertEqual(count, 1)
        let item = await phone.item(first.key)
        XCTAssertNil(item)
        let renamed = await phone.mainVariant(of: try keepRequest(2).key)
        XCTAssertEqual(renamed?.name, "Renamed")
    }

    /// A catalog from before it moved into the database (`catalog.plist`) is taken in once,
    /// and the file goes.
    func testCatalogPlistMovesIntoTheDatabase() async throws {
        let item: LibraryPhotoItem
        let stored: LibraryDatabase.StoredCatalogRows
        do {
            let mac = try library("Mac")
            item = try await mac.keep(try keepRequest(1))
            try await mac.save()
            stored = try XCTUnwrap(try mac.database.catalog())
        }
        let decoder = PropertyListDecoder()
        let old = LightsmithLibrary.StoredCatalog(
            entries: try stored.entries.map { try decoder.decode(LightsmithLibrary.StoredEntry.self, from: $0) },
            sharedPreviewsDue: Array((stored.lists[.sharedPreviewDue] ?? [:]).keys))
        let directory = temp.appendingPathComponent("iPhone-catalog")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let plist = directory.appendingPathComponent("catalog.plist")
        try PropertyListEncoder().encode(old).write(to: plist)

        do {
            let phone = try library("iPhone")
            let known = await phone.item(item.key)
            XCTAssertEqual(known?.name, item.name)
            let due = await phone.sharedPreviewsDue
            XCTAssertEqual(due, [item.key])
            XCTAssertFalse(FileManager.default.fileExists(atPath: plist.path))
        }
        let phone = try library("iPhone")
        let count = await phone.count
        XCTAssertEqual(count, 1, "read from the database now")
    }

    /// Changes the database hadn't caught up with when the catalog was saved (the app killed in
    /// between) are rewritten when it's read again.
    func testChangesNotYetMirroredSurviveARelaunch() async throws {
        let item: LibraryPhotoItem
        do {
            let phone = try library("iPhone")
            item = try await phone.keep(try keepRequest(1))
            await phone.updateMirror()
            clock.advance(1)
            try await phone.updateVariant(item.mainVariant, of: item.key, name: "Renamed")
            try await phone.save()
        }
        let phone = try library("iPhone")
        let changed = await phone.updateMirror()
        XCTAssertEqual(changed, [item.key])
        XCTAssertEqual(try phone.mirroredPhotos()[item.key]?.main?.name, "Renamed")
    }

    /// Launch's big reads, across the cores: every item made once, whatever the chunks.
    func testParallelChunksMakesEveryItem() {
        for count in [0, 3, 255, 2_000, 11_230] {
            let made = parallelChunks(count) { indices in
                Dictionary(uniqueKeysWithValues: indices.map { ("\($0)", $0 * 2) })
            }
            XCTAssertEqual(made.count, count)
            XCTAssertEqual(made["\(count - 1)"], count > 0 ? (count - 1) * 2 : nil)
        }
    }

    func testQueriesByScope() async throws {
        let phone = try library("iPhone")
        for n in [1, 2, 13] { _ = try await phone.keep(try keepRequest(n)) }
        await phone.updateMirror()
        let photos = try phone.mirroredPhotos()
        let listing = LibraryListing(libraryPhotos: photos)
        XCTAssertEqual(listing.days(matching: LibraryQuery()).flatMap(\.libraryPhotos).count, 3)
        let day = try XCTUnwrap(listing.days.first)
        XCTAssertEqual(listing.days(matching: LibraryQuery(scope: .day(day.id))).map(\.id), [day.id])
        let date = try XCTUnwrap(day.date)
        let month = LibraryQuery.Scope.month(year: Calendar.current.component(.year, from: date),
                                             month: Calendar.current.component(.month, from: date))
        XCTAssertEqual(listing.days(matching: LibraryQuery(scope: month)).count, 1)
        XCTAssertEqual(LibraryListing.months(listing.days).map(\.days.count), [1])
    }

    @MainActor
    func testFeedTakesInChanges() async throws {
        let phone = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1))
        let feed = LibraryFeed()
        feed.open(phone)
        try await waitFor { feed.loaded && !feed.updating }
        XCTAssertEqual(Set(feed.listing.libraryPhotos.keys), [a.key])
        XCTAssertTrue(feed.lastChange.regrouped)

        let b = try await phone.keep(try keepRequest(2))
        feed.changed()
        try await waitFor { feed.listing.libraryPhotos[b.key] != nil && !feed.updating }
        XCTAssertEqual(feed.listing.days.flatMap(\.libraryPhotos).count, 2)
        XCTAssertEqual(feed.lastChange.keys, [b.key])

        // A rename changes a row, not the days.
        clock.advance(1)
        try await phone.updateVariant(a.mainVariant, of: a.key, name: "Renamed")
        feed.changed()
        try await waitFor { feed.listing.libraryPhotos[a.key]?.main?.name == "Renamed" && !feed.updating }
        XCTAssertFalse(feed.lastChange.regrouped)

        // Reopened on the saved catalog: the database's photos show, and the check finds
        // nothing to change.
        try await phone.save()
        let reopened = try library("iPhone")
        feed.open(reopened)
        try await waitFor { feed.loaded && !feed.updating }
        XCTAssertEqual(feed.listing.libraryPhotos.count, 2)

        feed.open(nil)
        XCTAssertTrue(feed.listing.libraryPhotos.isEmpty)
        XCTAssertFalse(feed.loaded)
    }

    // MARK: Helpers

    /// The mirrored photo is what the catalog itself lists (`LibraryListing.libraryPhotos(in:)`).
    private func assertMirrors(_ library: LightsmithLibrary, _ key: String, _ mirrored: LibraryListing.LibraryPhoto?,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let direct = await LibraryListing.libraryPhotos(in: library)[key]
        XCTAssertEqual(mirrored, direct, file: file, line: line)
    }

    @MainActor
    private func waitFor(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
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
