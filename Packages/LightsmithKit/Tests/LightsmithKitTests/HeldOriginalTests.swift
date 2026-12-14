@testable import LightsmithKit
import XCTest

/// A staged original handed to an editor outlives its upload (`LibrarySession.held`).
final class HeldOriginalTests: XCTestCase {
    func testOutlivesTheStagedFile() throws {
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("DSC_0424.NEF")
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("raw".utf8).write(to: staged)
        let held = LibrarySession.held(staged, key: "2026-12-10/DSC_0424")
        XCTAssertNotEqual(held, staged)
        XCTAssertEqual(held.lastPathComponent, "DSC_0424.NEF")
        XCTAssertEqual(LibrarySession.held(staged, key: "2026-12-10/DSC_0424"), held)   // the same link kept
        try FileManager.default.removeItem(at: staged)   // the upload's done
        XCTAssertEqual(try Data(contentsOf: held), Data("raw".utf8))
        // Opened again later: the link made afresh (here, from a new staged file).
        try Data("newer".utf8).write(to: staged)
        XCTAssertEqual(try Data(contentsOf: LibrarySession.held(staged, key: "2026-12-10/DSC_0424")), Data("newer".utf8))
    }
}
