@testable import LightsmithKit
import XCTest

/// Presets synced between devices (docs/PRESETS-PLAN.md, B5): made on one device and seen on
/// another, the newest edit winning, a deletion that stays deleted, writes that wait offline,
/// and a preset from a newer app that's never written back.
final class LibraryPresetTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryPresetTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testAPresetMadeOnOneDeviceReachesTheOther() async throws {
        let (phone, _) = try library("iPhone"), (mac, _) = try library("MacBook")
        let made = try await phone.createPreset(name: "Warm evening", choices: choices, edit: edit)

        let report = try await mac.reconcile()
        XCTAssertEqual(report.changedPresets, [made.id])
        let seen = await mac.presets()
        XCTAssertEqual(seen, [made])
        XCTAssertEqual(seen.first?.edit, edit)
        XCTAssertEqual(seen.first?.choices, choices)
        let again = try await mac.reconcile()
        XCTAssertTrue(again.changedPresets.isEmpty, "nothing new")
    }

    func testTheNewestEditWins() async throws {
        let (phone, _) = try library("iPhone"), (mac, _) = try library("MacBook")
        let made = try await phone.createPreset(name: "Warm", choices: choices, edit: edit)
        try await mac.reconcile()
        clock.advance(1)
        try await mac.updatePreset(made.id, name: "Warmer")
        clock.advance(1)
        var fixed = choices
        fixed[.light] = .fixed
        try await phone.updatePreset(made.id, choices: fixed)

        try await mac.reconcile()
        try await phone.reconcile()
        for library in [phone, mac] {
            let preset = await library.preset(made.id)
            XCTAssertEqual(preset?.name, "Warm", "the phone's later edit carries its whole record")
            XCTAssertEqual(preset?.choices[.light], .fixed)
        }
    }

    func testADeletedPresetStaysDeleted() async throws {
        let (phone, _) = try library("iPhone"), (mac, macGate) = try library("MacBook")
        let made = try await phone.createPreset(name: "Warm", choices: choices, edit: edit)
        try await mac.reconcile()
        // An edit on the Mac while it's offline, then a later delete on the phone.
        await macGate.setFailWrites(true)
        clock.advance(1)
        try await mac.updatePreset(made.id, name: "Warmer")
        clock.advance(1)
        try await phone.deletePreset(made.id)
        await macGate.setFailWrites(false)
        try await mac.reconcile()
        try await phone.reconcile()

        for library in [phone, mac] {
            let live = await library.presets()
            XCTAssertTrue(live.isEmpty)
            let all = await library.presets(includingDeleted: true)
            XCTAssertEqual(all.map(\.deleted), [true], "kept as a marker")
        }
        do {
            try await mac.updatePreset(made.id, name: "Again")
            XCTFail("a deleted preset can't be edited")
        } catch {
            XCTAssertEqual(error as? LibraryError, .unknownPreset(made.id))
        }
    }

    func testAPresetMadeOfflineGoesWhenTheStoreComesBackAndSurvivesARelaunch() async throws {
        let (phone, gate) = try library("iPhone")
        await gate.setFailWrites(true)
        let made = try await phone.createPreset(name: "Warm", choices: choices, edit: edit)
        let pending = await phone.pendingWriteCount
        XCTAssertEqual(pending, 1)
        try await phone.save()

        // Relaunched: the catalog has it, the outbox sends it.
        let (relaunched, _) = try library("iPhone")
        let kept = await relaunched.presets()
        XCTAssertEqual(kept, [made])
        let left = await relaunched.flushOutbox()
        XCTAssertEqual(left, 0)
        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let seen = await mac.presets()
        XCTAssertEqual(seen, [made])
    }

    func testAPresetFromANewerAppIsNeverWrittenBack() async throws {
        let id = UUID()
        let record = SharedRecord.preset(id)
        let made = Preset(id: id, name: "Future", choices: choices, edit: edit,
                          modified: Stamp(date: clock.now, device: DeviceID(name: "iPad")))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: LibraryCoding.encoder().encode(made)) as? [String: Any])
        object["version"] = 99
        let newer = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        try await store.device().writeShared(Data(newer.utf8), as: record)

        let (mac, _) = try library("MacBook")
        try await mac.reconcile()
        let found = await mac.preset(id)
        let preset = try XCTUnwrap(found)
        XCTAssertTrue(preset.isReadOnly)
        XCTAssertEqual(preset.edit, edit, "still applies")
        do {
            try await mac.updatePreset(id, name: "Mine")
            XCTFail("a newer app's preset can't be edited")
        } catch {
            XCTAssertEqual(error as? LibraryError, .readOnly)
        }
        let stored = try await store.device().readShared(record)
        XCTAssertEqual(stored, Data(newer.utf8), "byte for byte")

        // Deleting it writes a marker in this app's format.
        clock.advance(1)
        try await mac.deletePreset(id)
        let live = await mac.presets()
        XCTAssertTrue(live.isEmpty)
        let marker = try await store.device().readShared(record).map { try LibraryCoding.decoder().decode(Preset.self, from: $0) }
        XCTAssertEqual(marker?.deleted, true)
    }

    func testAPresetKeepsItsEditThroughTheStore() throws {
        let preset = Preset(name: "Warm", choices: choices, edit: edit, modified: Stamp(date: clock.now, device: DeviceID(name: "Mac")))
        let read = try LibraryCoding.decoder().decode(Preset.self, from: LibraryCoding.encoder().encode(preset))
        XCTAssertEqual(read, preset)
        XCTAssertFalse(read.isReadOnly)
    }

    /// A provider's copy of a preset in a Local folder ("preset-X (1).json") is settled into
    /// the preset's own file: the newer wins and the copy goes.
    func testAFolderCopyOfAPresetIsSettled() async throws {
        let root = temp.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FolderStore(folder: LibraryFolder(root: root), stateDirectory: nil)
        let older = Preset(name: "Old", choices: choices, edit: edit, modified: Stamp(date: clock.now, device: DeviceID(name: "A")))
        var newer = older
        newer.name = "New"
        newer.modified = Stamp(date: clock.now.addingTimeInterval(5), device: DeviceID(name: "B"))
        let presets = root.appendingPathComponent(LibraryFolder.presetsFolderName)
        try FileManager.default.createDirectory(at: presets, withIntermediateDirectories: true)
        try LibraryCoding.encoder().encode(older).write(to: presets.appendingPathComponent(older.record.fileName))
        let copyName = "preset-\(older.id.uuidString) (1).json"
        try LibraryCoding.encoder().encode(newer).write(to: presets.appendingPathComponent(copyName))

        let changes = try await store.changes()
        let reported = try changes.shared[older.record].map { try LibraryCoding.decoder().decode(Preset.self, from: $0) }
        XCTAssertEqual(reported?.name, "New")
        XCTAssertEqual(changes.conflictsResolved, 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: presets.path)
        XCTAssertEqual(left, [older.record.fileName])
        let quiet = try await store.changes()
        XCTAssertTrue(quiet.shared.isEmpty)
    }

    /// Two Drive files for one preset (written on two devices before search found the other):
    /// settled into the one with the lowest ID, the newer preset winning, and the other trashed.
    func testTwoDriveFilesForOnePresetBecomeOne() async throws {
        let drive = FakeDrive()
        func device(_ name: String) -> DriveStore {
            let client = DriveClient(transport: drive, tokens: FakeTokens(),
                                     retry: DriveRetryPolicy(maxAttempts: 2, baseDelay: 0.001, sleep: { _ in }))
            return DriveStore(client: client, stateDirectory: nil, cacheDirectory: temp.appendingPathComponent("\(name)-cache"))
        }
        let phone = device("iPhone")
        let older = Preset(name: "Old", choices: choices, edit: edit, modified: Stamp(date: clock.now, device: DeviceID(name: "A")))
        var newer = older
        newer.name = "New"
        newer.modified = Stamp(date: clock.now.addingTimeInterval(5), device: DeviceID(name: "B"))
        try await phone.writeShared(LibraryCoding.encoder().encode(older), as: older.record)
        // Another device that didn't find it makes its own file.
        let folder = try XCTUnwrap(drive.folder(named: DriveStore.presetsName))
        let client = DriveClient(transport: drive, tokens: FakeTokens())
        _ = try await client.create(older.record.fileName, parent: folder.id, appProperties: ["record": older.record.fileName],
                                    data: LibraryCoding.encoder().encode(newer), mimeType: "application/json")

        let mac = device("MacBook")
        let changes = try await mac.changes()
        let reported = try changes.shared[older.record].map { try LibraryCoding.decoder().decode(Preset.self, from: $0) }
        XCTAssertEqual(reported?.name, "New")
        XCTAssertEqual(drive.liveFiles(in: DriveStore.presetsName).count, 1)
        let read = try await phone.readShared(older.record).map { try LibraryCoding.decoder().decode(Preset.self, from: $0) }
        XCTAssertEqual(read?.name, "New")
    }

    /// Presets are small, so Drive keeps their bytes with its sync state: reading one again,
    /// even after a relaunch, downloads nothing unless another device changed it.
    func testDriveKeepsPresetsSoReadingOneDownloadsNothing() async throws {
        let drive = FakeDrive()
        func device(_ name: String) -> DriveStore {
            let client = DriveClient(transport: drive, tokens: FakeTokens(),
                                     retry: DriveRetryPolicy(maxAttempts: 2, baseDelay: 0.001, sleep: { _ in }))
            return DriveStore(client: client, stateDirectory: temp.appendingPathComponent("\(name)-state"),
                              cacheDirectory: temp.appendingPathComponent("\(name)-cache"))
        }
        let phone = device("iPhone"), mac = device("MacBook")
        let preset = Preset(name: "One", choices: choices, edit: edit, modified: Stamp(date: clock.now, device: DeviceID(name: "A")))
        let data = try LibraryCoding.encoder().encode(preset)
        try await phone.writeShared(data, as: preset.record)
        _ = try await mac.changes()
        try await mac.saveState()

        drive.resetRequests()
        let read = try await mac.readShared(preset.record)
        let written = try await phone.readShared(preset.record)
        let relaunched = try await device("MacBook").readShared(preset.record)
        XCTAssertEqual([read, written, relaunched], [data, data, data])
        XCTAssertEqual(drive.downloads(in: DriveStore.presetsName), 0)

        var renamed = preset
        renamed.name = "Two"
        renamed.modified = Stamp(date: clock.now.addingTimeInterval(5), device: DeviceID(name: "A"))
        try await phone.writeShared(LibraryCoding.encoder().encode(renamed), as: preset.record)
        drive.resetRequests()
        let fresh = try await mac.readShared(preset.record).map { try LibraryCoding.decoder().decode(Preset.self, from: $0) }
        XCTAssertEqual(fresh?.name, "Two")
        XCTAssertEqual(drive.downloads(in: DriveStore.presetsName), 1)
    }

    func testAPresetKeepsItsChoicesAsItAppliesThem() async throws {
        let (mac, _) = try library("MacBook")
        var noAuto = edit
        noAuto.auto = nil
        var asked = choices
        asked.newVariant = true
        let made = try await mac.createPreset(name: "", choices: asked, edit: noAuto)
        XCTAssertEqual(made.choices[.light], .fixed, "no baseline to compare with: Auto is kept as Fixed")
        XCTAssertEqual(made.choices[.look], .fixed)
        XCTAssertFalse(made.choices.newVariant, "a preset lands on main variants")
        XCTAssertEqual(made.displayName, "Untitled Preset")
        XCTAssertEqual(made.groupsLine, "Look · Light Fixed · White Balance Fixed · Color Fixed · Regions Fixed · Faces Fixed · Detail Fixed")

        let edited = try await mac.updatePreset(made.id, choices: asked)
        XCTAssertEqual(edited.choices, made.choices, "editing keeps them so too")
    }

    // MARK: Helpers

    var choices: PasteChoices {
        PasteChoices([.look: .fixed, .light: .auto, .whiteBalance: .auto, .geometry: .off], gradients: true)
    }

    var edit: CopiedEdit {
        var settings = EditSettings()
        settings.exposure = 0.4
        settings.temperature = 5600
        var auto = EditSettings()
        auto.exposure = 0.1
        return CopiedEdit(settings: settings, auto: auto, asShot: .init(kelvin: 5200, tint: 3),
                          size: CGSize(width: 6000, height: 4000), camera: "X-T1")
    }

    func library(_ name: String) throws -> (LightsmithLibrary, GatedStore) {
        let gate = GatedStore(store.device())
        let library = try LightsmithLibrary(store: gate, catalogDirectory: temp.appendingPathComponent("\(name)-catalog"),
                                         device: DeviceID(name: name), now: clock.read)
        return (library, gate)
    }
}
