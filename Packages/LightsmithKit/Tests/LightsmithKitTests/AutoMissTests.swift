@testable import LightsmithKit
import XCTest

/// Mark Auto Miss (`AutoMiss`): the changes the sheet lists, the mark kept on its variant through
/// a sync and an edit, and the export Auto's report reads.
extension LightsmithLibraryTests {
    func testAutoMissListsTheChangesSinceAuto() {
        var auto = EditSettings()
        auto.exposure = 0.3
        auto.highlights = -0.2
        var fixed = auto
        fixed.exposure = 0.1
        fixed.shadows = 0.25
        XCTAssertEqual(AutoMiss.changes(from: auto, to: fixed, source: nil).map(\.text),
                       ["Exposure +0.30 EV → +0.10 EV", "Shadows +0 → +25"])
        // Anything that isn't a slider is one row.
        fixed.stock = "classic"
        XCTAssertEqual(AutoMiss.changes(from: auto, to: fixed, source: nil).map(\.name), ["Exposure", "Shadows", AutoMiss.otherName])
        XCTAssertTrue(AutoMiss.changes(from: auto, to: auto, source: nil).isEmpty)
    }

    func testAutoMissIsKeptOnItsVariantAndSyncs() async throws {
        let (phone, mac, provider) = try pair()
        let request = try keepRequest(1)
        let item = try await phone.library.keep(request)
        try provider.sync()
        try await mac.library.reconcile()

        var auto = EditSettings()
        auto.exposure = 0.4
        var fixed = auto
        fixed.exposure = 0.1
        clock.advance(10)
        try await phone.library.updateVariant(item.mainVariant, of: request.key, settings: fixed, auto: .some(auto))
        let miss = AutoMiss(auto: auto, fixed: fixed, counted: ["Exposure"], note: "faces too hot",
                            marked: clock.now, app: "1.0 (1) iPhone")
        clock.advance(10)
        try await phone.library.updateVariant(item.mainVariant, of: request.key, autoMiss: .some(miss))
        // Editing on after marking leaves the mark as it was.
        var later = fixed
        later.stock = "classic"
        clock.advance(10)
        try await phone.library.updateVariant(item.mainVariant, of: request.key, settings: later)

        try await settle(phone, mac, provider)
        let misses = await mac.library.autoMisses()
        XCTAssertEqual(misses.count, 1)
        XCTAssertEqual(misses.first?.miss, miss)
        XCTAssertEqual(misses.first?.variant.settings.stock, "classic")
        XCTAssertEqual(misses.first?.miss.fixed.exposure, 0.1)

        // Export: the list and the original.
        let out = temp.appendingPathComponent("misses")
        let written = try await AutoMissExport.write(mac.library, original: { await mac.library.originalURL(of: $0) }, to: out)
        XCTAssertEqual(written.misses, 1)
        XCTAssertEqual(written.withoutOriginal, 0)
        let entries = try LibraryCoding.decoder().decode([AutoMissExport.Entry].self, from: Data(contentsOf: out.appendingPathComponent(AutoMissExport.fileName)))
        XCTAssertEqual(entries.first?.miss.note, "faces too hot")
        let original = try XCTUnwrap(entries.first?.original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent(AutoMissExport.originalsFolder).appendingPathComponent(original).path))

        // Cleared.
        clock.advance(10)
        try await mac.library.updateVariant(item.mainVariant, of: request.key, autoMiss: .some(nil))
        let none = await mac.library.autoMisses()
        XCTAssertTrue(none.isEmpty)
    }
}
