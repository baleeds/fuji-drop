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

    /// A photo whose entry doesn't read keeps its row, and is tried again next time; one whose
    /// entry reads with no live variant left loses it.
    func testAnEntryThatDoesntReadKeepsItsRow() async throws {
        let (a, b): (LibraryPhotoItem, LibraryPhotoItem)
        do {
            let phone = try library("iPhone")
            a = try await phone.keep(try keepRequest(1))
            b = try await phone.keep(try keepRequest(2))
            await phone.updateMirror()
            try await phone.save()
            try await phone.database.pool.write { db in
                try db.execute(sql: "UPDATE catalogEntry SET entry = ? WHERE key = ?", arguments: [Data("not an entry".utf8), a.key])
            }
        }
        // Reopened, so nothing holds the entry already read.
        let phone = try library("iPhone")
        let unreadable = await phone.item(a.key)
        XCTAssertNil(unreadable)
        await phone.originalChanged(of: a.key)
        let changed = await phone.updateMirror()
        XCTAssertEqual(changed, [])
        XCTAssertNotNil(try phone.mirroredPhotos()[a.key], "not gone: it didn't read")
        let retried = await phone.updateMirror()
        XCTAssertEqual(retried, [], "tried again, still unreadable, still kept")
        XCTAssertNotNil(try phone.mirroredPhotos()[a.key])

        // Readable, with no live variant (every one deleted by a sync, say): gone.
        await phone.deleteEveryVariant(of: b.key)
        let removed = await phone.updateMirror()
        XCTAssertEqual(removed, [b.key])
        XCTAssertNil(try phone.mirroredPhotos()[b.key])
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

    /// The catalog's columns (docs/LIBRARY-DATA-PLAN.md, step 1) follow each save: the live
    /// variants in the order made, their refined versions and Auto Miss marks, the previews'
    /// tags and whether the original was seen.
    func testCatalogColumnsFollowTheEntries() async throws {
        let phone = try library("iPhone")
        let a = try await phone.keep(try keepRequest(1))
        let b = try await phone.keep(try keepRequest(2))
        clock.advance(1)
        var refined = EditSettings()
        refined.stock = RefinedStocks.stockID(forVersion: "v-older")
        let warm = try await phone.createVariant(of: a.key, name: "Warm", settings: refined)
        clock.advance(1)
        let miss = AutoMiss(auto: EditSettings(), fixed: refined, counted: [], note: "", marked: clock.now, app: "test")
        try await phone.updateVariant(a.mainVariant, of: a.key, autoMiss: .some(miss))
        clock.advance(1)
        let gone = try await phone.createVariant(of: b.key, name: "Gone", settings: EditSettings())
        try await phone.deleteVariant(gone.id, of: b.key)
        try await phone.save()

        var photos = try phone.database.catalogPhotos()
        XCTAssertEqual(Set(photos.keys), [a.key, b.key])
        let one = try XCTUnwrap(photos[a.key])
        XCTAssertEqual(one.variants.map(\.id), [a.mainVariant, warm.id])
        XCTAssertEqual(one.variants.map(\.refinedVersion), [nil, "v-older"])
        XCTAssertEqual(one.variants.map(\.autoMissed), [true, false])
        XCTAssertEqual(one.liveMain?.id, a.mainVariant)
        XCTAssertEqual(one.captureDate, a.captureDate?.timeIntervalSince1970)
        XCTAssertTrue(one.originalSeen)
        XCTAssertEqual(photos[b.key]?.variants.map(\.id), [b.mainVariant], "the deleted variant isn't listed")
        XCTAssertEqual(Set(try phone.database.catalogPhotos(.onVersions(["v-older"])).keys), [a.key])
        XCTAssertEqual(try phone.database.catalogPhotos(.onVersions(["v-older"]))[a.key]?.variants.count, 2,
                       "every live variant of the photos found")
        XCTAssertEqual(Set(try phone.database.catalogPhotos(.autoMissed).keys), [a.key])
        XCTAssertEqual(try phone.database.catalogPhotos(.originalNotSeen).count, 0)
        for key in [a.key, b.key] {
            let entry = await phone.entries[key]
            XCTAssertEqual(photos[key], LibraryDatabase.CatalogPhoto(key: key, entry: try XCTUnwrap(entry)))
        }
        let items = try phone.database.catalogItems([a.key])
        XCTAssertEqual(try LibraryCoding.decoder().decode(LibraryPhotoItem.self, from: try XCTUnwrap(items[a.key])).key, a.key)

        try await phone.deletePhoto(a.key)
        try await phone.save()
        photos = try phone.database.catalogPhotos()
        XCTAssertEqual(Set(photos.keys), [b.key])
        let variants = try await phone.database.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM catalogVariant") }
        XCTAssertEqual(variants, 1, "the deleted photo's variants went with it")
    }

    /// A catalog stored before the columns (v5) has them filled from its entries when the
    /// database is brought up to date; an entry that doesn't read is dropped.
    func testTheMigrationFillsTheCatalogColumns() async throws {
        let stored: [String: Data], expected: [String: LibraryDatabase.CatalogPhoto]
        do {
            let mac = try library("Mac")
            let item = try await mac.keep(try keepRequest(1))
            clock.advance(1)
            var refined = EditSettings()
            refined.stock = RefinedStocks.stockID(forVersion: "v1")
            _ = try await mac.createVariant(of: item.key, name: "Refined", settings: refined)
            try await mac.save()
            stored = try mac.database.catalogEntries()
            expected = try mac.database.catalogPhotos()
        }
        let url = temp.appendingPathComponent("v5.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path)
            try LibraryDatabase.migrator.migrate(queue, upTo: "v5: edit state")
            try await queue.write { db in
                for (key, entry) in stored {
                    try db.execute(sql: "INSERT INTO catalogEntry (key, entry) VALUES (?, ?)", arguments: [key, entry])
                }
                try db.execute(sql: "INSERT INTO catalogEntry (key, entry) VALUES ('broken', ?)", arguments: [Data("nope".utf8)])
                try db.execute(sql: "INSERT INTO catalogList (kind, id) VALUES ('stored', '')")
            }
        }
        var database: LibraryDatabase? = try LibraryDatabase(url: url, device: "Test")
        XCTAssertFalse(try XCTUnwrap(database).isNew)
        XCTAssertEqual(try database?.catalogPhotos(), expected)
        XCTAssertEqual(Set(try XCTUnwrap(database).catalogItems().keys), Set(stored.keys))

        // An older build (only `key` and `entry`) rewrites the photo and adds a variant row
        // with no photo: opened again, the columns are filled and the stray row goes.
        try await XCTUnwrap(database).pool.write { db in
            for (key, entry) in stored {
                try db.execute(sql: "INSERT OR REPLACE INTO catalogEntry (key, entry) VALUES (?, ?)", arguments: [key, entry])
            }
            try db.execute(sql: "INSERT INTO catalogVariant (key, id, created, autoMissed) VALUES ('gone', 'x', 0, 0)")
        }
        database = nil
        let reopened = try LibraryDatabase(url: url, device: "Test")
        XCTAssertEqual(try reopened.catalogPhotos(), expected)
        let strays = try await reopened.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM catalogVariant WHERE key = 'gone'") }
        XCTAssertEqual(strays, 0)
    }

    /// Opening the library reads the catalog's keys, not its entries (docs/LIBRARY-DATA-PLAN.md,
    /// step 2): each is read when it's needed.
    func testTheCatalogIsReadAsItsNeeded() async throws {
        var keys: [String] = []
        do {
            let phone = try library("iPhone")
            for n in 1...3 { keys.append(try await phone.keep(try keepRequest(n)).key) }
            try await phone.save()
        }
        let phone = try library("iPhone")
        let count = await phone.count
        XCTAssertEqual(count, 3)
        var decoded = await phone.entries.decodedCount
        XCTAssertEqual(decoded, 0, "nothing decoded at open")
        let item = await phone.item(keys[1])
        XCTAssertEqual(item?.key, keys[1])
        decoded = await phone.entries.decodedCount
        XCTAssertEqual(decoded, 1)
    }

    /// The table's cache holds copies of saved entries only, up to its limit: an entry written
    /// since the last save stays, however many are read, until a save writes it.
    func testTheEntryCacheNeverLosesAWrite() async throws {
        let phone = try library("iPhone")
        var keys: [String] = []
        for n in 1...8 { keys.append(try await phone.keep(try keepRequest(n)).key) }
        try await phone.save()

        var table = LightsmithLibrary.EntryTable(database: phone.database, keys: Set(keys), cacheLimit: 4)
        XCTAssertEqual(table.count, 8)
        table[keys[0]]?.originalSeen = false
        for key in keys { XCTAssertEqual(table[key]?.item.key, key) }
        XCTAssertLessThanOrEqual(table.decodedCount, 4)
        XCTAssertEqual(table[keys[0]]?.originalSeen, false, "the write is held, not read back from the database")
        XCTAssertEqual(table.takeChanged(), [keys[0]])

        table[keys[1]] = nil
        XCTAssertFalse(table.contains(keys[1]))
        XCTAssertNil(table[keys[1]])
        let photos = try table.photos()
        XCTAssertEqual(photos.count, 7)
        XCTAssertEqual(photos[keys[0]]?.originalSeen, false, "the held write, not the saved row")
        XCTAssertEqual(Set(try table.items().keys), Set(photos.keys))
        XCTAssertEqual(table.takeUnsaved(), [keys[0], keys[1]])
    }

    /// The scans read the database's columns (step 3), with what's written since the last save
    /// in their place: a relaunched library finds the same as the one that wrote it.
    func testScansReadTheColumnsAndHeldWrites() async throws {
        var keys: [String] = []
        let miss = AutoMiss(auto: EditSettings(), fixed: EditSettings(), counted: [], note: "", marked: clock.now, app: "test")
        do {
            let phone = try library("iPhone")
            for n in 1...3 { keys.append(try await phone.keep(try keepRequest(n)).key) }
            let found = await phone.item(keys[0])
            let first = try XCTUnwrap(found)
            try await phone.storePreview(previewBytes("one"), for: VariantRef(key: keys[0], id: first.mainVariant))
            clock.advance(1)
            try await phone.updateVariant(first.mainVariant, of: keys[0], autoMiss: .some(miss))
            try await phone.save()
        }
        let phone = try library("iPhone")
        let previewless = await phone.previewlessPhotos()
        XCTAssertEqual(previewless, [keys[1], keys[2]].sorted())
        var misses = await phone.autoMisses()
        XCTAssertEqual(misses.map(\.item.key), [keys[0]])
        let items = await phone.items
        XCTAssertEqual(Set(items.map(\.key)), Set(keys))

        // Held, not saved: the scans see it.
        let found = await phone.item(keys[1])
        let second = try XCTUnwrap(found)
        clock.advance(1)
        try await phone.updateVariant(second.mainVariant, of: keys[1], autoMiss: .some(miss))
        misses = await phone.autoMisses()
        XCTAssertEqual(Set(misses.map(\.item.key)), [keys[0], keys[1]])
        try await phone.deletePhoto(keys[2])
        let left = await phone.previewlessPhotos()
        XCTAssertEqual(left, [keys[1]])
    }

    /// A catalog from before it moved into the database (`catalog.plist`) is taken in once,
    /// and the file goes.
    func testCatalogPlistMovesIntoTheDatabase() async throws {
        let item: LibraryPhotoItem
        let stored: [String: Data], lists: LibraryDatabase.CatalogLists
        do {
            let mac = try library("Mac")
            item = try await mac.keep(try keepRequest(1))
            try await mac.save()
            stored = try mac.database.catalogEntries()
            lists = try XCTUnwrap(try mac.database.catalog()).lists
        }
        let decoder = PropertyListDecoder()
        let old = LightsmithLibrary.StoredCatalog(
            entries: try stored.values.map { try decoder.decode(LightsmithLibrary.StoredEntry.self, from: $0) },
            sharedPreviewsDue: Array((lists[.sharedPreviewDue] ?? [:]).keys))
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
            try await phone.save()
            XCTAssertFalse(FileManager.default.fileExists(atPath: plist.path), "moved by the first save")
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

    /// The first look at a library shows the newest days first (step 4): the newest photos,
    /// with the whole of the last day they reach, then every photo.
    @MainActor
    func testTheFirstPageIsTheNewestDaysWhole() async throws {
        let phone = try library("iPhone")
        var keys: [String] = []
        for n in 1...5 {
            // Days 1, 2, 3, 3, 4 (each photo an hour before the clock).
            if n != 4 { clock.advance(86_400) } else { clock.advance(60) }
            keys.append(try await phone.keep(try keepRequest(n)).key)
        }
        await phone.updateMirror(everything: true)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let page = { try phone.database.firstPage($0, calendar: utc).map { Set($0.keys) } }
        XCTAssertEqual(try page(1), [keys[4]])
        XCTAssertEqual(try page(2), [keys[4], keys[3], keys[2]], "day 3 whole")
        XCTAssertEqual(try phone.database.firstPage(2, calendar: utc)?[keys[3]]?.variants.count, 1)
        XCTAssertEqual(try page(4)?.count, 4, "days 2 to 4")
        XCTAssertNil(try page(5), "the whole library")
        XCTAssertNil(try page(6))

        // The feed shows the first page, then every photo: one listing more than a library
        // that fits in its first page.
        try await phone.save()
        var shown: [Int] = []
        for size in [1, 100] {
            let feed = LibraryFeed()
            feed.firstPageSize = size
            let before = feed.revision
            feed.open(try library("iPhone"))
            try await waitFor { feed.loaded && !feed.updating }
            XCTAssertEqual(feed.listing.libraryPhotos.count, 5)
            XCTAssertFalse(feed.partial)
            shown.append(feed.revision - before)
            feed.open(nil)
        }
        XCTAssertEqual(shown[0], shown[1] + 1, "the first page showed first")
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

private extension LightsmithLibrary {
    /// Tombstones every variant of `key`, as a sync can leave a photo; the library won't.
    func deleteEveryVariant(of key: String) {
        guard var entry = entries[key] else { return }
        for id in entry.variants.keys { entry.variants[id]?.deleted = true }
        entries[key] = entry
    }
}
