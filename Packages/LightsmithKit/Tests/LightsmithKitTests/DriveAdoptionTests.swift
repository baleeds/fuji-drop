@testable import LightsmithKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Bringing RAWs already in the owner's Drive into the library by copying them inside Drive
/// (docs/DRIVE-ADOPT-PLAN.md), on `FakeDrive`: the owner's archive is files Lightsmith didn't
/// make, seen through a full-access client; the library's store keeps its own `drive.file` one.
final class DriveAdoptionTests: XCTestCase {
    var temp: URL!
    var clock: TestClock!
    var drive: FakeDrive!
    var store: DriveStore!
    var library: LightsmithLibrary!
    var device: DeviceID!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("DriveAdoptionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_796_292_000))
        drive = FakeDrive()
        let catalog = temp.appendingPathComponent("catalog")
        store = DriveStore(client: client(FakeTokens()), stateDirectory: LightsmithLibrary.syncDirectory(in: catalog),
                           cacheDirectory: temp.appendingPathComponent("cache"))
        device = DeviceID(name: "MacBook")
        library = try LightsmithLibrary(store: store, catalogDirectory: catalog, device: device, now: clock.read)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: Tests

    func testBringsAnArchiveInWithoutMovingBytes() async throws {
        drive.ownFilesHidden = true
        let archive = drive.addOwnersFolder("Photos")
        let y2019 = drive.addOwnersFolder("2019", in: archive)
        let y2020 = drive.addOwnersFolder("2020", in: archive)
        let first = try Self.raf(model: "X-T1", date: "2019:07:04 10:11:12", seed: 1)
        let second = try Self.raf(model: "X-T2", date: "2020:01:02 03:04:05", seed: 2, padding: 3000)
        let rafA = drive.addOwnersFile("DSCF0001.RAF", in: y2019, content: first)
        drive.addOwnersFile("DSCF0001.JPG", in: y2019, content: Data(repeating: 1, count: 50))
        let rafB = drive.addOwnersFile("DSCF0001.RAF", in: y2020, content: second)
        drive.addOwnersFile("notes.txt", in: y2020, content: Data("hi".utf8))
        // A CR3: no reader here, so Drive's own thumbnail is its preview.
        let cr3 = drive.addOwnersFile("IMG_0042.CR3", in: y2020, content: Data(repeating: 7, count: 4000),
                                      thumbnail: try Self.jpeg(date: nil))
        try await library.reconcile()

        let job = adoption()
        let scan = try await job.scan(folder: archive)
        XCTAssertEqual(scan.folders, 3)
        XCTAssertEqual(scan.toAdopt.map(\.file.id), [rafA, rafB, cr3])
        XCTAssertEqual(scan.toAdopt.map(\.folder), ["2019", "2020", "2020"])
        XCTAssertEqual(scan.leftOut, ["JPG": 1, "TXT": 1])
        XCTAssertEqual(scan.byExtension["RAF"]?.count, 2)
        XCTAssertEqual(scan.bytes, Int64(first.count + second.count + 4000))

        drive.resetRequests()
        let report = try await job.run(scan)
        XCTAssertEqual(report.failed.map { $0.name }, [])
        // The first alone (the check), then the others side by side, in either order.
        XCTAssertEqual(report.adopted.first?.to, "DSCF0001.RAF")
        XCTAssertEqual(Set(report.adopted.map { $0.to }), ["DSCF0001.RAF", "DSCF0001-2.RAF", "IMG_0042.CR3"])
        XCTAssertEqual(report.renamed.map { $0.to }, ["DSCF0001-2.RAF"])
        XCTAssertEqual(report.driveThumbnails, ["IMG_0042.CR3"])
        XCTAssertEqual(report.noPreview, [])
        XCTAssertEqual(report.inTrash, scan.bytes)
        XCTAssertFalse(report.stoppedForSpace)

        // Copied inside Drive, tagged with where each came from; the archive's RAWs in the
        // trash, the rest left.
        let originals = drive.liveFiles(in: DriveStore.originalsName)
        XCTAssertEqual(originals.count, 3)
        let copyA = try XCTUnwrap(originals.first { $0.appProperties[DriveStore.adoptedSourceProperty] == rafA })
        XCTAssertEqual(copyA.appProperties[DriveStore.adoptedFromProperty], y2019)
        XCTAssertEqual(copyA.content, first)
        XCTAssertEqual(drive.file(rafA)?.trashed, true)
        XCTAssertEqual(drive.file(rafB)?.trashed, true)
        XCTAssertEqual(drive.file(rafB)?.content, second, "in the trash as it was")
        XCTAssertEqual(drive.liveFiles(in: "2019").map(\.name), ["DSCF0001.JPG"], "the JPEG stays")
        XCTAssertEqual(drive.liveFiles(in: "2020").map(\.name), ["notes.txt"])
        // Only small ranges came down: never a whole original.
        let downloads = drive.requests.filter { $0.query("alt") == "media" }
        XCTAssertFalse(downloads.isEmpty)
        XCTAssertTrue(downloads.allSatisfy { $0.header("Range") != nil }, "ranged reads only")
        XCTAssertFalse(drive.requests.contains { $0.url.path.hasPrefix("/upload/session") || $0.query("uploadType") == "resumable" },
                       "no original uploaded")

        XCTAssertEqual(drive.recordCount, 3)
        XCTAssertEqual(drive.liveFiles(in: DriveStore.previewsName).count, 3)

        // The library takes them in as photos kept elsewhere.
        let sync = try await library.reconcile()
        XCTAssertEqual(sync.added.count, 3)
        let keyA = CullingModel.Shot.key(camera: "X-T1", name: "DSCF0001", size: Int64(first.count))
        let maybeA = await library.item(keyA)
        let a = try XCTUnwrap(maybeA)
        XCTAssertEqual(a.original, Original(fileName: "DSCF0001.RAF", kind: .raf, size: Int64(first.count)))
        XCTAssertEqual(a.captureDate, LocalFiles.parseExifDate("2019:07:04 10:11:12"))
        let variants = await library.variants(of: keyA)
        XCTAssertEqual(variants.map(\.name), [DriveAdoption.variantName])
        let keyB = CullingModel.Shot.key(camera: "X-T2", name: "DSCF0001", size: Int64(second.count))
        let b = await library.item(keyB)
        XCTAssertEqual(b?.name, "DSCF0001-2")
        let canon = await library.item(CullingModel.Shot.key(camera: "Drive", name: "IMG_0042", size: 4000))
        XCTAssertEqual(canon?.original.kind, Original.Kind(rawValue: "cr3"))
        let status = await library.originalStatus(of: keyA)
        XCTAssertEqual(status, .inCloud)
        // The library's own sign-in can fetch a copied original.
        let fetched = try await store.downloadOriginal(named: "DSCF0001.RAF", of: a)
        XCTAssertEqual(try Data(contentsOf: fetched), first)

        // Nothing left to do.
        let again = try await job.scan(folder: archive)
        XCTAssertEqual(again.total, 0)
    }

    func testTellsWhatsInTheLibraryByContent() async throws {
        let archive = drive.addOwnersFolder("Photos")
        let a = drive.addOwnersFolder("a", in: archive)
        let b = drive.addOwnersFolder("b", in: archive)
        let kept = try Self.raf(model: "X-T1", date: "2021:05:05 05:05:05", seed: 3)
        let other = try Self.raf(model: "X-T1", date: "2021:05:05 05:06:00", seed: 4, padding: 500)
        let keptHere = drive.addOwnersFile("DSCF0100.RAF", in: a, content: kept)
        let fresh = drive.addOwnersFile("DSCF0101.RAF", in: a, content: other)
        drive.addOwnersFile("DSCF0101.RAF", in: b, content: other)
        // The same name and size as the kept one (camera numbers wrap; uncompressed RAFs are
        // one size), but another photo.
        var lookalike = kept
        lookalike[lookalike.count - 1] ^= 0xFF
        let differs = drive.addOwnersFile("DSCF0100.RAF", in: b, content: lookalike)

        // DSCF0100 was kept from the card before (another camera name, the same frame).
        let source = temp.appendingPathComponent("DSCF0100.RAF")
        try kept.write(to: source)
        let keptKey = CullingModel.Shot.key(camera: "Untitled", name: "DSCF0100", size: Int64(kept.count))
        try await library.keep(KeepRequest(key: keptKey, name: "DSCF0100", captureDate: nil, original: source, kind: .raf,
                                           settings: EditSettings(), variantName: "Original"))
        await store.waitForUploads()
        try await library.reconcile()

        let scan = try await adoption().scan(folder: archive)
        XCTAssertEqual(scan.alreadyInLibrary.map(\.path), ["a/DSCF0100.RAF"])
        XCTAssertEqual(scan.duplicates.map(\.path), ["b/DSCF0101.RAF"])
        XCTAssertEqual(scan.toAdopt.map(\.file.id), [fresh, differs])
        XCTAssertEqual(scan.toAdopt.map(\.sharesNameAndSize), [false, true])
        XCTAssertEqual(scan.cantTellYet.count, 0)
        let report = try await adoption().run(scan)
        XCTAssertEqual(report.failed.map { $0.name }, [])
        XCTAssertEqual(Set(report.adopted.map { $0.to }), ["DSCF0101.RAF", "DSCF0100-2.RAF"])
        XCTAssertEqual(report.trashedKept, ["a/DSCF0100.RAF"])
        XCTAssertEqual(drive.file(keptHere)?.trashed, true)
        XCTAssertEqual(drive.file(differs)?.trashed, true, "brought in, so its original went to the trash")
        XCTAssertEqual(drive.liveFiles(in: "b").map(\.name), ["DSCF0101.RAF"], "the second copy left")

        // Two photos in the library now, each its own.
        let sync = try await library.reconcile()
        XCTAssertEqual(sync.added.count, 2)
        let lookalikeKey = CullingModel.Shot.key(camera: "X-T1", name: "DSCF0100-2", size: Int64(kept.count))
        let item = await library.item(lookalikeKey)
        XCTAssertEqual(item?.name, "DSCF0100-2")
        let keptItem = await library.item(keptKey)
        XCTAssertNotNil(keptItem)
        let fetched = try await store.downloadOriginal(named: "DSCF0100-2.RAF", of: try XCTUnwrap(item))
        XCTAssertEqual(try Data(contentsOf: fetched), lookalike)
    }

    func testCantTellWhileTheLibrarysOriginalIsUploading() async throws {
        let archive = drive.addOwnersFolder("Photos")
        let raf = try Self.raf(model: "X-T1", date: nil, seed: 8)
        let file = drive.addOwnersFile("DSCF0300.RAF", in: archive, content: raf)
        // Kept on another device, its original not in Drive yet.
        drive.fail(.status(400, reason: "badRequest"), times: 100) { $0.query("uploadType") == "resumable" }
        let source = temp.appendingPathComponent("DSCF0300.RAF")
        try raf.write(to: source)
        try await library.keep(KeepRequest(key: CullingModel.Shot.key(camera: "X-T1", name: "DSCF0300", size: Int64(raf.count)),
                                           name: "DSCF0300", captureDate: nil, original: source, kind: .raf,
                                           settings: EditSettings(), variantName: "Original"))
        await library.flushOutbox()
        try await library.reconcile()
        XCTAssertEqual(drive.liveFiles(in: DriveStore.originalsName).count, 0)

        let scan = try await adoption().scan(folder: archive)
        XCTAssertEqual(scan.cantTellYet.map(\.file.id), [file])
        XCTAssertEqual(scan.total, 0)
        let report = try await adoption().run(scan)
        XCTAssertEqual(report.adopted.count, 0)
        XCTAssertEqual(drive.file(file)?.trashed, false)
    }

    func testStopsAfterOneWhenTheLibraryCantReadTheCopy() async throws {
        drive.ownFilesHidden = true
        drive.copiesHidden = true
        let archive = drive.addOwnersFolder("Photos")
        for n in 1...3 {
            drive.addOwnersFile("DSCF000\(n).RAF", in: archive, content: try Self.raf(model: "X-T1", date: nil, seed: n, padding: n))
        }
        try await library.reconcile()
        let job = adoption()
        let scan = try await job.scan(folder: archive)
        XCTAssertEqual(scan.toAdopt.count, 3)
        let report = try await job.run(scan)
        XCTAssertEqual(report.checkFailed, DriveAdoption.AdoptionError.copiesNotVisible("DSCF0001.RAF").localizedDescription)
        XCTAssertEqual(report.adopted.count, 0)
        XCTAssertEqual(drive.liveFiles(in: DriveStore.originalsName).count, 0, "the copy taken back")
        XCTAssertEqual(drive.liveFiles(in: "Photos").count, 3, "the archive as it was")
        XCTAssertEqual(drive.recordCount, 0)
    }

    func testFinishesWhatAStoppedRunLeftHalfDone() async throws {
        let archive = drive.addOwnersFolder("Photos")
        let raf = try Self.raf(model: "X-T1", date: "2018:02:03 04:05:06", seed: 9)
        let id = drive.addOwnersFile("DSCF0900.RAF", in: archive, content: raf)
        try await library.reconcile()
        let job = adoption()
        // Copied, then the record's create fails (not retried): stopped between the two.
        drive.fail(.status(400, reason: "badRequest"), times: 1) { $0.url.path == "/upload/drive/v3/files" && $0.method == "POST" }
        let firstScan = try await job.scan(folder: archive)
        let first = try await job.run(firstScan)
        // The first photo is step 0's: its failure stops the run.
        XCTAssertNotNil(first.checkFailed)
        XCTAssertEqual(drive.liveFiles(in: DriveStore.originalsName).count, 1)
        XCTAssertEqual(drive.file(id)?.trashed, false, "the original stays until its record is written")
        XCTAssertEqual(drive.recordCount, 0)

        let scan = try await job.scan(folder: archive)
        XCTAssertEqual(scan.toAdopt.map(\.file.id), [id])
        XCTAssertNotNil(scan.toAdopt.first?.copy, "the copy found again")
        let second = try await job.run(scan)
        XCTAssertEqual(second.adopted.map { $0.to }, ["DSCF0900.RAF"])
        XCTAssertEqual(drive.liveFiles(in: DriveStore.originalsName).count, 1, "not copied twice")
        XCTAssertEqual(drive.recordCount, 1)
        XCTAssertEqual(drive.file(id)?.trashed, true)
        let after = try await job.scan(folder: archive)
        XCTAssertEqual(after.total, 0)
        let sync = try await library.reconcile()
        XCTAssertEqual(sync.added, [CullingModel.Shot.key(camera: "X-T1", name: "DSCF0900", size: Int64(raf.count))])
    }

    func testCopiesInPlaceWhatTheFirstTrialMoved() async throws {
        drive.ownFilesHidden = true
        let archive = drive.addOwnersFolder("Photos")
        let raf = try Self.raf(model: "X-T1", date: "2019:03:03 03:03:03", seed: 5)
        let id = drive.addOwnersFile("DSCF0440.RAF", in: archive, content: raf)
        try await library.reconcile()
        // As the trial left it: moved into Originals/, tagged, with no record (the library can't read it).
        let (originals, _) = try await store.adoptionFolders()
        let key = CullingModel.Shot.key(camera: "X-T1", name: "DSCF0440", size: Int64(raf.count))
        drive.place(id, in: originals, appProperties: ["key": key, DriveStore.adoptedProperty: "1", DriveStore.adoptedFromProperty: archive])

        let scan = try await adoption().scan(folder: archive)
        XCTAssertEqual(scan.resumable.map(\.file.id), [id])
        XCTAssertEqual(scan.toAdopt.count, 0)
        let report = try await adoption().run(scan)
        XCTAssertEqual(report.adopted.map { $0.to }, ["DSCF0440.RAF"])
        let live = drive.liveFiles(in: DriveStore.originalsName)
        XCTAssertEqual(live.map(\.name), ["DSCF0440.RAF"])
        XCTAssertNotEqual(live.first?.id, id, "a copy in its place")
        XCTAssertEqual(live.first?.appProperties[DriveStore.adoptedFromProperty], archive)
        XCTAssertEqual(drive.file(id)?.trashed, true)
        try await library.reconcile()
        let maybeItem = await library.item(key)
        let item = try XCTUnwrap(maybeItem)
        let fetched = try await store.downloadOriginal(named: "DSCF0440.RAF", of: item)
        XCTAssertEqual(try Data(contentsOf: fetched), raf)
        let again = try await adoption().scan(folder: archive)
        XCTAssertEqual(again.total, 0)
    }

    func testLeavesWhatTheTrialMovedForAPhotoDeletedSince() async throws {
        drive.ownFilesHidden = true
        let archive = drive.addOwnersFolder("Photos")
        let elsewhere = drive.addOwnersFolder("Elsewhere")
        let raf = try Self.raf(model: "X-T1", date: "2019:03:03 03:03:03", seed: 7)
        let id = drive.addOwnersFile("DSCF0442.RAF", in: archive, content: raf)
        let second = drive.addOwnersFile("DSCF0442.RAF", in: elsewhere, content: raf)
        // The trial moved it and its photo was made; the owner deleted the photo since, which
        // trashes its record but can't reach the file the trial moved.
        let source = temp.appendingPathComponent("DSCF0442.RAF")
        try raf.write(to: source)
        let key = CullingModel.Shot.key(camera: "X-T1", name: "DSCF0442", size: Int64(raf.count))
        try await library.keep(KeepRequest(key: key, name: "DSCF0442", captureDate: nil, original: source, kind: .raf,
                                           settings: EditSettings(), variantName: "Original"))
        await store.waitForUploads()
        try await library.reconcile()
        let (originals, _) = try await store.adoptionFolders()
        drive.place(id, in: originals, appProperties: ["key": key, DriveStore.adoptedProperty: "1", DriveStore.adoptedFromProperty: archive])
        try await library.deletePhoto(key)
        try await library.reconcile()

        let scan = try await adoption().scan(folder: elsewhere)
        XCTAssertEqual(scan.strays.map(\.file.id), [id])
        XCTAssertEqual(scan.resumable.count, 0, "not brought back")
        XCTAssertEqual(scan.alreadyInLibrary.count, 0, "the archive's copy isn't kept elsewhere")
        XCTAssertEqual(scan.toAdopt.map(\.file.id), [second])
    }

    func testNothingIsPutInTheTrashUnlessTheRunCanReportIt() async throws {
        let archive = drive.addOwnersFolder("Photos")
        let kept = try Self.raf(model: "X-T1", date: nil, seed: 8)
        let id = drive.addOwnersFile("DSCF0300.RAF", in: archive, content: kept)
        let source = temp.appendingPathComponent("DSCF0300.RAF")
        try kept.write(to: source)
        try await library.keep(KeepRequest(key: CullingModel.Shot.key(camera: "X-T1", name: "DSCF0300", size: Int64(kept.count)),
                                           name: "DSCF0300", captureDate: nil, original: source, kind: .raf,
                                           settings: EditSettings(), variantName: "Original"))
        await store.waitForUploads()
        try await library.reconcile()
        let job = adoption()
        let scan = try await job.scan(folder: archive)
        XCTAssertEqual(scan.alreadyInLibrary.count, 1)
        // Drive's free space can't be read (offline): the run throws before anything is done.
        drive.fail(.status(500, reason: "backendError"), times: 10) { $0.url.path == "/drive/v3/about" }
        do {
            _ = try await job.run(scan)
            XCTFail("threw")
        } catch {}
        XCTAssertEqual(drive.file(id)?.trashed, false, "the archive as it was")
    }

    func testStopsWhenTheCheckCantFinish() async throws {
        let archive = drive.addOwnersFolder("Photos")
        for n in 1...3 {
            drive.addOwnersFile("DSCF020\(n).RAF", in: archive, content: try Self.raf(model: "X-T1", date: nil, seed: n, padding: n))
        }
        try await library.reconcile()
        let job = adoption()
        let scan = try await job.scan(folder: archive)
        // The check's read fails (not "not found"): it can't say, so nothing more goes ahead.
        drive.fail(.status(500, reason: "backendError"), times: 10) {
            $0.method == "GET" && $0.header("Authorization") == "Bearer test-token" && $0.url.path.hasPrefix("/drive/v3/files/")
        }
        let report = try await job.run(scan)
        XCTAssertNotNil(report.checkFailed)
        XCTAssertEqual(report.adopted.count, 0)
        XCTAssertEqual(drive.liveFiles(in: "Photos").count, 3, "the archive as it was")
    }

    func testRefusesTheLibrarysOwnFolders() async throws {
        try await library.reconcile()
        let (originals, own) = try await store.adoptionFolders()
        for folder in [originals] + Array(own) {
            do {
                _ = try await adoption().scan(folder: folder)
                XCTFail("refused")
            } catch {
                XCTAssertEqual(error as? DriveAdoption.AdoptionError, .libraryFolder)
            }
        }
    }

    func testRecopyFinishesItsOwnCopy() async throws {
        drive.ownFilesHidden = true
        let archive = drive.addOwnersFolder("Photos")
        let raf = try Self.raf(model: "X-T1", date: nil, seed: 6)
        let id = drive.addOwnersFile("DSCF0441.RAF", in: archive, content: raf)
        try await library.reconcile()
        let (originals, _) = try await store.adoptionFolders()
        let key = CullingModel.Shot.key(camera: "X-T1", name: "DSCF0441", size: Int64(raf.count))
        drive.place(id, in: originals, appProperties: ["key": key, DriveStore.adoptedProperty: "1", DriveStore.adoptedFromProperty: archive])
        // Copied, then putting the moved file in the trash fails: stopped between the two.
        drive.fail(.status(400, reason: "badRequest"), times: 1) { $0.method == "PATCH" && $0.url.lastPathComponent == id }
        let first = try await adoption().run(try await adoption().scan(folder: archive))
        XCTAssertNotNil(first.checkFailed)
        XCTAssertEqual(drive.liveFiles(in: DriveStore.originalsName).count, 2)

        let scan = try await adoption().scan(folder: archive)
        XCTAssertNotNil(scan.resumable.first?.copy, "its copy found again")
        let second = try await adoption().run(scan)
        XCTAssertEqual(second.adopted.count, 1)
        XCTAssertEqual(drive.liveFiles(in: DriveStore.originalsName).count, 1, "not copied twice")
        XCTAssertEqual(drive.file(id)?.trashed, true)
    }

    func testStopsWhileDriveHasRoom() async throws {
        let archive = drive.addOwnersFolder("Photos")
        var sizes: [Int] = []
        for n in 1...4 {
            let raf = try Self.raf(model: "X-T1", date: nil, seed: n, padding: 1000 * n)
            sizes.append(raf.count)
            drive.addOwnersFile("DSCF010\(n).RAF", in: archive, content: raf)
        }
        try await library.reconcile()
        let job = adoption()
        let scan = try await job.scan(folder: archive)
        // Room for the first two copies (with their records and previews), not the third.
        drive.storageLimit = (scan.free.map { 1_000_000_000 - $0 } ?? 0) + Int64(sizes[0] + sizes[1] + sizes[2] / 2)
        let report = try await job.run(scan)
        XCTAssertTrue(report.stoppedForSpace)
        XCTAssertEqual(report.adopted.count, 2)
        XCTAssertEqual(drive.liveFiles(in: "Photos").count, 2, "the rest left for after the trash is emptied")
        let rest = try await job.scan(folder: archive)
        XCTAssertEqual(rest.toAdopt.count, 2)
    }

    // MARK: Helpers

    func client(_ tokens: DriveTokenProvider) -> DriveClient {
        DriveClient(transport: drive, tokens: tokens, retry: DriveRetryPolicy(maxAttempts: 3, baseDelay: 0.01, sleep: { _ in }))
    }

    func adoption() -> DriveAdoption {
        var job = DriveAdoption(mover: client(FullAccessTokens()), store: store, device: device)
        job.inFlight = 2
        job.now = clock.read
        // FakeDrive holds 1 GB.
        job.spaceMargin = 0
        return job
    }

    /// A RAF as the camera writes it, as far as the job reads: the header naming the model and
    /// the preview JPEG (with its EXIF capture time), then `padding` bytes of "raw data".
    static func raf(model: String, date: String?, seed: Int, padding: Int = 2000) throws -> Data {
        let jpeg = try jpeg(date: date)
        var b = [UInt8](repeating: 0, count: RAFHeader.readLength)
        let magic = Array("FUJIFILMCCD-RAW ".utf8)
        b.replaceSubrange(0..<magic.count, with: magic)
        let m = Array(model.utf8)
        b.replaceSubrange(0x1C..<(0x1C + m.count), with: m)
        func put(_ v: Int, _ i: Int) {
            b[i] = UInt8(v >> 24 & 0xFF); b[i + 1] = UInt8(v >> 16 & 0xFF)
            b[i + 2] = UInt8(v >> 8 & 0xFF); b[i + 3] = UInt8(v & 0xFF)
        }
        put(RAFHeader.readLength, 0x54)
        put(jpeg.count, 0x58)
        return Data(b) + jpeg + Data((0..<padding).map { UInt8(truncatingIfNeeded: $0 &* seed) })
    }

    /// A small JPEG, with EXIF DateTimeOriginal if `date`.
    static func jpeg(date: String?) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        var props: [CFString: Any] = [:]
        if let date { props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: date] }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
}
