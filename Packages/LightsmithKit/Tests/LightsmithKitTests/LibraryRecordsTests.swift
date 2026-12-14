@testable import LightsmithKit
import XCTest

final class LibraryRecordsTests: XCTestCase {
    let phone = DeviceID(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!, name: "iPhone")
    let mac = DeviceID(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!, name: "MacBook")

    func testAutoBaselineRoundTripsAndIsOptional() throws {
        let stamp = Stamp(date: Date(timeIntervalSince1970: 1_764_756_000), device: phone)
        var auto = EditSettings()
        auto.exposure = 0.3
        var settings = auto
        settings.exposure = 0.6
        let variant = Variant(name: "Edit", settings: settings, auto: auto, modified: stamp)
        let encoder = LibraryCoding.encoder(), decoder = LibraryCoding.decoder()
        let back = try decoder.decode(Variant.self, from: encoder.encode(variant))
        XCTAssertEqual(back.auto?.exposure, 0.3)
        XCTAssertEqual(back, variant)

        // A record from before the baseline: no auto, still writable.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(variant)) as? [String: Any])
        json["auto"] = nil
        let old = try decoder.decode(Variant.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.auto)
        XCTAssertFalse(old.isReadOnly)
        // And none written when there's none.
        let text = String(decoding: try encoder.encode(old), as: UTF8.self)
        XCTAssertFalse(text.contains("\"auto\""))
    }

