@testable import LightsmithKit
import XCTest

/// The Drive change feed when a pass fails part way, or two calls need the folders at once.
extension DriveStoreTests {
    func testFirstSyncFailingPartWayIsDoneAgainInFull() async throws {
        let phone = try library("iPhone")
        let one = try keepRequest(1), two = try keepRequest(2)
        try await phone.keep(one)
        try await phone.keep(two)

        let mac = try library("MacBook")
        drive.fail(.network, times: 100) { $0.url.path == "/drive/v3/changes" }
        do {
            try await mac.reconcile()
            XCTFail("the feed was down")
        } catch {
            XCTAssertEqual(error as? LibraryError, .folderUnavailable)
        }
        drive.clearFailures()
        let report = try await mac.reconcile()
        XCTAssertEqual(Set(report.added), [one.key, two.key])
    }

    func testDeleteSeenInAFailedPassIsStillReported() async throws {
        let phone = try library("iPhone"), mac = try library("MacBook")
        let one = try keepRequest(1), two = try keepRequest(2)
        let kept = try await phone.keep(one)
        let other = try await phone.keep(two)
        try await mac.reconcile()

        // The phone deletes one keeper and edits the other; the Mac's pass sees the delete,
        // then fails downloading the edit.
        try await phone.deleteKeeper(one.key)
        clock.advance(10)
        var edit = EditSettings()
        edit.exposure = 0.5
        try await phone.updateVariant(other.mainVariant, of: two.key, settings: edit)
        let edited = drive.liveFiles(in: DriveStore.recordsName).first { $0.appProperties["key"] == two.key }!.id
        drive.fail(.network, times: 100) { $0.query("alt") == "media" && $0.url.lastPathComponent == edited }
        do {
            try await mac.reconcile()
            XCTFail("the download failed")
        } catch {
            XCTAssertEqual(error as? LibraryError, .folderUnavailable)
        }
        drive.clearFailures()

        // Even after a relaunch (nothing saved since the last good pass).
        let relaunched = try library("MacBook")
        let report = try await relaunched.reconcile()
        XCTAssertEqual(report.removed, [kept.key])
        let variant = await relaunched.variant(other.mainVariant, of: two.key)
        XCTAssertEqual(variant?.settings.exposure, 0.5)
    }

    func testFoldersAreMadeOnceWhenNeededTwiceAtOnce() async throws {
        _ = try library("iPhone")
        let store = stores["iPhone"]!
        // Each request takes a moment, so the two calls overlap.
        drive.beforeRequest = { _ in try? await Task.sleep(for: .milliseconds(2)) }
        async let claimed = store.claim(key: "DSCF1.RAF-1001", name: "DSCF1", date: clock.now, fileExtension: "RAF")
        async let listed = store.changes()
        _ = try await (claimed, listed)
        XCTAssertEqual(drive.folderCount(named: DriveStore.libraryFolderName), 1)
        XCTAssertEqual(drive.folderCount(named: DriveStore.recordsName), 1)
        XCTAssertEqual(drive.folderCount(named: DriveStore.originalsName), 1)
    }
}
