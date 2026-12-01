import XCTest
@testable import FujiDropKit

final class LocalFilesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalFilesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ path: String, _ data: Data = Data([1, 2, 3])) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// A minimal RAF: header pointing at `jpeg`, which follows some padding.
    private func raf(jpeg: Data) -> Data {
        var b = [UInt8](repeating: 0, count: 0x200)
        let magic = Array("FUJIFILMCCD-RAW ".utf8)
        b.replaceSubrange(0..<magic.count, with: magic)
        func put(_ v: UInt32, _ i: Int) {
            b[i] = UInt8(v >> 24); b[i + 1] = UInt8(v >> 16 & 0xFF)
            b[i + 2] = UInt8(v >> 8 & 0xFF); b[i + 3] = UInt8(v & 0xFF)
        }
        put(0x200, 0x54)
        put(UInt32(jpeg.count), 0x58)
        return Data(b) + jpeg + Data(repeating: 0, count: 64)
    }

    func testScanFindsImagesInSubfoldersOnly() throws {
        try write("100_FUJI/DSCF0001.RAF")
        try write("100_FUJI/DSCF0001.JPG")
        try write("101_FUJI/DSCF0001.RAF")
        try write("IMG_0002.HEIC")
        try write("notes.txt")
        try write(".hidden.JPG")

        let paths = LocalFiles.scan(folder: root).map(\.relativePath).sorted()
        XCTAssertEqual(paths, ["100_FUJI/DSCF0001.JPG", "100_FUJI/DSCF0001.RAF",
                               "101_FUJI/DSCF0001.RAF", "IMG_0002.HEIC"])
    }

    func testRelativePathsKeepSameNumberedShotsApartWhenPaired() throws {
        try write("100_FUJI/DSCF0001.RAF")
        try write("100_FUJI/DSCF0001.JPG")
        try write("101_FUJI/DSCF0001.RAF")
        let pairs = ShotPairing.pair(LocalFiles.scan(folder: root), name: \.relativePath)
        XCTAssertEqual(pairs.map(\.basename), ["100_FUJI/DSCF0001", "101_FUJI/DSCF0001"])
        XCTAssertTrue(pairs[0].isComplete)
        XCTAssertNil(pairs[1].jpeg)
    }

    func testEmbeddedPreviewReadsExactSlice() throws {
        let jpeg = Data([0xFF, 0xD8, 9, 8, 7, 0xFF, 0xD9])
        try write("A.RAF", raf(jpeg: jpeg))
        XCTAssertEqual(try LocalFiles.embeddedPreview(ofRAF: root.appendingPathComponent("A.RAF")), jpeg)
    }

    func testEmbeddedPreviewRejectsNonRAF() throws {
        try write("B.RAF", Data(repeating: 0, count: 0x200))
        XCTAssertThrowsError(try LocalFiles.embeddedPreview(ofRAF: root.appendingPathComponent("B.RAF")))
    }

    func testParsesExifDateInLocalTime() {
        let date = LocalFiles.parseExifDate("2026:11:26 14:03:12")
        let parts = date.map { Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: $0) }
        XCTAssertEqual(parts?.year, 2026)
        XCTAssertEqual(parts?.month, 11)
        XCTAssertEqual(parts?.day, 26)
        XCTAssertEqual(parts?.hour, 14)
        XCTAssertEqual(parts?.second, 12)
        XCTAssertNil(LocalFiles.parseExifDate("garbage"))
    }
}