    func testRecordsRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_764_756_000.123_4)
        let stamp = Stamp(date: date, device: phone)
        var settings = EditSettings()
        settings.exposure = 0.4
        let preset = ExportPreset(longEdge: 2048, format: .heic, quality: .standard, includeRAW: true, includeLocation: false)
        let exports = [
            ExportRecord(date: date, device: phone, destination: .photos(localIdentifier: "ABC/L0/001"), preset: preset,
                         settingsHash: LibraryCoding.hash(settings)),
            ExportRecord(date: date.addingTimeInterval(1), device: mac, destination: .share, preset: .standard, settingsHash: "x"),
            ExportRecord(date: date.addingTimeInterval(2), device: mac, destination: .files, preset: .standard, settingsHash: "y"),
            ExportRecord(date: date.addingTimeInterval(3), device: mac, destination: .other("printer"), preset: .standard, settingsHash: "z"),
        ]
        let variant = Variant(name: "Classic Chrome", settings: settings, exports: exports, modified: stamp)
        let item = LibraryPhotoItem(key: "DSCF1234.RAF-34567890", name: "DSCF1234", captureDate: date, moment: "DSCF1230.RAF-1",
                               original: Original(fileName: "DSCF1234.DNG", kind: .dng, size: 34_567_890, keptRAF: "DSCF1234.RAF"),
                               mainVariant: variant.id, modified: stamp)

        let encoder = LibraryCoding.encoder(), decoder = LibraryCoding.decoder()
        let item2 = try decoder.decode(LibraryPhotoItem.self, from: encoder.encode(item))
        XCTAssertEqual(item2, item)
        let variant2 = try decoder.decode(Variant.self, from: encoder.encode(variant))
        XCTAssertEqual(variant2, variant)
        XCTAssertEqual(variant2.settings.exposure, 0.4)
        XCTAssertEqual(variant2.exports.map(\.destination), exports.map(\.destination))
        XCTAssertEqual(variant2.exports[0].preset, preset)
        XCTAssertFalse(variant2.isReadOnly)
        // Stamps keep whole milliseconds, so the one read back is the one written.
        XCTAssertEqual(variant2.modified, stamp)
        XCTAssertEqual(LibraryCoding.millis(variant2.modified.date), 1_764_756_000_123)

        // Readable in Files: ISO dates with milliseconds, sorted keys.
        let text = String(decoding: try encoder.encode(item), as: UTF8.self)
        XCTAssertTrue(text.contains("\"2025-12-03T10:00:00.123Z\""), text)
        XCTAssertTrue(text.contains("\"version\" : 1"), text)
    }

    func testRecordsFromANewerAppStillDecode() throws {
        // A kind, format and destination this app doesn't know, and keys it doesn't have.
        let json = """
        {"version": 1, "key": "K", "name": "N", "original": {"fileName": "N.CR3", "kind": "cr3", "size": 5},
         "mainVariant": "\(UUID().uuidString)", "futureKey": true,
         "modified": {"date": "2026-12-03T10:00:00Z", "device": {"id": "\(phone.id.uuidString)", "name": "iPhone"}}}
        """
        let item = try LibraryCoding.decoder().decode(LibraryPhotoItem.self, from: Data(json.utf8))
        XCTAssertEqual(item.original.kind.rawValue, "cr3")
        XCTAssertEqual(LibraryCoding.millis(item.modified.date), 1_796_292_000_000)
        let preset = try JSONDecoder().decode(ExportPreset.self, from: Data(#"{"format": "avif"}"#.utf8))
        XCTAssertEqual(preset.format.rawValue, "avif")
        XCTAssertNil(preset.longEdge)
        XCTAssertTrue(preset.includeLocation)
    }

    func testStampOrderNewestThenDevice() {
        let t = Date(timeIntervalSince1970: 1_000)
        XCTAssertLessThan(Stamp(date: t, device: mac), Stamp(date: t.addingTimeInterval(0.002), device: phone))
        // Same millisecond: the device decides, the same way everywhere.
        XCTAssertLessThan(Stamp(date: t, device: phone), Stamp(date: t.addingTimeInterval(0.0001), device: mac))
        XCTAssertEqual(Stamp(date: t, device: phone), Stamp(date: t, device: DeviceID(id: phone.id, name: "Renamed")))
    }

    func testConflictCopyNames() {
        XCTAssertEqual(LibraryFolder.originalName(ofCopy: "variant-7F3A (1).json"), "variant-7F3A.json")
        XCTAssertEqual(LibraryFolder.originalName(ofCopy: "variant-7F3A (12).json"), "variant-7F3A.json")
        XCTAssertEqual(LibraryFolder.originalName(ofCopy: "item (conflicted copy 2026-12-03 101500).json"), "item.json")
        XCTAssertEqual(LibraryFolder.originalName(ofCopy: "item (MacBook's conflicted copy 2026-12-03).json"), "item.json")
        XCTAssertEqual(LibraryFolder.originalName(ofCopy: "item 2.json"), "item.json")
        XCTAssertEqual(LibraryFolder.originalName(ofCopy: "DSCF1234 (1).RAF"), "DSCF1234.RAF")
        XCTAssertEqual(LibraryFolder.originalName(ofCopy: "DSCF1234 (1).keepers"), "DSCF1234.keepers")
        XCTAssertNil(LibraryFolder.originalName(ofCopy: "DSCF1234.RAF"))
        XCTAssertNil(LibraryFolder.originalName(ofCopy: "DSCF1234-2.RAF"))
        XCTAssertNil(LibraryFolder.originalName(ofCopy: "item.json"))
        XCTAssertTrue(LibraryFolder.isVariantFile("variant-7F3A (1).json"))
        XCTAssertTrue(LibraryFolder.isItemFile("item (1).json"))
        XCTAssertFalse(LibraryFolder.isItemFile("preview.heic"))
    }

    func testDayFolder() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(LibraryFolder.dayFolder(for: Date(timeIntervalSince1970: 1_764_756_000), calendar: calendar), "2025/2025-12-03")
        XCTAssertTrue(LibraryFolder.isDayFolder("2026-12-03"))
        XCTAssertFalse(LibraryFolder.isDayFolder("2026-12"))
        XCTAssertTrue(LibraryFolder.isYearFolder("2026"))
    }

    func testSettingsHashAndExportState() {
        var settings = EditSettings()
        settings.exposure = 0.3
        let same = settings
        XCTAssertEqual(LibraryCoding.hash(settings), LibraryCoding.hash(same))
        XCTAssertEqual(LibraryCoding.hash(settings).count, 32)
        var other = settings
        other.exposure = 0.31
        XCTAssertNotEqual(LibraryCoding.hash(settings), LibraryCoding.hash(other))
        // The stored version is normalised, so an edit read back hashes as it did.
        var reopened = settings
        reopened.version = 1
        XCTAssertEqual(LibraryCoding.hash(EditSettings.opened(reopened.forStorage)!), LibraryCoding.hash(settings))

        let stamp = Stamp(date: Date(), device: phone)
        var variant = Variant(name: "Auto", settings: settings, modified: stamp)
        XCTAssertEqual(variant.exportState, .never)
        variant.exports.append(ExportRecord(date: Date(), device: mac, destination: .share, preset: .standard,
                                            settingsHash: variant.settingsHash))
        XCTAssertEqual(variant.exportState, .exported)
        variant.settings = other
        XCTAssertEqual(variant.exportState, .changedSinceExport)
        variant.settings = settings
        XCTAssertEqual(variant.exportState, .exported)
    }

    func testNewerRecipeIsReadOnlyAndNeverEncoded() throws {
        let json = """
        {"version": 1, "id": "\(UUID().uuidString)", "name": "Future", "deleted": false, "exports": [],
         "settings": {"version": \(EditSettings.currentVersion + 1), "exposure": 0.7, "stock": "\(StockLibrary.standardID)", "warp": 3},
         "modified": {"date": "2026-12-03T10:00:00.000Z", "device": {"id": "\(mac.id.uuidString)", "name": "MacBook"}}}
        """
        let variant = try LibraryCoding.decoder().decode(Variant.self, from: Data(json.utf8))
        XCTAssertTrue(variant.isReadOnly)
        XCTAssertEqual(variant.settings.exposure, 0.7)
        XCTAssertThrowsError(try LibraryCoding.encoder().encode(variant))

        // An unknown stock is a newer app's too.
        let stock = json.replacingOccurrences(of: "\"version\": \(EditSettings.currentVersion + 1)", with: "\"version\": 12")
            .replacingOccurrences(of: "\"stock\": \"\(StockLibrary.standardID)\"", with: "\"stock\": \"cinestill800t-2030\"")
        XCTAssertTrue(try LibraryCoding.decoder().decode(Variant.self, from: Data(stock.utf8)).isReadOnly)

        // An older recipe opens as the current version, as Photos edits do.
        let older = json.replacingOccurrences(of: "\"version\": \(EditSettings.currentVersion + 1)", with: "\"version\": 12")
        let opened = try LibraryCoding.decoder().decode(Variant.self, from: Data(older.utf8))
        XCTAssertFalse(opened.isReadOnly)
        XCTAssertEqual(opened.settings.version, EditSettings.currentVersion)
    }

    func testDeviceIDIsMadeOnceAndRenamed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try DeviceID.local(in: dir, name: "iPhone")
        let again = try DeviceID.local(in: dir, name: "Second iPhone")
        XCTAssertEqual(first.id, again.id)
        XCTAssertEqual(again.name, "Second iPhone")
    }
}
