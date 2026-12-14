import XCTest
@testable import LightsmithKit

final class RawCacheTests: XCTestCase {
    private var cache: RawCache!

    override func setUpWithError() throws {
        cache = RawCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("RawCacheTests-\(UUID().uuidString)"))
    }

    override func tearDown() {
        cache.clear()
    }

    private func download(_ name: String, ext: String = "RAF") throws -> URL {
        try FileManager.default.createDirectory(at: cache.incoming, withIntermediateDirectories: true)
        let u = cache.incoming.appendingPathComponent("\(name).\(ext)")
        try Data(name.utf8).write(to: u)
        return u
    }

    func testAdoptKeepsCameraFileNameUnderKeyFolder() throws {
        let u = try cache.adopt(try download("DSCF0001"), name: "DSCF0001", size: 42)
        XCTAssertEqual(u.lastPathComponent, "DSCF0001.RAF")
        XCTAssertEqual(u.deletingLastPathComponent().lastPathComponent, "DSCF0001-42")
        XCTAssertEqual(cache.cachedURL(name: "DSCF0001", size: 42), u)
        XCTAssertNil(cache.cachedURL(name: "DSCF0001", size: 43), "a different file reusing the number")
    }

    /// Core Image picks the decoder from the extension, so a NEF stays a NEF.
    func testAdoptKeepsTheRAWsExtension() throws {
        let u = try cache.adopt(try download("DSC_0089", ext: "NEF"), name: "DSC_0089", size: 7)
        XCTAssertEqual(u.lastPathComponent, "DSC_0089.NEF")
        XCTAssertEqual(cache.cachedURL(name: "DSC_0089", size: 7), u)
        XCTAssertTrue(cache.contains(name: "DSC_0089", size: 7))
    }

    /// A files session's other RAWs (and JPEGs) are found too, not only the RAWs the app reads.
    func testFindsAnyAdoptedFile() throws {
        let u = try cache.adopt(try download("IMG_0001", ext: "DNG"), name: "IMG_0001", size: 9)
        XCTAssertEqual(cache.cachedURL(name: "IMG_0001", size: 9), u)
        XCTAssertTrue(cache.contains(name: "IMG_0001", size: 9))
    }

    /// A lower-case extension from a folder comes out in capitals, and is found.
    func testAdoptCapitalisesTheExtension() throws {
        let u = try cache.adopt(try download("DSC_0090", ext: "nef"), name: "DSC_0090", size: 8)
        XCTAssertEqual(u.lastPathComponent, "DSC_0090.NEF")
        XCTAssertEqual(cache.cachedURL(name: "DSC_0090", size: 8), u)
    }

    /// Clearing renames the folder away at once: a download right after gets a fresh folder,
    /// untouched by deleting the old files.
    func testDetachEmptiesAtOnceAndKeepsOldFilesForDeletion() throws {
        try cache.adopt(try download("DSCF0001"), name: "DSCF0001", size: 1)
        let old = try XCTUnwrap(cache.detach())
        defer { try? FileManager.default.removeItem(at: old) }
        XCTAssertNil(cache.cachedURL(name: "DSCF0001", size: 1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.appendingPathComponent("DSCF0001-1/DSCF0001.RAF").path))
        let fresh = try cache.adopt(try download("DSCF0002"), name: "DSCF0002", size: 2)
        try FileManager.default.removeItem(at: old)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testPruneKeepsMostRecentlyUsed() throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        for i in 0..<4 {
            try cache.adopt(try download("DSCF000\(i)"), name: "DSCF000\(i)", size: 1,
                            now: t0.addingTimeInterval(Double(i)))
        }
        // Using the oldest makes it the newest.
        _ = cache.cachedURL(name: "DSCF0000", size: 1, now: t0.addingTimeInterval(10))
        cache.prune(keep: 2)
        XCTAssertNotNil(cache.cachedURL(name: "DSCF0000", size: 1))
        XCTAssertNotNil(cache.cachedURL(name: "DSCF0003", size: 1))
        XCTAssertNil(cache.cachedURL(name: "DSCF0001", size: 1))
        XCTAssertNil(cache.cachedURL(name: "DSCF0002", size: 1))
    }

    func testPruneByAgeKeepsRecentlyUsed() throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        try cache.adopt(try download("DSCF0001"), name: "DSCF0001", size: 1, now: now.addingTimeInterval(-8 * 24 * 3600))
        try cache.adopt(try download("DSCF0002"), name: "DSCF0002", size: 1, now: now.addingTimeInterval(-6 * 24 * 3600))
        cache.prune(olderThan: 7 * 24 * 3600, now: now)
        XCTAssertNil(cache.cachedURL(name: "DSCF0001", size: 1), "used more than a week ago")
        XCTAssertNotNil(cache.cachedURL(name: "DSCF0002", size: 1))
    }

    func testPolicyTrimsOnlyThePhonesCache() throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        for i in 0..<3 {
            try cache.adopt(try download("DSCF000\(i)"), name: "DSCF000\(i)", size: 1, now: t0.addingTimeInterval(Double(i)))
        }
        cache.trim(.retained(maxAge: 3600))
        XCTAssertTrue((0..<3).allSatisfy { cache.contains(name: "DSCF000\($0)", size: 1) }, "the Mac keeps them all")
        cache.trim(.recent(keep: 1))
        XCTAssertTrue(cache.contains(name: "DSCF0002", size: 1))
        XCTAssertFalse(cache.contains(name: "DSCF0000", size: 1))
    }

    func testContainsDoesNotMarkAsUsed() throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        try cache.adopt(try download("DSCF0001"), name: "DSCF0001", size: 1, now: t0)
        try cache.adopt(try download("DSCF0002"), name: "DSCF0002", size: 1, now: t0.addingTimeInterval(1))
        XCTAssertTrue(cache.contains(name: "DSCF0001", size: 1))
        cache.prune(keep: 1)
        XCTAssertFalse(cache.contains(name: "DSCF0001", size: 1), "still the least recently used")
    }
}
