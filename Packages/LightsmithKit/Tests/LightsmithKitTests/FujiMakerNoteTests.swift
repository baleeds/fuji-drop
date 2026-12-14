import XCTest
@testable import LightsmithKit

final class FujiMakerNoteTests: XCTestCase {
    // MARK: Builders

    private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
    private func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16(v >> 16 & 0xFFFF) }
    private func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    private func be32(_ v: Int) -> [UInt8] { be16(v >> 16 & 0xFFFF) + be16(v & 0xFFFF) }

    /// A little-endian Fuji MakerNote with Quality (text), FilmMode and a DR tag.
    private func makerNote(drTag: UInt16 = FujiMakerNote.Tag.developmentDynamicRange, dr: Int = 400) -> [UInt8] {
        var b = Array("FUJIFILM".utf8) + le32(12)
        b += le16(3)
        // Quality: ASCII, 8 bytes, stored after the IFD at offset 54.
        b += le16(0x1000) + le16(2) + le32(8) + le32(54)
        // FilmMode: SHORT, inline.
        b += le16(0x1401) + le16(3) + le32(1) + le16(0x600) + le16(0)
        // DR: SHORT, inline.
        b += le16(Int(drTag)) + le16(3) + le32(1) + le16(dr) + le16(0)
        b += le32(0)                         // next IFD
        XCTAssertEqual(b.count, 54)
        b += Array("NORMAL \0".utf8)
        return b
    }

    /// A big-endian TIFF block: IFD0 → Exif IFD → MakerNote.
    private func tiff(makerNote mn: [UInt8]) -> [UInt8] {
        var t = Array("MM".utf8) + be16(42) + be32(8)
        t += be16(1) + be16(0x8769) + be16(4) + be32(1) + be32(26) + be32(0)   // IFD0, ends at 26
        t += be16(1) + be16(0x927C) + be16(7) + be32(mn.count) + be32(44) + be32(0)  // Exif IFD, ends at 44
        XCTAssertEqual(t.count, 44)
        return t + mn
    }

    private func jpeg(tiff: [UInt8]) -> Data {
        var j: [UInt8] = [0xFF, 0xD8]
        j += [0xFF, 0xE0] + be16(16) + Array("JFIF\0".utf8) + [UInt8](repeating: 0, count: 9)  // APP0 to skip
        let exif = Array("Exif\0\0".utf8) + tiff
        j += [0xFF, 0xE1] + be16(exif.count + 2) + exif
        j += [0xFF, 0xD9]
        return Data(j)
    }

    // MARK: Tests

    func testReadsTagsThroughJPEG() throws {
        let note = try XCTUnwrap(FujiMakerNote(jpeg: jpeg(tiff: tiff(makerNote: makerNote()))))
        XCTAssertEqual(note.tags[FujiMakerNote.Tag.quality], .text("NORMAL"))
        XCTAssertEqual(note.int(FujiMakerNote.Tag.filmMode), 0x600)
        XCTAssertEqual(note.effectiveDynamicRange, 400)
        XCTAssertEqual(note.dynamicRangeStops, 2)
        XCTAssertTrue(note.summary.contains("DevelopmentDynamicRange (0x1403) = 400"), note.summary)
    }

    /// A RAF on disk: the header points at the embedded JPEG, whose MakerNote gives the DR push.
    func testReadsTheDRFromARAF() throws {
        let jpeg = self.jpeg(tiff: tiff(makerNote: makerNote(dr: 200)))
        var raf = [UInt8](repeating: 0, count: 0x100)
        raf.replaceSubrange(0..<16, with: Array("FUJIFILMCCD-RAW ".utf8))
        raf.replaceSubrange(0x1C..<0x21, with: Array("X-T1\0".utf8))
        raf.replaceSubrange(0x54..<0x58, with: be32(0x100))
        raf.replaceSubrange(0x58..<0x5C, with: be32(jpeg.count))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).RAF")
        try Data(raf + [UInt8](jpeg) + [1, 2, 3]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try RAWContainers.embeddedJPEG(in: url), jpeg)
        XCTAssertEqual(FujiMakerNote(raf: url)?.dynamicRangeStops, 1)
        // EXIF behind 200 KB of other segments: past the first read, found by reading it all.
        let filler = [UInt8](repeating: 0, count: 0xFFF0)
        var late = [UInt8]([0xFF, 0xD8])
        for _ in 0..<4 { late += [0xFF, 0xE2] + be16(filler.count + 2) + filler }
        late += [UInt8](jpeg.dropFirst(2))
        var lateHeader = raf
        lateHeader.replaceSubrange(0x58..<0x5C, with: be32(late.count))
        try Data(lateHeader + late).write(to: url)
        XCTAssertEqual(FujiMakerNote(raf: url)?.dynamicRangeStops, 1, "EXIF after 256 KB of other segments")
        try Data(raf.prefix(0x60)).write(to: url)
        XCTAssertNil(FujiMakerNote(raf: url), "JPEG cut short")
    }

    func testAutoDynamicRangeUsedWhenManualIsZero() throws {
        var tags = try XCTUnwrap(FujiMakerNote(makerNote: Data(makerNote(dr: 0)))).tags
        XCTAssertNil(FujiMakerNote(tags: tags).effectiveDynamicRange)
        tags[FujiMakerNote.Tag.autoDynamicRange] = .ints([200])
        XCTAssertEqual(FujiMakerNote(tags: tags).effectiveDynamicRange, 200)
        XCTAssertEqual(FujiMakerNote(tags: tags).dynamicRangeStops, 1)
    }

    func testFilmSimulationByName() {
        typealias T = FujiMakerNote.Tag
        XCTAssertEqual(FujiMakerNote(tags: [T.filmMode: .ints([0x600])]).filmSimulation, "Classic Chrome")
        // Monochrome is set in Saturation, whatever FilmMode says.
        XCTAssertEqual(FujiMakerNote(tags: [T.filmMode: .ints([0]), T.saturation: .ints([0x301])]).filmSimulation,
                       "Monochrome + R Filter")
        XCTAssertEqual(FujiMakerNote(tags: [T.filmMode: .ints([0]), T.saturation: .ints([0])]).filmSimulation,
                       "Provia/Standard")
        XCTAssertNil(FujiMakerNote(tags: [:]).filmSimulation)
    }

    func testDR100IsZeroStops() throws {
        let note = try XCTUnwrap(FujiMakerNote(makerNote: Data(makerNote(dr: 100))))
        XCTAssertEqual(note.dynamicRangeStops, 0)
    }

    func testRejectsNonFujiInput() {
        XCTAssertNil(FujiMakerNote(jpeg: Data("not a jpeg".utf8)))
        XCTAssertNil(FujiMakerNote(makerNote: Data("NIKON\0\0\0\0\0\0\0\0\0".utf8)))
        // JPEG without EXIF.
        XCTAssertNil(FujiMakerNote(jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9])))
    }

    func testTruncatedInputNeverTraps() {
        let full = jpeg(tiff: tiff(makerNote: makerNote()))
        for n in 0..<full.count {
            _ = FujiMakerNote(jpeg: full.prefix(n))
        }
        let mn = makerNote()
        for n in 0..<mn.count {
            _ = FujiMakerNote(makerNote: Data(mn.prefix(n)))
        }
    }
}
