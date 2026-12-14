@testable import LightsmithKit
import XCTest

/// The Drive store's side of leaving and coming back, signing out, and downloads.
extension DriveStoreTests {
    func testBackgroundTransferOnlyWhileUploadsArePaused() async throws {
        let phone = try library("iPhone")
        let request = try keepRequest(1, size: 1000)
        drive.fail(.network, times: 1000) { $0.url.path.hasPrefix("/upload/session/") && $0.body?.isEmpty == false }
        try await phone.keep(request)
        let store = stores["iPhone"]!
        await store.waitForUploads()
        let first = await store.pendingUploads().first
        let id = try XCTUnwrap(first?.id)

        // Back in the foreground (uploads running): no background copy of the same upload.
        await store.resumeUploads()
        let running = try await store.backgroundTransfer(for: id)
        XCTAssertNil(running)

        await store.pauseUploads()
        let paused = try await store.backgroundTransfer(for: id)
        XCTAssertEqual(try paused.map { try Data(contentsOf: $0.body) }, try Data(contentsOf: request.original))
    }

    func testOneDownloadPerOriginal() async throws {
        let phone = try library("iPhone")
        let item = try await phone.keep(try keepRequest(1))
        await stores["iPhone"]!.waitForUploads()
        _ = try library("MacBook")
        let mac = stores["MacBook"]!
        _ = try await mac.changes()
        drive.resetRequests()
        drive.beforeRequest = { _ in try? await Task.sleep(for: .milliseconds(2)) }
        async let a = mac.downloadOriginal(named: item.original.fileName, of: item)
        async let b = mac.downloadOriginal(named: item.original.fileName, of: item)
        let (x, y) = try await (a, b)
        XCTAssertEqual(x, y)
        let ranged = drive.requests.filter { $0.query("alt") == "media" && $0.headers["Range"] != nil }
        XCTAssertEqual(ranged.count, 4, "1,001 bytes in 256-byte ranges, once")
    }

    func testRefreshFinishingAfterSignOutDoesNotSignBackIn() async throws {
        let google = HeldTokenEndpoint()
        let storage = MemoryDriveTokenStorage()
        storage.save(DriveTokens(refreshToken: "refresh", accessToken: "old", expiry: clock.now.addingTimeInterval(-10)))
        let auth = DriveAuth(clientID: "123-abc.apps.googleusercontent.com", storage: storage, transport: google, now: clock.read)
        let refresh = Task { try await auth.accessToken() }
        await google.waitForRequest()
        await auth.signOut()
        google.release()
        do {
            _ = try await refresh.value
            XCTFail("signed out meanwhile")
        } catch {
            XCTAssertEqual(error as? DriveError, .signedOut)
        }
        let signedIn = await auth.isSignedIn
        XCTAssertFalse(signedIn)
        XCTAssertNil(storage.load())
    }

    func testQuotaExceededIsStorageFullOnlyWhenItSaysSo() {
        XCTAssertTrue(DriveClient.isStorageFull(reason: "storageQuotaExceeded", message: nil))
        XCTAssertTrue(DriveClient.isStorageFull(reason: "quotaExceeded", message: "The user's Drive storage quota has been exceeded."))
        XCTAssertFalse(DriveClient.isStorageFull(reason: "quotaExceeded", message: "Quota exceeded for quota metric 'Queries'"))
        XCTAssertTrue(DriveClient.isRetryable(403, reason: "quotaExceeded"))
    }

    func testNetworkErrorsAreLoggedWithoutTheirURL() {
        let error = URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://www.googleapis.com/upload/session/secret"])
        let logged = DriveStore.describe(error)
        XCTAssertFalse(logged.contains("secret"), logged)
        XCTAssertEqual(logged, "URLError \(URLError.Code.timedOut.rawValue)")
    }
}

/// Google's token endpoint, holding each answer until released.
final class HeldTokenEndpoint: DriveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [CheckedContinuation<Void, Never>] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []

    func waitForRequest() async {
        await withCheckedContinuation { c in
            let ready = lock.withLock { () -> Bool in
                if held.isEmpty { watchers.append(c); return false }
                return true
            }
            if ready { c.resume() }
        }
    }

    func release() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in defer { held = [] }; return held }
        all.forEach { $0.resume() }
    }

    func send(_ request: DriveRequest) async throws -> DriveResponse {
        await withCheckedContinuation { c in
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                held.append(c)
                defer { watchers = [] }
                return watchers
            }
            waiting.forEach { $0.resume() }
        }
        let body: [String: Any] = ["access_token": "fresh", "expires_in": 3599]
        return DriveResponse(status: 200, body: try JSONSerialization.data(withJSONObject: body))
    }
}
