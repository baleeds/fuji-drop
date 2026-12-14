import XCTest
@testable import LightsmithKit

final class PickBookTests: XCTestCase {
    func testSelectingWaitsUntilSaved() {
        var book = PickBook()
        book.select("X-T1/DSCF0001-10")
        XCTAssertTrue(book.isSelected("X-T1/DSCF0001-10"))
        XCTAssertTrue(book.isWaiting("X-T1/DSCF0001-10"))
        book.markSaved("X-T1/DSCF0001-10", id: "asset-1", format: .raf)
        XCTAssertFalse(book.isWaiting("X-T1/DSCF0001-10"))
        XCTAssertTrue(book.isSaved("X-T1/DSCF0001-10"))
        XCTAssertEqual(book.saved["X-T1/DSCF0001-10"], "asset-1")
        XCTAssertEqual(book.savedFormats["X-T1/DSCF0001-10"], "raf")
    }

    /// A save that lands after the frame was deselected selects it again: it's kept.
    func testSavingReselects() {
        var book = PickBook()
        book.markSaved("k", id: "a", format: .merged)
        XCTAssertTrue(book.isSelected("k"))
        XCTAssertEqual(book.savedFormats["k"], "hdr")
    }

    func testForgettingClearsEverything() {
        var book = PickBook()
        book.select("k")
        book.remember("k", name: "DSCF0001", date: nil, moment: "m")
        book.markSaved("k", id: "a", format: .dng)
        book.select("other")
        book.forget(["k"])
        XCTAssertEqual(book, PickBook(picks: ["other"]))
    }

    /// Selected again from a view that doesn't know the moment: the first moment stays.
    func testRememberKeepsTheFirstMoment() {
        var book = PickBook()
        let date = Date(timeIntervalSinceReferenceDate: 1000)
        book.remember("k", name: "DSCF0001", date: date, moment: "m1")
        book.remember("k", name: "DSCF0001", date: date, moment: nil)
        XCTAssertEqual(book.libraryPhotos["k"], LibraryPhotoRecord(name: "DSCF0001", date: date, moment: "m1"))
        book.remember("k", name: "DSCF0001", date: date, moment: "m2")
        XCTAssertEqual(book.libraryPhotos["k"]?.moment, "m2")
    }

    func testPersistWritesOnlyWhatChanged() {
        let store = CountingStore()
        var book = PickBook(store: store)
        let old = book
        book.select("k")
        book.persist(since: old, to: store)
        XCTAssertEqual(store.writes, ["picks"])
        XCTAssertEqual(store.picks, ["k"])

        let before = book
        book.markSaved("k", id: "a", format: .raf)
        book.persist(since: before, to: store)
        XCTAssertEqual(store.writes, ["picks", "saved", "savedFormats"])
        XCTAssertEqual(PickBook(store: store), book)
    }

    private final class CountingStore: CullingStore {
        var writes: [String] = []
        var picks: Set<String> = [] { didSet { writes.append("picks") } }
        var saved: [String: String] = [:] { didSet { writes.append("saved") } }
        var savedFormats: [String: String] = [:] { didSet { writes.append("savedFormats") } }
        var libraryPhotos: [String: LibraryPhotoRecord] = [:] { didSet { writes.append("keepers") } }
        var grouper = MomentGrouper()
        var merges: Set<String> = []
    }
}

final class CullingStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "CullingStoreTests"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    /// The keys and formats existing installs already have on disk.
    func testReadsWhatTheAppAlwaysWrote() throws {
        let date = Date(timeIntervalSinceReferenceDate: 5000)
        defaults.set(["a", "b"], forKey: "picks.v2")
        defaults.set(["a": "asset-a"], forKey: "saved.v1")
        defaults.set(["a": "dng"], forKey: "savedFormats.v1")
        defaults.set(try JSONEncoder().encode(["a": LibraryPhotoRecord(name: "DSCF0001", date: date, moment: "a")]),
                     forKey: "keepers.v1")
        var grouper = MomentGrouper()
        grouper.burstGap = 5
        defaults.set(try JSONEncoder().encode(grouper), forKey: "grouping.v1")
        defaults.set(["m1"], forKey: "merges.v1")

        let store = UserDefaultsCullingStore(defaults: defaults)
        XCTAssertEqual(store.picks, ["a", "b"])
        XCTAssertEqual(store.saved, ["a": "asset-a"])
        XCTAssertEqual(store.savedFormats, ["a": "dng"])
        XCTAssertEqual(store.libraryPhotos, ["a": LibraryPhotoRecord(name: "DSCF0001", date: date, moment: "a")])
        XCTAssertEqual(store.grouper, grouper)
        XCTAssertEqual(store.merges, ["m1"])
    }

    func testWritesTheSameFormats() throws {
        let store = UserDefaultsCullingStore(defaults: defaults)
        store.picks = ["a"]
        store.saved = ["a": "asset-a"]
        store.merges = ["m"]
        store.libraryPhotos = ["a": LibraryPhotoRecord(name: "DSCF0001", date: nil, moment: nil)]
        XCTAssertEqual(defaults.stringArray(forKey: "picks.v2"), ["a"])
        XCTAssertEqual(defaults.dictionary(forKey: "saved.v1") as? [String: String], ["a": "asset-a"])
        XCTAssertEqual(defaults.stringArray(forKey: "merges.v1"), ["m"])
        let data = try XCTUnwrap(defaults.data(forKey: "keepers.v1"))
        XCTAssertEqual(try JSONDecoder().decode([String: LibraryPhotoRecord].self, from: data),
                       ["a": LibraryPhotoRecord(name: "DSCF0001", date: nil, moment: nil)])
    }

    func testEmptyDefaults() {
        let store = UserDefaultsCullingStore(defaults: defaults)
        XCTAssertEqual(store.picks, [])
        XCTAssertEqual(store.saved, [:])
        XCTAssertEqual(store.libraryPhotos, [:])
        XCTAssertEqual(store.grouper, MomentGrouper())
        XCTAssertEqual(store.merges, [])
    }
}

@MainActor
final class ShotKeyTests: XCTestCase {
    func testKeysAndNames() {
        let key = CullingModel.Shot.key(camera: "X-T1", name: "DSCF1234", size: 33_554_432)
        XCTAssertEqual(key, "X-T1/DSCF1234-33554432")
        XCTAssertEqual(CullingModel.Shot.name(fromKey: key), "DSCF1234")
        XCTAssertEqual(CullingModel.Shot.name(fromKey: "Phone/Trip/DSCF0007-100"), "DSCF0007")
        XCTAssertEqual(CullingModel.Shot.name(fromKey: CullingModel.Shot.mergeKey(camera: "X-T1", merge: "abc")), "Merged")
        // Existing picks from files are keyed under "Phone": the id must not change.
        XCTAssertEqual(CullingModel.filesID, "Phone")
    }
}
