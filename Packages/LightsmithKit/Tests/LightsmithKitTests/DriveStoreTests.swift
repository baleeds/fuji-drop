@testable import LightsmithKit
import XCTest

/// The library engine on the Google Drive store, against a fake Drive in memory: two
/// libraries, each with its own `DriveStore`, on one `FakeDrive` play two devices on one
/// Google account (as `LibraryStoreTests` do on `MemoryStore`), plus what's particular to
/// Drive: resumable uploads, the snapshot, the `headRevisionId` race and rate limits.
final class DriveStoreTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var drive: FakeDrive!
    var stores: [String: DriveStore] = [:]

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("DriveStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        drive = FakeDrive()
        stores = [:]
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: The engine's two-device scenarios (as LibraryStoreTests)

    func testKeepThenAdoptOnTheOtherDevice() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        await stores["iPhone"]!.waitForUploads()
        await phone.cleanStaging()
        let left = await phone.pendingWriteCount
        XCTAssertEqual(left, 0)
        let waiting = await phone.originalsWaitingToUpload
        XCTAssertEqual(waiting, 0, "Drive has it, so the staged copy goes")
        let here = await phone.originalStatus(of: request.key)
        XCTAssertEqual(here, .onDevice, "the uploaded copy is kept as if downloaded")

        let report = try await mac.reconcile()
        XCTAssertEqual(report.added, [request.key])
        let shared = await mac.item(request.key)
        XCTAssertEqual(shared, item)
        let status = await mac.originalStatus(of: request.key)
        XCTAssertEqual(status, .inCloud)
        let original = try await stores["MacBook"]!.downloadOriginal(named: item.original.fileName, of: item)
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: request.original))
        let downloaded = await mac.originalStatus(of: request.key)
        XCTAssertEqual(downloaded, .onDevice)

        // Keeping the same frame on the Mac adopts it: no second variant.
        let again = try await mac.keep(request)
        XCTAssertEqual(again, item)
        let variants = await mac.variants(of: request.key)
        XCTAssertEqual(variants.count, 1)

        // The layout in My Drive.
        XCTAssertNotNil(drive.folder(named: DriveStore.libraryFolderName))
        XCTAssertEqual(drive.liveFiles(in: "Originals").map(\.name), ["DSCF1.RAF"])
        XCTAssertEqual(drive.liveFiles(in: "Originals").first?.appProperties["key"], request.key)
        XCTAssertEqual(drive.liveFiles(in: "Records").map(\.name), ["DSCF1.json"])
    }

    func testALongCatchUpArrivesInBatches() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        try await mac.reconcile()
        let count = DriveStore.arrivingBatch * 2 + 30
        for n in 1...count { _ = try await phone.keep(try keepRequest(n)) }
        await phone.flushOutbox()
        XCTAssertEqual(drive.recordCount, count)

        let batches = Batches()
        let report = try await mac.reconcile(arrived: { n in await batches.add(n) })
        XCTAssertEqual(report.added.count, count, "each once, though the batches came first")
        XCTAssertEqual(report.filesRead, count)
        let sizes = await batches.sizes
        // The last batch comes with the result.
        XCTAssertEqual(sizes, [DriveStore.arrivingBatch, DriveStore.arrivingBatch])
        let items = await mac.items
        XCTAssertEqual(items.count, count)
        // Nothing left over: the next pass reads nothing.
        let again = try await mac.reconcile()
        XCTAssertEqual(again.filesRead, 0)
        XCTAssertTrue(again.added.isEmpty)
    }

    actor Batches {
        var sizes: [Int] = []
        func add(_ n: Int) { sizes.append(n) }
    }

    func testSameFrameKeptOnBothBeforeEitherSyncs() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        // The phone keeps offline; the Mac keeps the same frame before the phone's arrives.
        drive.failWrites = true
        let request = try keepRequest(1)
        let a = try await phone.keep(request)
        drive.failWrites = false
        clock.advance(5)
        let b = try await mac.keep(request)
        await phone.flushOutbox()
        await stores["iPhone"]!.waitForUploads()
        await stores["MacBook"]!.waitForUploads()
        try await settle(phone, mac)
        for library in [phone, mac] {
            let variants = await library.variants(of: request.key)
            XCTAssertEqual(Set(variants.map(\.id)), [a.mainVariant, b.mainVariant])
        }
        XCTAssertEqual(drive.recordCount, 1)
        XCTAssertEqual(drive.liveFiles(in: "Originals").count, 1, "one copy of the original")
    }

    func testNewerEditWinsWhicheverWritesLast() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await settle(phone, mac)

        drive.failWrites = true
        clock.advance(10)
        var older = EditSettings()
        older.exposure = 0.2
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: older)
        drive.failWrites = false
        clock.advance(10)
        var newer = EditSettings()
        newer.exposure = 0.9
        try await mac.updateVariant(item.mainVariant, of: request.key, settings: newer)
        await phone.flushOutbox()
        try await settle(phone, mac)
        for library in [phone, mac] {
            let variant = await library.variant(item.mainVariant, of: request.key)
            XCTAssertEqual(variant?.settings.exposure, 0.9)
        }
    }

    func testDifferentVariantsAndExportsAllSurvive() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await settle(phone, mac)

        clock.advance(10)
        try await phone.recordExport(of: request.key, variant: item.mainVariant, destination: .share, preset: .standard)
        clock.advance(10)
        var edit = EditSettings()
        edit.exposure = 1
        try await mac.updateVariant(item.mainVariant, of: request.key, settings: edit)
        let bw = try await mac.createVariant(of: request.key, name: "B&W", settings: EditSettings())
        try await settle(phone, mac)
        for library in [phone, mac] {
            let variants = await library.variants(of: request.key)
            XCTAssertEqual(variants.map(\.id), [item.mainVariant, bw.id])
            let main = await library.variant(item.mainVariant, of: request.key)
            XCTAssertEqual(main?.settings.exposure, 1)
            XCTAssertEqual(main?.exports.map(\.destination), [.share])
            let state = await library.exportState(of: request.key, variant: item.mainVariant)
            XCTAssertEqual(state, .changedSinceExport)
        }
        XCTAssertEqual(drive.recordCount, 1, "one file per photo, whatever its variants")
    }

    func testDeletedPhotoGoesEverywhereButNotAKeepMeanwhile() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let one = try keepRequest(1), two = try keepRequest(2)
        try await phone.keep(one)
        try await phone.keep(two)
        await stores["iPhone"]!.waitForUploads()
        try await settle(phone, mac)

        try await mac.deletePhoto(one.key)
        let report = try await phone.reconcile()
        XCTAssertEqual(report.removed, [one.key])
        let keys = await phone.keys
        XCTAssertEqual(keys, [two.key])
        XCTAssertEqual(drive.recordCount, 1)
        XCTAssertEqual(drive.liveFiles(in: "Originals").map(\.name), ["DSCF2.RAF"], "trashed with its photo")
    }

    func testNameTakenByAnotherFrame() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let first = try keepRequest(1)
        var other = try keepRequest(1, size: 77)
        other.key = "DSCF1.RAF-77"
        try await phone.keep(first)
        let second = try await phone.keep(other)
        XCTAssertEqual(second.name, "DSCF1-2")
        XCTAssertEqual(second.original.fileName, "DSCF1-2.RAF")

        // Another device, which hasn't synced, finds the names taken in Drive (any day).
        var third = try keepRequest(1, size: 88)
        third.key = "DSCF1.RAF-88"
        third.captureDate = clock.now.addingTimeInterval(-90 * 86400)
        let fromMac = try await mac.keep(third)
        XCTAssertEqual(fromMac.name, "DSCF1-3")
    }

    func testOriginalsWaitForWiFiButRecordsDoNot() async throws {
        let phone = try library("iPhone", cellular: false), mac = try library("MacBook", cellular: false)
        let phoneStore = stores["iPhone"]!
        drive.onCellular = true
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        await phoneStore.waitForUploads()
        let waiting = await phone.originalStatus(of: request.key)
        XCTAssertEqual(waiting, .waitingToUpload)
        let error = await phoneStore.lastUploadError
        XCTAssertEqual(error as? DriveError, .waitingForWiFi)
        try await mac.reconcile()
        let arrived = await mac.item(request.key)
        XCTAssertEqual(arrived, item, "the record went on cellular")

        // On Wi-Fi it goes; back on cellular, the Mac fetches it only when asked.
        drive.onCellular = false
        await phoneStore.resumeUploads()
        await phoneStore.waitForUploads()
        drive.onCellular = true
        try await mac.reconcile()
        let macStore = stores["MacBook"]!
        do {
            _ = try await macStore.downloadOriginal(named: item.original.fileName, of: item, asked: false)
            XCTFail("a preview's download waits for Wi-Fi")
        } catch DriveError.waitingForWiFi {}
        let asked = try await macStore.downloadOriginal(named: item.original.fileName, of: item)
        XCTAssertEqual(try Data(contentsOf: asked), try Data(contentsOf: request.original))
    }

    func testStagedUntilTheStoreHasIt() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let phoneStore = stores["iPhone"]!
        // Uploads can't get through.
        drive.fail(.network, times: 1000) { $0.url.path.hasPrefix("/upload/session/") }
        let request = try keepRequest(1)
        try await phone.keep(request)
        await phoneStore.waitForUploads()
        let waiting = await phone.originalStatus(of: request.key)
        XCTAssertEqual(waiting, .waitingToUpload)
        let staged = await phone.originalsWaitingToUpload
        XCTAssertEqual(staged, 1)
        let pending = await phoneStore.pendingUploads()
        XCTAssertEqual(pending.map(\.fileName), ["DSCF1.RAF"])

        drive.clearFailures()
        await phoneStore.resumeUploads()
        await phoneStore.waitForUploads()
        await phone.cleanStaging()
        let stored = await phone.originalStatus(of: request.key)
        XCTAssertEqual(stored, .onDevice)
        let left = await phone.originalsWaitingToUpload
        XCTAssertEqual(left, 0)

        // The record reaches the Mac but the original never does: on its way, then missing.
        for file in drive.liveFiles(in: "Originals") { drive.trash(file.id) }
        try await mac.reconcile()
        let arriving = await mac.originalStatus(of: request.key)
        XCTAssertEqual(arriving, .notArrivedYet)
        let grace = await mac.arrivalGrace
        clock.advance(grace + 1)
        let missing = await mac.originalStatus(of: request.key)
        XCTAssertEqual(missing, .missing)
    }

    func testOutboxWaitsForTheStore() async throws {
        let phone = try library("iPhone")
        drive.failWrites = true
        let request = try keepRequest(1)
        try await phone.keep(request)
        let pending = await phone.pendingWriteCount
        XCTAssertEqual(pending, 3)   // original, variant, item
        XCTAssertEqual(drive.recordCount, 0)

        drive.failWrites = false
        let left = try await phone.reconcile()
        XCTAssertTrue(left.removed.isEmpty)
        let after = await phone.pendingWriteCount
        XCTAssertEqual(after, 0)
        XCTAssertEqual(drive.recordCount, 1)
    }

    // MARK: Drive itself

    func testInterruptedUploadResumesFromGooglesOffsetAfterARelaunch() async throws {
        let phone = try library("iPhone")
        let size = 2000
        let request = try keepRequest(1, size: size)
        // Three chunks (300 bytes each) arrive; the fourth is cut off after 100 bytes, then the
        // connection stays down.
        var chunks = 0
        drive.fail(.partialThenNetwork(100), times: 1) { r in
            guard r.url.path.hasPrefix("/upload/session/"), r.body?.isEmpty == false else { return false }
            chunks += 1
            return chunks == 4
        }
        drive.fail(.network, times: 1000) { r in r.url.path.hasPrefix("/upload/session/") && chunks >= 4 }
        try await phone.keep(request)
        let store = stores["iPhone"]!
        await store.waitForUploads()
        let pending = await store.pendingUploads()
        XCTAssertEqual(pending.count, 1)
        XCTAssertNotNil(pending.first?.sessionURI)
        XCTAssertEqual(pending.first?.confirmed, 900, "saved after each confirmed chunk")
        XCTAssertEqual(drive.sessionBytes(), [1000], "Google has a little more than was confirmed")
        let notYet = await phone.originalStatus(of: request.key)
        XCTAssertEqual(notYet, .waitingToUpload)
        try await phone.save()

        // A relaunch: new library and store on the same directories. Google says what it has
        // and only the rest goes.
        drive.clearFailures()
        drive.resetRequests()
        stores["iPhone"] = nil
        let relaunched = try library("iPhone")
        let again = stores["iPhone"]!
        await again.resumeUploads()
        await again.waitForUploads()
        let sessionPuts = drive.requests.filter { $0.url.path.hasPrefix("/upload/session/") }
        XCTAssertEqual(sessionPuts.first?.header("Content-Range"), "bytes */\(size)", "asks Google first")
        XCTAssertEqual(sessionPuts.compactMap(\.body).reduce(0) { $0 + $1.count }, size - 1000, "sends only the rest")
        XCTAssertFalse(drive.requests.contains { $0.query("uploadType") == "resumable" }, "same session")
        XCTAssertEqual(drive.liveFiles(in: "Originals").first?.content, try Data(contentsOf: request.original))
        await relaunched.cleanStaging()
        let done = await relaunched.originalStatus(of: request.key)
        XCTAssertEqual(done, .onDevice)
        let left = await again.pendingUploads()
        XCTAssertTrue(left.isEmpty)
    }

    func testExpiredUploadSessionStartsAgain() async throws {
        let phone = try library("iPhone")
        let request = try keepRequest(1, size: 1000)
        drive.fail(.network, times: 1000) { r in r.url.path.hasPrefix("/upload/session/") && r.body?.isEmpty == false }
        try await phone.keep(request)
        let store = stores["iPhone"]!
        await store.waitForUploads()
        drive.clearFailures()
        drive.expireSessions()
        await store.resumeUploads()
        await store.waitForUploads()
        XCTAssertEqual(drive.liveFiles(in: "Originals").first?.content, try Data(contentsOf: request.original))
        let state = await phone.originalStatus(of: request.key)
        XCTAssertNotEqual(state, .missing)
    }

    func testBackgroundHandOff() async throws {
        let phone = try library("iPhone")
        let request = try keepRequest(1, size: 1000)
        var chunks = 0
        drive.fail(.network, times: 1000) { r in
            guard r.url.path.hasPrefix("/upload/session/"), r.body?.isEmpty == false else { return false }
            chunks += 1
            return chunks > 1
        }
        try await phone.keep(request)
        let store = stores["iPhone"]!
        await store.waitForUploads()
        let pending = await store.suspendUploads()
        XCTAssertEqual(pending.first?.confirmed, 300)
        let transfer = try await store.backgroundTransfer(for: pending[0].id)
        XCTAssertEqual(transfer?.request.value(forHTTPHeaderField: "Content-Range"), "bytes 300-999/1000")
        XCTAssertEqual(try transfer.map { try Data(contentsOf: $0.body) }, try Data(contentsOf: request.original).subdata(in: 300..<1000))
        // Paused: nothing goes in the foreground meanwhile.
        drive.clearFailures()
        try await phone.reconcile()
        await store.waitForUploads()
        let still = await store.pendingUploads()
        XCTAssertEqual(still.count, 1)
        await store.resumeUploads()
        await store.waitForUploads()
        let none = await store.pendingUploads()
        XCTAssertTrue(none.isEmpty)
    }

    func testNewDeviceStartsFromTheSnapshot() async throws {
        let phone = try library("iPhone")
        var keys: [String] = []
        for n in 1...3 {
            let item = try await phone.keep(try keepRequest(n))
            keys.append(item.key)
        }
        try await phone.reconcile()
        let written = try await stores["iPhone"]!.writeSnapshot()
        XCTAssertEqual(written, 3)
        // After the snapshot: one more photo, and an edit to one already in it.
        let late = try await phone.keep(try keepRequest(4))
        clock.advance(10)
        var edit = EditSettings()
        edit.exposure = 0.7
        let first = await phone.item(keys[0])!
        try await phone.updateVariant(first.mainVariant, of: keys[0], settings: edit)
        try await phone.storePreview(previewBytes("preview"), for: VariantRef(key: keys[1], id: (await phone.item(keys[1]))!.mainVariant))
        await phone.flushOutbox()

        drive.resetRequests()
        let mac = try library("MacBook")
        let report = try await mac.reconcile()
        XCTAssertEqual(Set(report.added), Set(keys + [late.key]))
        let edited = await mac.variant(first.mainVariant, of: keys[0])
        XCTAssertEqual(edited?.settings.exposure, 0.7)
        XCTAssertEqual(drive.downloads(in: "Records"), 2, "only the records changed since the snapshot")
        XCTAssertFalse(drive.requests.contains { $0.query("q")?.contains("'\(drive.folder(named: "Records")!.id)' in parents and trashed") == true },
                       "no listing of Records/")
        XCTAssertTrue(report.previewsChanged.contains(keys[1]))
        let preview = try await stores["MacBook"]!.readPreview(of: (await mac.item(keys[1]))!)
        XCTAssertEqual(preview, previewBytes("preview"))
    }

    func testFirstSyncWithoutSnapshotListsRecords() async throws {
        let phone = try library("iPhone")
        for n in 1...3 { try await phone.keep(try keepRequest(n)) }
        drive.changePageSize = 2
        let mac = try library("MacBook")
        let report = try await mac.reconcile()
        XCTAssertEqual(report.added.count, 3)
        // Later changes come from the feed, page by page.
        try await phone.keep(try keepRequest(4))
        try await phone.keep(try keepRequest(5))
        let next = try await mac.reconcile()
        XCTAssertEqual(next.added.count, 2)
        let unchanged = try await mac.reconcile()
        XCTAssertTrue(unchanged.added.isEmpty && unchanged.updated.isEmpty)
    }

    func testRevisionMovedBetweenReadAndWrite() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await settle(phone, mac)
        let phoneStore = stores["iPhone"]!

        // The phone reads the main variant (read → settle → write)…
        let read = try await phoneStore.read(.variant(item.mainVariant), of: item)
        XCTAssertNotNil(read)
        // …the Mac adds a variant meanwhile, which rewrites the photo's file…
        let bw = try await mac.createVariant(of: request.key, name: "B&W", settings: EditSettings())
        // …and the phone's write sees the revision moved, rereads, and keeps the Mac's variant.
        clock.advance(10)
        var edit = EditSettings()
        edit.exposure = 0.5
        let variant = Variant(id: item.mainVariant, name: "Auto", settings: edit, modified: Stamp(date: clock.now, device: DeviceID(name: "iPhone")))
        try await phoneStore.write(try LibraryCoding.encoder().encode(variant), as: .variant(item.mainVariant), of: item)
        let file = try DriveRecordFile(data: drive.liveFiles(in: "Records")[0].content)
        XCTAssertEqual(Set(file.variants.keys), [item.mainVariant, bw.id])
        let main = try LibraryCoding.decoder().decode(Variant.self, from: file.record(.variant(item.mainVariant))!)
        XCTAssertEqual(main.settings.exposure, 0.5)
    }

    func testSameRecordChangedInTheGapIsSettledByTheMergeRules() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await settle(phone, mac)
        let phoneStore = stores["iPhone"]!
        let older = Variant(id: item.mainVariant, name: "Auto", settings: { var s = EditSettings(); s.exposure = 0.2; return s }(),
                            modified: Stamp(date: clock.now.addingTimeInterval(5), device: DeviceID(name: "iPhone")))

        // Each time the phone checks the file before writing, the Mac sneaks in a newer edit of
        // the same variant first (only once).
        _ = try await phoneStore.read(.variant(item.mainVariant), of: item)
        let macStore = stores["MacBook"]!
        let fired = Flag()
        let newerData = try LibraryCoding.encoder().encode(Variant(id: item.mainVariant, name: "Auto",
                                                                   settings: { var s = EditSettings(); s.exposure = 0.9; return s }(),
                                                                   modified: Stamp(date: clock.now.addingTimeInterval(20), device: DeviceID(name: "MacBook"))))
        let fileId = drive.liveFiles(in: "Records")[0].id
        drive.beforeRequest = { r in
            guard r.method == "GET", r.url.lastPathComponent == fileId, r.query("alt") == nil, fired.set() else { return }
            _ = try? await macStore.read(.variant(item.mainVariant), of: item)
            try? await macStore.write(newerData, as: .variant(item.mainVariant), of: item)
        }
        try await phoneStore.write(try LibraryCoding.encoder().encode(older), as: .variant(item.mainVariant), of: item)
        drive.beforeRequest = nil
        let file = try DriveRecordFile(data: drive.liveFiles(in: "Records")[0].content)
        let main = try LibraryCoding.decoder().decode(Variant.self, from: file.record(.variant(item.mainVariant))!)
        XCTAssertEqual(main.settings.exposure, 0.9, "the newer edit, which arrived in the gap, wins")
        try await settle(phone, mac)
        let phoneSees = await phone.variant(item.mainVariant, of: request.key)
        XCTAssertEqual(phoneSees?.settings.exposure, 0.9)
    }

    func testTwoRecordFilesForOnePhotoAreMerged() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        // Drive's search hasn't caught up: neither device finds the other's file.
        drive.searchLags = true
        let request = try keepRequest(1)
        let a = try await phone.keep(request)
        clock.advance(5)
        let b = try await mac.keep(request)
        XCTAssertEqual(drive.recordCount, 2)
        drive.searchLags = false
        try await settle(phone, mac)
        XCTAssertEqual(drive.recordCount, 1)
        for library in [phone, mac] {
            let variants = await library.variants(of: request.key)
            XCTAssertEqual(Set(variants.map(\.id)), [a.mainVariant, b.mainVariant])
        }
        // Later edits still reach the other device.
        clock.advance(10)
        var edit = EditSettings()
        edit.exposure = 0.4
        try await phone.updateVariant(b.mainVariant, of: request.key, settings: edit)
        try await settle(phone, mac)
        let seen = await mac.variant(b.mainVariant, of: request.key)
        XCTAssertEqual(seen?.settings.exposure, 0.4)
    }

    func testRateLimitsAreRetriedWithBackoff() async throws {
        let waits = Waits()
        let phone = try library("iPhone", sleep: { await waits.add($0) })
        drive.fail(.status(403, reason: "userRateLimitExceeded"), times: 2) { $0.url.path == "/drive/v3/files" }
        drive.fail(.status(429, reason: "rateLimitExceeded"), times: 1) { $0.url.path.hasPrefix("/upload/drive/v3/files") }
        drive.fail(.status(503, reason: "backendError"), times: 1) { $0.url.path == "/drive/v3/changes" }
        drive.fail(.network, times: 1) { $0.url.path.hasPrefix("/drive/v3/files/") }
        let request = try keepRequest(1)
        try await phone.keep(request)
        let report = try await phone.reconcile()
        await stores["iPhone"]!.waitForUploads()
        XCTAssertTrue(report.removed.isEmpty)
        XCTAssertEqual(drive.pendingFailures, 0, "every failure was met and retried")
        let pending = await phone.pendingWriteCount
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(drive.recordCount, 1)
        let delays = await waits.all
        XCTAssertEqual(delays.count, 5)
        XCTAssertLessThan(delays[0], delays[1], "backs off")

        // A rate limit that never ends: it gives up, and the library reads it as unavailable.
        drive.fail(.status(403, reason: "userRateLimitExceeded"), times: 100) { $0.url.path == "/drive/v3/changes" }
        do {
            try await phone.reconcile()
            XCTFail("should give up")
        } catch {
            XCTAssertEqual(error as? LibraryError, .folderUnavailable)
        }
        let why = await stores["iPhone"]!.lastSyncError as? DriveError
        XCTAssertEqual(why, .http(status: 403, reason: "userRateLimitExceeded", message: "userRateLimitExceeded"))
    }

    func testRecordFileKeepsANewerAppsBytesAndFields() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let request = try keepRequest(1)
        let item = try await phone.keep(request)
        try await settle(phone, mac)
        // A newer app adds a field to the file and writes a variant this one can't edit.
        let record = drive.liveFiles(in: "Records")[0]
        var raw = try DriveRecordFile(data: record.content).raw
        raw["futureField"] = ["anything": 1]
        let future = UUID()
        let futureVariant = """
        {"version": 9, "id": "\(future.uuidString)", "name": "Future", "settings": {"version": 99}, "modified": {"date": "2027-01-01T00:00:00.000Z", "device": {"id": "\(UUID().uuidString)", "name": "Mac"}}}
        """
        var variants = raw["variants"] as! [String: String]
        variants[future.uuidString] = futureVariant
        raw["variants"] = variants
        drive.setContent(record.id, try JSONSerialization.data(withJSONObject: raw))
        try await settle(phone, mac)
        clock.advance(10)
        var edit = EditSettings()
        edit.exposure = 0.3
        try await phone.updateVariant(item.mainVariant, of: request.key, settings: edit)
        let after = try DriveRecordFile(data: drive.liveFiles(in: "Records")[0].content)
        XCTAssertNotNil(after.raw["futureField"])
        XCTAssertEqual(after.record(.variant(future)), Data(futureVariant.utf8))
    }

    func testDriveAuthSignInAndRefresh() async throws {
        let google = TokenEndpoint()
        let storage = MemoryDriveTokenStorage()
        let auth = DriveAuth(clientID: "123-abc.apps.googleusercontent.com", storage: storage, transport: google, now: clock.read)
        XCTAssertEqual(auth.callbackScheme, "com.googleusercontent.apps.123-abc")
        let url = await auth.signInURL()
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        XCTAssertEqual(value("code_challenge_method"), "S256")
        XCTAssertEqual(value("scope"), DriveAuth.driveFileScope)
        XCTAssertEqual(value("redirect_uri"), "com.googleusercontent.apps.123-abc:/oauth2redirect")
        let state = try XCTUnwrap(value("state"))

        do {
            try await auth.finishSignIn(callback: URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?code=c&state=wrong")!)
            XCTFail("state must match")
        } catch {}
        try await auth.finishSignIn(callback: URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?code=c&state=\(state)")!)
        XCTAssertEqual(storage.load()?.refreshToken, "refresh-1")
        let verifier = google.lastFields["code_verifier"]
        XCTAssertNotNil(verifier)
        let token = try await auth.accessToken()
        XCTAssertEqual(token, "access-1")

        clock.advance(3600)
        let refreshed = try await auth.accessToken()
        XCTAssertEqual(refreshed, "access-2")
        XCTAssertEqual(google.lastFields["grant_type"], "refresh_token")

        google.refuse = true
        await auth.tokenRejected()
        do {
            _ = try await auth.accessToken()
            XCTFail("refused refresh signs out")
        } catch {
            XCTAssertEqual(error as? DriveError, .signedOut)
        }
        XCTAssertNil(storage.load())
    }

    // MARK: Helpers

    func library(_ name: String, cellular: Bool = true,
                 sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil) throws -> LightsmithLibrary {
        let catalog = temp.appendingPathComponent("\(name)-catalog")
        let client = DriveClient(transport: drive, tokens: FakeTokens(),
                                 retry: DriveRetryPolicy(maxAttempts: 4, baseDelay: 0.01, sleep: sleep ?? { _ in }))
        let store = DriveStore(client: client, stateDirectory: LightsmithLibrary.syncDirectory(in: catalog),
                               cacheDirectory: temp.appendingPathComponent("\(name)-cache"),
                               options: DriveStore.Options(uploadChunkSize: 300, downloadChunkSize: 256),
                               cellular: { cellular })
        stores[name] = store
        return try LightsmithLibrary(store: store, catalogDirectory: catalog, device: DeviceID(name: name), now: clock.read)
    }

    func settle(_ a: LightsmithLibrary, _ b: LightsmithLibrary) async throws {
        for _ in 0..<2 {
            try await a.reconcile()
            try await b.reconcile()
        }
    }

    func keepRequest(_ n: Int, size: Int? = nil) throws -> KeepRequest {
        let bytes = size ?? 1000 + n
        let dir = temp.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("DSCF\(n)-\(bytes).RAF")
        try Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &+ n) }).write(to: url)
        return KeepRequest(key: "DSCF\(n).RAF-\(bytes)", name: "DSCF\(n)", captureDate: clock.now.addingTimeInterval(-3600),
                           original: url, kind: .raf, settings: EditSettings(), variantName: "Auto")
    }
}

private actor Waits {
    var all: [TimeInterval] = []
    func add(_ t: TimeInterval) { all.append(t) }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    /// True the first time only.
    func set() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

/// Google's token endpoint.
private final class TokenEndpoint: DriveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var _fields: [String: String] = [:]
    private var _refuse = false
    var refuse: Bool {
        get { lock.withLock { _refuse } }
        set { lock.withLock { _refuse = newValue } }
    }
    var lastFields: [String: String] { lock.withLock { _fields } }

    func send(_ request: DriveRequest) async throws -> DriveResponse {
        lock.withLock {
            var c = URLComponents()
            c.percentEncodedQuery = String(data: request.body ?? Data(), encoding: .utf8)
            _fields = Dictionary(uniqueKeysWithValues: (c.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            if _refuse {
                return DriveResponse(status: 400, body: Data(#"{"error": "invalid_grant"}"#.utf8))
            }
            count += 1
            var body: [String: Any] = ["access_token": "access-\(count)", "expires_in": 3599]
            if _fields["grant_type"] == "authorization_code" { body["refresh_token"] = "refresh-\(count)" }
            return DriveResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: body))
        }
    }
}
