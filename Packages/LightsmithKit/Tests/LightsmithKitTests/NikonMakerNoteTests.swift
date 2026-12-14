import XCTest
@testable import LightsmithKit

/// `NikonMakerNote` and the per-make maker notes (`MakerNotes`): on synthetic notes, and on
/// the sample NEFs in samples/ when they're there.
final class NikonMakerNoteTests: XCTestCase {
    /// "Nikon\0", version, padding, then a TIFF with one IFD: ADL (SHORT) and
    /// PictureControlData (UNDEFINED, at an offset from the TIFF's start).
    static func makerNote(adl: Int, pictureControl: [UInt8], little: Bool = false) -> Data {
        func u16(_ v: Int) -> [UInt8] { little ? [UInt8(v & 0xFF), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] { little ? u16(v & 0xFFFF) + u16(v >> 16) : u16(v >> 16) + u16(v & 0xFFFF) }
        let dataOffset = 8 + 2 + 2 * 12 + 4
        var t: [UInt8] = (little ? [0x49, 0x49] : [0x4D, 0x4D]) + u16(42) + u32(8) + u16(2)
        t += u16(0x0022) + u16(3) + u32(1) + u16(adl) + [0, 0]
        t += u16(0x0023) + u16(7) + u32(pictureControl.count) + u32(dataOffset)
        t += u32(0)
        t += pictureControl
        return Data(Array("Nikon\0".utf8) + [0x02, 0x10, 0, 0] + t)
    }

    static func pictureControl(_ version: String, _ name: String) -> [UInt8] {
        let pad = version.hasPrefix("03") ? [UInt8](repeating: 0, count: 4) : []
        return Array(version.utf8) + pad + Array(name.utf8) + [UInt8](repeating: 0, count: 20 - name.count) + [UInt8](repeating: 0x80, count: 34)
    }

    func testReadsPictureControlAndActiveDLighting() throws {
        for little in [false, true] {
            let note = try XCTUnwrap(NikonMakerNote(makerNote: Self.makerNote(
                adl: 0xFFFF, pictureControl: Self.pictureControl("0100", "STANDARD"), little: little)))
            XCTAssertEqual(note.pictureControl, "STANDARD")
            XCTAssertEqual(note.pictureControlDisplayName, "Standard")
            XCTAssertEqual(note.activeDLightingName, "Auto")
        }
    }

    func testNamesAndVersions() throws {
        let custom = try XCTUnwrap(NikonMakerNote(makerNote: Self.makerNote(
            adl: 9, pictureControl: Self.pictureControl("0300", "MY LANDSCAPE"))))
        XCTAssertEqual(custom.pictureControlDisplayName, "MY LANDSCAPE", "a custom one as named")
        XCTAssertEqual(custom.activeDLightingName, "Extra High 2")
        let off = try XCTUnwrap(NikonMakerNote(makerNote: Self.makerNote(adl: 0, pictureControl: Self.pictureControl("0200", "VIVID"))))
        XCTAssertEqual(off.activeDLightingName, "Off")
        XCTAssertEqual(off.pictureControlDisplayName, "Vivid")
        XCTAssertNil(NikonMakerNote(makerNote: Self.makerNote(adl: 2, pictureControl: []))?.activeDLightingName, "not a code Nikon uses")
    }

    func testRejectsOtherMakerNotes() {
        XCTAssertNil(NikonMakerNote(makerNote: Data("FUJIFILM\u{0C}\0\0\0".utf8 + [UInt8](repeating: 0, count: 20))))
        XCTAssertNil(NikonMakerNote(makerNote: Data()))
    }

    func testCameraInfoReadsOldRecords() throws {
        let old = #"{"model":"X-T1","filmSimulation":"Classic Chrome","dynamicRange":200}"#
        let info = try JSONDecoder().decode(CameraInfo.self, from: Data(old.utf8))
        XCTAssertEqual(info.cameraSettings, [CameraSetting("Film simulation", "Classic Chrome"), CameraSetting("Dynamic range", "DR200")])
        var new = CameraInfo()
        new.settings = [CameraSetting("Picture Control", "Standard")]
        let back = try JSONDecoder().decode(CameraInfo.self, from: JSONEncoder().encode(new))
        XCTAssertEqual(back.cameraSettings, [CameraSetting("Picture Control", "Standard")])
    }

    /// samples/*.NEF: Picture Control and ADL in Info, no push; the RAFs keep their DR push.
    func testSamples() throws {
        let nefs = FilmPathProbeTests.rafs(in: "samples", extensions: ["NEF"])
        guard !nefs.isEmpty else { throw XCTSkip("No NEFs in samples/.") }
        for url in nefs {
            let camera = Cameras.profile(of: url)
            let notes = try XCTUnwrap(camera.makerNotes(of: url), url.lastPathComponent)
            XCTAssertEqual(notes.settings.map(\.label), ["Picture Control", "Active D-Lighting"], url.lastPathComponent)
            XCTAssertEqual(notes.exposurePushStops, 0)
            let info = try XCTUnwrap(CameraInfo.read(from: url))
            XCTAssertEqual(info.settings, notes.settings)
            print("\(url.lastPathComponent) \(camera.displayName): \(notes.settings.map { "\($0.label) \($0.value)" })")
        }
        for url in FilmPathProbeTests.rafs(in: "samples", extensions: ["RAF"]).prefix(3) {
            let notes = try XCTUnwrap(Cameras.profile(of: url).makerNotes(of: url), url.lastPathComponent)
            XCTAssertEqual(notes.exposurePushStops, FujiMakerNote(raf: url)?.dynamicRangeStops ?? 0)
            XCTAssertEqual(notes.settings.first?.label, "Film simulation")
        }
    }
}
