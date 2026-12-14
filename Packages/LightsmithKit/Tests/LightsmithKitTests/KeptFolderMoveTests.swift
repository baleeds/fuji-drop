import XCTest
@testable import LightsmithKit

/// The kept-RAW folder's one-time move from its old name (Documents/RAF, "Kept RAF").
final class KeptFolderMoveTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("KeptFolderMoveTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ name: String, in folder: String, _ text: String = "x") throws {
        let dir = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: dir.appendingPathComponent(name))
    }

    private func names(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(folder).path)) ?? []).sorted()
    }

    func testRenamesTheOldFolder() throws {
        try write("DSCF0001.RAF", in: "RAF")
        let config = ImportConfiguration(keptRAWFolder: root.appendingPathComponent("RAW"))
        XCTAssertEqual(config.moveOldKeptFolder(named: "RAF"), [])
        XCTAssertEqual(names("RAW"), ["DSCF0001.RAF"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("RAF").path))
        XCTAssertEqual(config.moveOldKeptFolder(named: "RAF"), [], "nothing left to move")
    }

    /// Both there (a NEF kept before the first launch with the move): merged, the new folder's
    /// own file kept, the old folder left only with what didn't move.
    func testMergesIntoAnExistingFolder() throws {
        try write("DSCF0001.RAF", in: "Kept RAF")
        try write("DSCF0002.RAF", in: "Kept RAF", "older")
        try write("DSCF0002.RAF", in: "Kept RAW", "new")
        try write("DSC_0089.NEF", in: "Kept RAW")
        let config = ImportConfiguration(keptRAWFolder: root.appendingPathComponent("Kept RAW"))
        config.moveOldKeptFolder(named: "Kept RAF")
        XCTAssertEqual(names("Kept RAW"), ["DSCF0001.RAF", "DSCF0002-5.RAF", "DSCF0002.RAF", "DSC_0089.NEF"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Kept RAW/DSCF0002.RAF"), encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Kept RAW/DSCF0002-5.RAF"), encoding: .utf8), "older")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Kept RAF").path))
    }

    /// A file the new folder already holds (same name and size) isn't kept twice.
    func testDropsACopyAlreadyMoved() throws {
        try write("DSCF0003.RAF", in: "Kept RAF", "same")
        try write("DSCF0003.RAF", in: "Kept RAW", "same")
        let config = ImportConfiguration(keptRAWFolder: root.appendingPathComponent("Kept RAW"))
        XCTAssertEqual(config.moveOldKeptFolder(named: "Kept RAF"), [])
        XCTAssertEqual(names("Kept RAW"), ["DSCF0003.RAF"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Kept RAF").path))
    }

    func testMakesInText() {
        XCTAssertEqual(Cameras.makeNames, "Fujifilm and Nikon")
        XCTAssertEqual(Cameras.rawTypes, "RAF or NEF")
        XCTAssertTrue(Cameras.usbSetup.hasPrefix("Fujifilm: set its USB mode to USB CARD READER"))
        XCTAssertTrue(Cameras.usbSetup.contains("Nikon: no USB setting needed."))
    }
}
