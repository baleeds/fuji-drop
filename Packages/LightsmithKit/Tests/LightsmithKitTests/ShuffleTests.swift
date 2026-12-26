import GRDB
@testable import LightsmithKit
import XCTest

/// Shuffle (docs/SHUFFLE-PLAN.md): the pool, the day's photos, skips, the streak, the variant.
final class ShuffleTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var store: MemoryStore!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("ShuffleTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        // Midday, so a day's steps stay on the same day in any time zone near this one.
        clock = TestClock(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 12))!)
        store = MemoryStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: The pool

    func testThePoolTakesGoodUneditedRAWsAndTheBestOfEachBurst() async throws {
        let phone = try library("iPhone")
        let good = try await keep(phone, 1)
        let weak = try await keep(phone, 2)
        let clipped = try await keep(phone, 3)
        let utility = try await keep(phone, 4)
        let edited = try await keep(phone, 5)
        let merged = try await keep(phone, 6, kind: .merged)
        let jpeg = try await keep(phone, 7, kind: .jpeg)
        // A burst: three frames a second apart; the middle one is the best.
        let burst = [try await keep(phone, 8, at: 8000), try await keep(phone, 9, at: 8001), try await keep(phone, 10, at: 8002)]
        // Another burst, one of which was edited: none of it.
        let editedBurst = [try await keep(phone, 11, at: 9000), try await keep(phone, 12, at: 9001)]
        var settings = EditSettings()
        settings.exposure = 0.3
        for key in [edited, editedBurst[1]] {
            try await phone.updateVariant(await phone.mainVariant(of: key)!.id, of: key, settings: settings)
        }
        try await index(phone, [good, utility, edited, merged, jpeg, editedBurst[0], editedBurst[1], burst[0], burst[2]])
        try await index(phone, [burst[1]], aesthetics: 0.8)
        try await index(phone, [weak], aesthetics: 0.5)
        try await index(phone, [clipped], highlights: 0.05)
        try await index(phone, [utility], utility: true)

        let candidates = try phone.database.shuffleCandidates()
        XCTAssertEqual(Set(candidates.map(\.key)), Set([good, edited] + burst + editedBurst),
                       "the gate leaves out weak, clipped, utility, merged and JPEG photos")
        XCTAssertEqual(Set(Shuffle.pool(candidates, offered: [])), [good, burst[1]])
        XCTAssertEqual(Shuffle.pool(candidates, offered: [burst[1]]), [good], "a burst offered once is done with")
    }

    func testTheDaysOrderIsTheSameEverywhereAndDiffersByDay() {
        let keys = (1...50).map { "X-T1/DSCF\($0)" }
        XCTAssertEqual(Shuffle.order(keys, day: "2026-12-26"), Shuffle.order(keys.reversed(), day: "2026-12-26"))
        XCTAssertNotEqual(Shuffle.order(keys, day: "2026-12-26"), Shuffle.order(keys, day: "2026-12-27"))
        XCTAssertEqual(Shuffle.day("2026-12-31", adding: 1), "2027-01-01")
        XCTAssertEqual(Shuffle.day("2026-03-01", adding: -1), "2026-02-28")
        XCTAssertEqual(SharedRecord(fileName: "shuffle-2026-12-26.json"), .shuffleDay("2026-12-26"))
        XCTAssertNil(SharedRecord(fileName: "shuffle-26-12-2026.json"))
    }

    // MARK: The day

    func testTwoDevicesOfferTheSamePhotoAndAgreeAfterASync() async throws {
        let phone = try library("iPhone")
        let keys = try await keepAndIndex(phone, 1...8)
        let mac = try library("Mac")
        try await mac.reconcile()
        await mac.updateMirror()
        try await index(mac, keys)

        // Each before seeing the other's day.
        let onPhone = try await phone.shuffleToday()
        let onMac = try await mac.shuffleToday()
        XCTAssertNotNil(onPhone.offer)
        XCTAssertEqual(onPhone.offer?.key, onMac.offer?.key)

        // The phone skips; the Mac sees the phone's day once it syncs.
        let skipped = try await phone.skipShuffle(.notGood)
        try await mac.reconcile()
        let synced = try await mac.shuffleToday()
        XCTAssertEqual(synced.offer?.key, skipped.offer?.key)
        XCTAssertEqual(synced.chance, 2)
    }

    func testADoneDayBeatsALaterSkipFromADeviceThatHadntSynced() async throws {
        let phone = try library("iPhone")
        let keys = try await keepAndIndex(phone, 1...8)
        let mac = try library("Mac")
        try await mac.reconcile()
        await mac.updateMirror()
        try await index(mac, keys)
        _ = try await phone.shuffleToday()
        try await mac.reconcile()

        // The Mac edits today's photo; the phone, not synced since, skips it later.
        var settings = EditSettings()
        settings.exposure = 0.2
        let ref = try await mac.shuffleVariant()
        try await mac.updateVariant(ref.id, of: ref.key, settings: settings)
        clock.advance(60)
        _ = try await phone.skipShuffle(.notGood)

        try await phone.reconcile()
        try await mac.reconcile()
        let onPhone = try await phone.shuffleToday()
        let onMac = try await mac.shuffleToday()
        XCTAssertTrue(onPhone.isDone)
        XCTAssertTrue(onMac.isDone)
        XCTAssertEqual(onPhone.offer?.key, ref.key)
    }

    func testAPhotoEditedThroughShuffleComesBackAsARematch() async throws {
        let phone = try library("iPhone")
        let key = try await keep(phone, 1)
        try await index(phone, [key])
        let first = try await phone.shuffleToday()
        XCTAssertEqual(first.offer?.key, key)
        var settings = EditSettings()
        settings.exposure = 0.2
        let ref = try await phone.shuffleVariant()
        try await phone.updateVariant(ref.id, of: key, settings: settings)
        await phone.updateMirror()

        clock.advance(86400 * 366)
        let rematch = try await phone.shuffleToday()
        XCTAssertEqual(rematch.offer?.key, key)
        XCTAssertEqual(rematch.offer?.rematch, true)
        clock.advance(86400)
        let after = try await phone.shuffleToday()
        XCTAssertNil(after.offer, "a photo is rematched once")
    }

    func testTwoSkipsThenTheLastChanceCantBeSkipped() async throws {
        let phone = try library("iPhone")
        try await keepAndIndex(phone, 1...6)
        let first = try await phone.shuffleToday()
        XCTAssertEqual(first.chance, 1)
        XCTAssertTrue(first.canSkip)
        let second = try await phone.skipShuffle(.duplicate)
        let third = try await phone.skipShuffle(.private)
        XCTAssertEqual(third.chance, 3)
        XCTAssertFalse(third.canSkip)
        XCTAssertEqual(Set([first, second, third].compactMap(\.offer?.key)).count, 3)
        do {
            _ = try await phone.skipShuffle(.notGood)
            XCTFail("the last chance can't be skipped")
        } catch {
            XCTAssertEqual(error as? LibraryError, .shuffleUnavailable)
        }
        let again = try await phone.shuffleToday()
        XCTAssertEqual(again.offer?.key, third.offer?.key, "the same photo all day")
    }

    func testAnOfferedPhotoDeletedGivesWayToTheNextWithoutUsingAChance() async throws {
        let phone = try library("iPhone")
        try await keepAndIndex(phone, 1...4)
        _ = try await phone.shuffleToday()
        _ = try await phone.skipShuffle(.duplicate)
        let second = try await phone.shuffleToday()
        let gone = try XCTUnwrap(second.offer?.key)
        try await phone.deletePhoto(gone)
        await phone.updateMirror()
        let after = try await phone.shuffleToday()
        XCTAssertNotNil(after.offer)
        XCTAssertNotEqual(after.offer?.key, gone)
        XCTAssertEqual(after.chance, 2, "the deleted photo doesn't count as a chance")
        XCTAssertTrue(after.canSkip)
    }

    func testNotNowComesBackAfterNinetyDaysAndOtherSkipsNever() async throws {
        let phone = try library("iPhone")
        try await keepAndIndex(phone, 1...2)
        let later = try await phone.shuffleToday()
        let never = try await phone.skipShuffle(.notNow)
        XCTAssertFalse(never.canSkip, "nothing left to offer after it")
        do {
            _ = try await phone.skipShuffle(.notGood)
            XCTFail("a skip into nothing")
        } catch {
            XCTAssertEqual(error as? LibraryError, .shuffleUnavailable)
        }

        clock.advance(86400)
        let tomorrow = try await phone.shuffleToday()
        XCTAssertNil(tomorrow.offer)
        clock.advance(86400 * 88)
        let day89 = try await phone.shuffleToday()
        XCTAssertNil(day89.offer, "not before 90 days")
        clock.advance(86400)
        let day90 = try await phone.shuffleToday()
        XCTAssertEqual(day90.offer?.key, later.offer?.key)
        XCTAssertNotEqual(day90.offer?.key, never.offer?.key)
    }

    // MARK: Editing and the streak

    func testAnEditDoesTheDayAndTheStreakCountsDaysInARow() async throws {
        let phone = try library("iPhone")
        try await keepAndIndex(phone, 1...6)
        var settings = EditSettings()
        settings.exposure = 0.2

        func edit() async throws -> ShuffleToday {
            let ref = try await phone.shuffleVariant()
            try await phone.updateVariant(ref.id, of: ref.key, settings: settings)
            return try await phone.shuffleToday()
        }
        let day1 = try await phone.shuffleToday()
        XCTAssertEqual(day1.streak, 0)
        let ref = try await phone.shuffleVariant()
        let mainID = await phone.mainVariant(of: ref.key)?.id
        XCTAssertEqual(ref.id, mainID, "an unedited photo is edited on its main variant")
        let done1 = try await edit()
        XCTAssertTrue(done1.isDone)
        XCTAssertFalse(done1.canSkip)
        XCTAssertEqual(done1.streak, 1)

        clock.advance(86400)
        let day2 = try await phone.shuffleToday()
        XCTAssertFalse(day2.isDone)
        XCTAssertEqual(day2.streak, 1, "today isn't missed until it's over")
        let done2 = try await edit()
        XCTAssertEqual(done2.streak, 2)

        clock.advance(86400 * 2)
        let day4 = try await phone.shuffleToday()
        XCTAssertEqual(day4.streak, 0, "a day not edited breaks it")
        let done4 = try await edit()
        XCTAssertEqual(done4.streak, 1)

        // Past Shuffles: the days done, newest first, each on the variant edited; the day
        // missed isn't there.
        let past = await phone.shufflePast()
        XCTAssertEqual(past.map(\.day), ["2026-12-29", "2026-12-27", "2026-12-26"])
        XCTAssertEqual(past.last?.ref, ref)
        XCTAssertEqual(past.first?.date.map { Shuffle.day(of: $0) }, "2026-12-29")
        // A day whose variant is gone leaves the list.
        let gone = past[1]
        try await phone.deletePhoto(gone.key)
        let after = await phone.shufflePast().map(\.day)
        XCTAssertEqual(after, ["2026-12-29", "2026-12-26"])

        // The streak survives a reopen (the days are in the catalog).
        try await phone.save()
        let reopened = try library("iPhone")
        let state = try await reopened.shuffleToday()
        XCTAssertEqual(state.streak, 1)
    }

    func testAnEmptyPoolOffersARematchOnANewVariant() async throws {
        let phone = try library("iPhone")
        let key = try await keep(phone, 1)
        var settings = EditSettings()
        settings.exposure = 0.4
        let main = await phone.mainVariant(of: key)!.id
        try await phone.updateVariant(main, of: key, settings: settings)
        await phone.updateMirror()
        try await phone.save()

        let tooSoon = try await phone.shuffleToday()
        XCTAssertNil(tooSoon.offer, "edited less than a year ago")
        clock.advance(86400 * 366)
        let today = try await phone.shuffleToday()
        XCTAssertEqual(today.offer?.key, key)
        XCTAssertEqual(today.offer?.rematch, true)

        let ref = try await phone.shuffleVariant()
        XCTAssertNotEqual(ref.id, main, "a rematch gets a new variant")
        let name = await phone.variant(ref.id, of: key)?.name
        XCTAssertTrue(name?.hasPrefix("Shuffle ") == true)
        let again = try await phone.shuffleVariant()
        XCTAssertEqual(again, ref, "the same variant all day")

        settings.exposure = 0.1
        try await phone.updateVariant(main, of: key, settings: settings)
        let notYet = try await phone.shuffleToday()
        XCTAssertFalse(notYet.isDone, "an edit of the first variant isn't the rematch")
        try await phone.updateVariant(ref.id, of: key, settings: settings)
        let done = try await phone.shuffleToday()
        XCTAssertTrue(done.isDone)
    }

    // MARK: Helpers

    private func library(_ name: String) throws -> LightsmithLibrary {
        try LightsmithLibrary(store: store.device(), catalogDirectory: temp.appendingPathComponent("\(name)-catalog"),
                              device: DeviceID(name: name), now: clock.read)
    }

    /// Keeps photo `n`, taken `at` seconds after a fixed time (by default an hour apart from
    /// the others, so it's its own burst).
    @discardableResult
    private func keep(_ library: LightsmithLibrary, _ n: Int, at seconds: TimeInterval? = nil,
                      kind: Original.Kind = .raf) async throws -> String {
        let bytes = 1000 + n
        let dir = temp.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("DSCF\(n).RAF")
        try Data(repeating: UInt8(truncatingIfNeeded: bytes), count: bytes).write(to: url)
        let taken = Date(timeIntervalSince1970: 1_600_000_000 + (seconds ?? Double(n) * 3600))
        let request = KeepRequest(key: "DSCF\(n).RAF-\(bytes)", name: "DSCF\(n)", captureDate: taken, original: url,
                                  kind: kind, settings: EditSettings(), variantName: "Auto")
        return try await library.keep(request).key
    }

    @discardableResult
    private func keepAndIndex(_ library: LightsmithLibrary, _ range: ClosedRange<Int>) async throws -> [String] {
        var keys: [String] = []
        for n in range { keys.append(try await keep(library, n)) }
        try await index(library, keys)
        return keys
    }

    /// Writes an index row for each of `keys`, on its main variant's current change, then saves
    /// the catalog (the pool reads its records for the original's kind).
    private func index(_ library: LightsmithLibrary, _ keys: [String], aesthetics: Float = 0.7,
                       highlights: Float = 0, utility: Bool = false) async throws {
        await library.updateMirror()
        let photos = try library.mirroredPhotos()
        for key in keys {
            let row = PhotoAnalysis(key: key, version: PhotoAnalysis.currentVersion, change: photos[key]!.main!.change,
                                    previewPixels: 1920, analysedAt: Date(timeIntervalSince1970: 1), device: "Test",
                                    aesthetics: aesthetics, isUtility: utility, sharpness: 1, faceQuality: nil, faceCount: 0,
                                    eyesOpen: nil, shadowsClipped: 0, highlightsClipped: highlights, brightness: 0.5,
                                    saturation: 0.2, hue: nil, light: nil, keywords: [:], printRevision: nil, print: nil)
            try library.database.write(row)
        }
        try await library.save()
    }
}
