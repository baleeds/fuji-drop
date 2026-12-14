import AuthenticationServices
import CryptoKit
import Foundation
import Security
import SwiftUI
import UIKit

/// Spike 8: can Photos talk to Google Drive directly, the way the library's Google Drive
/// backend would? See docs/KEEPERS-LIBRARY-PLAN.md, "Spikes before building" 8. No camera
/// needed: originals are stood in for by 34 MB files of random bytes.
///
/// It signs in with Google (OAuth with PKCE, `drive.file` scope: only files this app made),
/// uploads an original with a resumable upload handed to a background `URLSession`, resumes
/// it after an interruption, writes and lists many small records, checks Drive's change feed,
/// and reads the storage quota. Everything goes in a `LibraryPhotos Probe` folder in My Drive.
///
/// Setup (once): a Google Cloud project with the Drive API enabled and an OAuth client of type
/// iOS for bundle ID `<prefix>.fujidrop.spike`. Paste its client ID into the section.
@MainActor
final class DriveProbe: ObservableObject {
    static let shared = DriveProbe()

    struct Line: Identifiable, Codable {
        var id = UUID()
        var date = Date()
        var text: String
    }

    /// The upload in flight, saved so it can be resumed after a quit, a crash or a reboot.
    struct PendingUpload: Codable {
        var sessionURI: URL
        var name: String
        var size: Int64
        var started: Date
        var offset: Int64 = 0       // bytes Google had confirmed when the current task started
        var attempts = 1
    }

    @Published var clientID: String {
        didSet { UserDefaults.standard.set(clientID, forKey: Keys.clientID) }
    }
    @Published private(set) var signedIn = false
    @Published private(set) var quota: String?
    @Published private(set) var lines: [Line] = []
    @Published private(set) var busy = false
    @Published private(set) var pending: PendingUpload? {
        didSet { savePending() }
    }
    @Published private(set) var sent: Int64 = 0

    private enum Keys {
        static let clientID = "drive.clientID"
        static let folderID = "drive.folderID"
        static let recordsID = "drive.recordsFolderID"
        static let pageToken = "drive.pageToken"
        static let pending = "drive.pendingUpload"
        static let signedInAt = "drive.signedInAt"
    }

    private static let api = "https://www.googleapis.com/drive/v3"
    private static let upload = "https://www.googleapis.com/upload/drive/v3/files"
    private static let scope = "https://www.googleapis.com/auth/drive.file"
    private static let sizeMB = 34

    private var accessToken: String?
    private var tokenExpiry = Date.distantPast
    private var verifier: String?

    private init() {
        clientID = UserDefaults.standard.string(forKey: Keys.clientID) ?? ""
        lines = Self.savedLog()
        log("— Launch —")
        signedIn = Keychain.read() != nil
        if let data = UserDefaults.standard.data(forKey: Keys.pending),
           let saved = try? JSONDecoder().decode(PendingUpload.self, from: data) {
            pending = saved
            sent = saved.offset
            log("Unfinished upload from \(saved.started.formatted(date: .omitted, time: .standard)) (\(saved.name)). Checking whether a transfer is still running…")
        }
        if let at = UserDefaults.standard.object(forKey: Keys.signedInAt) as? Date {
            log("Signed in \(Self.ago(at)) ago.")
        }
        Task { await reportRunningTasks() }
    }

    // MARK: Sign-in

    /// The client ID with the ".apps.googleusercontent.com" part, trimmed.
    private var trimmedClientID: String { clientID.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Google's iOS redirect: the client ID reversed, as a URL scheme.
    var callbackScheme: String? {
        let id = trimmedClientID
        guard id.hasSuffix(".apps.googleusercontent.com") else { return nil }
        return "com.googleusercontent.apps." + id.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
    }

    private var redirectURI: String { (callbackScheme ?? "") + ":/oauth2redirect" }

    /// The URL to open in the web sign-in sheet. Makes a new PKCE verifier each time.
    func signInURL() -> URL? {
        guard callbackScheme != nil else {
            log("Paste the iOS client ID first (it ends in .apps.googleusercontent.com).")
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = Self.base64URL(Data(bytes))
        self.verifier = verifier
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: trimmedClientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: Self.scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        return c.url
    }

    func finishSignIn(_ callback: URL) async {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let error = items.first(where: { $0.name == "error" })?.value {
            log("Sign-in refused: \(error)")
            return
        }
        guard let code = items.first(where: { $0.name == "code" })?.value, let verifier else {
            log("Sign-in came back without a code: \(callback)")
            return
        }
        await run("Sign-in") {
            let body = try await self.tokenRequest([
                "code": code, "client_id": self.trimmedClientID, "redirect_uri": self.redirectURI,
                "grant_type": "authorization_code", "code_verifier": verifier,
            ])
            guard let refresh = body["refresh_token"] as? String else {
                throw DriveError("No refresh token in the reply: \(body.keys.sorted())")
            }
            Keychain.save(refresh)
            UserDefaults.standard.set(Date(), forKey: Keys.signedInAt)
            self.signedIn = true
            self.log("Signed in. Access token valid for \(Int(self.tokenExpiry.timeIntervalSinceNow / 60)) min.")
            try await self.readQuota()
        }
    }

    func signInFailed(_ error: Error) {
        log("Sign-in sheet: \(error.localizedDescription)")
    }

    func signOut() {
        Keychain.delete()
        accessToken = nil
        tokenExpiry = .distantPast
        signedIn = false
        quota = nil
        for key in [Keys.folderID, Keys.recordsID, Keys.pageToken, Keys.signedInAt] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        log("Signed out. The files stay in Drive.")
    }

    /// An access token that's good for at least another minute, refreshing it if needed. A
    /// refresh failing with invalid_grant after about a week is the "testing" OAuth app limit.
    private func validToken() async throws -> String {
        if let accessToken, tokenExpiry.timeIntervalSinceNow > 60 { return accessToken }
        guard let refresh = Keychain.read() else { throw DriveError("Not signed in.") }
        let start = Date()
        do {
            _ = try await tokenRequest([
                "refresh_token": refresh, "client_id": trimmedClientID, "grant_type": "refresh_token",
            ])
        } catch {
            let age = (UserDefaults.standard.object(forKey: Keys.signedInAt) as? Date).map(Self.ago) ?? "?"
            log("Token refresh failed \(age) after sign-in: \(error.localizedDescription)")
            throw error
        }
        log("Refreshed the access token in \(ms(since: start)) ms.")
        return accessToken!
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents()
        c.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = c.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, resp) = try await Self.send(req)
        try Self.check(data, resp, "Token")
        let body = Self.json(data)
        guard let token = body["access_token"] as? String else { throw DriveError("No access token in the reply.") }
        accessToken = token
        tokenExpiry = Date().addingTimeInterval((body["expires_in"] as? Double) ?? 3600)
        return body
    }

    // MARK: Folders and quota

    func readQuota() async throws {
        let (data, resp) = try await Self.send(authorized("\(Self.api)/about?fields=storageQuota"))
        try Self.check(data, resp, "About")
        let q = Self.json(data)["storageQuota"] as? [String: Any] ?? [:]
        func gb(_ key: String) -> String {
            guard let s = q[key] as? String, let n = Double(s) else { return "?" }
            return String(format: "%.1f GB", n / 1_073_741_824)
        }
        quota = "\(gb("usage")) used of \(q["limit"] == nil ? "unlimited" : gb("limit")) (Drive itself \(gb("usageInDrive")))"
        log("Storage: \(quota!)")
    }

    /// The probe folder in My Drive, made on first use. With `drive.file` the app only ever
    /// sees what it made, so the folder's ID is kept rather than searched for by name.
    private func folder(_ key: String, name: String, parent: String?) async throws -> String {
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        var meta: [String: Any] = ["name": name, "mimeType": "application/vnd.google-apps.folder"]
        if let parent { meta["parents"] = [parent] }
        var req = try await authorized("\(Self.api)/files?fields=id", method: "POST")
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: meta)
        let (data, resp) = try await Self.send(req)
        try Self.check(data, resp, "Make folder")
        guard let id = Self.json(data)["id"] as? String else { throw DriveError("Make folder: no id") }
        UserDefaults.standard.set(id, forKey: key)
        log("Made folder \(name) in My Drive.")
        return id
    }

    private func probeFolder() async throws -> String {
        try await folder(Keys.folderID, name: "Lightsmith Probe", parent: nil)
    }

    // MARK: Resumable upload of an original

    /// Makes a 34 MB file, starts a resumable upload session, and hands the bytes to the
    /// background session. Leave the app, lock the phone, and see when it finishes.
    func uploadOriginal() async {
        guard pending == nil else { log("An upload is already pending: resume or forget it first."); return }
        await run("Upload") {
            let parent = try await self.probeFolder()
            let name = "DSCF\(String(format: "%04d", Int.random(in: 1000...9999))).RAF"
            _ = try await Self.makeRandomFile(name: name, megabytes: Self.sizeMB)
            let size = Int64(Self.sizeMB) * 1_048_576
            let made = Date()

            var req = try await self.authorized("\(Self.upload)?uploadType=resumable&fields=id,name,size", method: "POST")
            req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
            req.setValue("\(size)", forHTTPHeaderField: "X-Upload-Content-Length")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["name": name, "parents": [parent]])
            let (data, resp) = try await Self.send(req)
            try Self.check(data, resp, "Start upload")
            guard let location = resp.value(forHTTPHeaderField: "Location"), let uri = URL(string: location) else {
                throw DriveError("Start upload: no session URI")
            }
            self.pending = PendingUpload(sessionURI: uri, name: name, size: size, started: made)
            self.sent = 0
            try await self.startTransfer(from: 0)
            self.log("Uploading \(name) (\(Self.sizeMB) MB) in the background. Session started in \(self.ms(since: made)) ms.")
        }
    }

    /// The same 34 MB resumable upload through an ordinary (foreground) session, with the app
    /// kept open: compared with the background session, it shows whether iOS paces background
    /// uploads or the network is simply slow upstream. Keep the app open until it's done.
    func uploadForeground() async {
        await run("Foreground upload") {
            let parent = try await self.probeFolder()
            let name = "DSCF\(String(format: "%04d", Int.random(in: 1000...9999)))-fg.RAF"
            let file = try await Self.makeRandomFile(name: name, megabytes: Self.sizeMB)
            defer { try? FileManager.default.removeItem(at: file) }
            let size = Int64(Self.sizeMB) * 1_048_576

            var req = try await self.authorized("\(Self.upload)?uploadType=resumable&fields=id,name,size", method: "POST")
            req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
            req.setValue("\(size)", forHTTPHeaderField: "X-Upload-Content-Length")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["name": name, "parents": [parent]])
            let (data, resp) = try await Self.send(req)
            try Self.check(data, resp, "Start upload")
            guard let location = resp.value(forHTTPHeaderField: "Location"), let uri = URL(string: location) else {
                throw DriveError("Start upload: no session URI")
            }
            self.log("Foreground upload of \(name) started. Keep the app open.")
            var put = URLRequest(url: uri)
            put.httpMethod = "PUT"
            put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let start = Date()
            let (body, presp) = try await URLSession.shared.upload(for: put, fromFile: file)
            let http = presp as! HTTPURLResponse
            try Self.check(body, http, "Foreground upload")
            let secs = Date().timeIntervalSince(start)
            self.log("Foreground: uploaded \(name) in \(String(format: "%.1f", secs)) s, \(String(format: "%.2f", Double(size) / 1_048_576 / max(secs, 0.001))) MB/s.")
        }
    }

    /// Asks Google how much of the pending upload arrived, then sends the rest. Also finishes
    /// the bookkeeping if the upload already completed while the app wasn't watching.
    func resumeUpload() async {
        guard pending != nil else { log("No pending upload."); return }
        await run("Resume") {
            let running = await DriveUploads.shared.runningTaskCount()
            if running > 0 {
                self.log("A background transfer is still running (\(running)). Cancel it first to test resuming.")
                return
            }
            guard let received = try await self.queryReceived() else { return }
            self.pending?.attempts += 1
            try await self.startTransfer(from: received)
            self.log("Resuming from \(received / 1_048_576) MB of \(Self.sizeMB) MB (attempt \(self.pending?.attempts ?? 0)).")
        }
    }

    /// Cancels the running transfer, to test resuming.
    func cancelTransfer() async {
        let n = await DriveUploads.shared.cancelAll()
        log("Cancelled \(n) transfer(s) at about \(sent / 1_048_576) MB. Tap Resume.")
    }

    func forgetUpload() {
        guard let p = pending else { return }
        Task { _ = await DriveUploads.shared.cancelAll() }
        try? FileManager.default.removeItem(at: Self.stagingURL(p.name))
        pending = nil
        sent = 0
        log("Forgot the pending upload.")
    }

    /// `nil` when the upload turned out to be finished (or the session is gone).
    private func queryReceived() async throws -> Int64? {
        guard let p = pending else { return nil }
        var req = URLRequest(url: p.sessionURI)
        req.httpMethod = "PUT"
        req.setValue("bytes */\(p.size)", forHTTPHeaderField: "Content-Range")
        req.setValue("0", forHTTPHeaderField: "Content-Length")
        let (data, resp) = try await Self.send(req)
        switch resp.statusCode {
        case 200, 201:
            finished(data: data, status: resp.statusCode, error: nil, inBackground: false)
            return nil
        case 308:
            // "Range: bytes=0-12345" is the last byte received; no header means nothing yet.
            guard let range = resp.value(forHTTPHeaderField: "Range"),
                  let last = range.split(separator: "-").last.flatMap({ Int64($0) }) else { return 0 }
            return last + 1
        case 404, 410:
            log("The upload session expired (HTTP \(resp.statusCode)). Forget it and start again.")
            return nil
        default:
            try Self.check(data, resp, "Upload status")
            return nil
        }
    }

    /// Writes the part not yet sent to its own file (background uploads must come from a file)
    /// and hands it to the background session.
    private func startTransfer(from offset: Int64) async throws {
        guard var p = pending else { return }
        let source = Self.stagingURL(p.name)
        var body = source
        if offset > 0 {
            body = source.deletingPathExtension().appendingPathExtension("part")
            try await Task.detached {
                let handle = try FileHandle(forReadingFrom: source)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(offset))
                let rest = try handle.readToEnd() ?? Data()
                try rest.write(to: body)
            }.value
        }
        var req = URLRequest(url: p.sessionURI)
        req.httpMethod = "PUT"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if offset > 0 {
            req.setValue("bytes \(offset)-\(p.size - 1)/\(p.size)", forHTTPHeaderField: "Content-Range")
        }
        p.offset = offset
        pending = p
        sent = offset
        DriveUploads.shared.start(req, file: body)
    }

    // Called by DriveUploads.

    func progressed(_ bytes: Int64) {
        guard let p = pending else { return }
        sent = p.offset + bytes
    }

    func finished(data: Data, status: Int?, error: Error?, inBackground: Bool) {
        guard let p = pending else { return }
        let state = inBackground ? " (app in background)" : ""
        if let status, status == 200 || status == 201 {
            let secs = Date().timeIntervalSince(p.started)
            let rate = Double(p.size) / 1_048_576 / max(secs, 0.001)
            log("Uploaded \(p.name) in \(Int(secs)) s from the start, \(String(format: "%.1f", rate)) MB/s overall, \(p.attempts) attempt(s)\(state).")
            try? FileManager.default.removeItem(at: Self.stagingURL(p.name))
            try? FileManager.default.removeItem(at: Self.stagingURL(p.name).deletingPathExtension().appendingPathExtension("part"))
            pending = nil
            sent = 0
        } else if let error {
            log("Transfer stopped at \(sent / 1_048_576) MB\(state): \(error.localizedDescription). Resume to continue.")
        } else {
            let text = String(data: data.prefix(300), encoding: .utf8) ?? ""
            log("Transfer ended with HTTP \(status.map(String.init) ?? "?")\(state): \(text). Resume to check.")
        }
    }

    private func reportRunningTasks() async {
        let n = await DriveUploads.shared.runningTaskCount()
        if pending != nil {
            log(n > 0 ? "\(n) background transfer(s) still running from before this launch."
                      : "No transfer running. Tap Resume to ask Google how much arrived.")
        }
    }

    // MARK: Many small records

    /// Writes `count` small JSON files, 4 at a time, as the library's records would be.
    /// Measures the per-file cost and whether Drive starts refusing (rate limits).
    func writeRecords(count: Int) async {
        await run("Records") {
            let parent = try await self.probeFolder()
            let folder = try await self.folder(Keys.recordsID, name: "Records", parent: parent)
            let start = Date()
            var failures: [Int: Int] = [:]
            var done = 0
            for batch in stride(from: 0, to: count, by: 4) {
                await withTaskGroup(of: Int?.self) { group in
                    for i in batch..<min(batch + 4, count) {
                        group.addTask { await self.writeRecord(index: i, folder: folder) }
                    }
                    for await status in group {
                        if let status { failures[status, default: 0] += 1 } else { done += 1 }
                    }
                }
            }
            let secs = Date().timeIntervalSince(start)
            let failed = failures.map { "HTTP \($0.key) ×\($0.value)" }.joined(separator: ", ")
            self.log("Wrote \(done) of \(count) records in \(String(format: "%.1f", secs)) s (\(Int(secs * 1000) / max(count, 1)) ms each, 4 at a time)\(failed.isEmpty ? "" : ". Failed: \(failed)").")
        }
    }

    /// `nil` on success, otherwise the HTTP status (0 for a network error).
    private func writeRecord(index: Int, folder: String) async -> Int? {
        let boundary = "keepers-\(UUID().uuidString)"
        let meta = try! JSONSerialization.data(withJSONObject: [
            "name": String(format: "DSCF%04d.json", index), "parents": [folder], "mimeType": "application/json",
        ])
        let content = try! JSONSerialization.data(withJSONObject: [
            "version": 1, "key": "DSCF\(index).RAF-34000000", "variant": UUID().uuidString,
            "settings": ["exposure": 0.3, "contrast": 0.1, "film": "Classic Chrome"],
            "modified": ["date": Date().timeIntervalSince1970, "device": "iPhone"],
        ])
        var body = Data()
        body.append("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".data(using: .utf8)!)
        body.append(meta)
        body.append("\r\n--\(boundary)\r\nContent-Type: application/json\r\n\r\n".data(using: .utf8)!)
        body.append(content)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        do {
            var req = try await authorized("\(Self.upload)?uploadType=multipart&fields=id", method: "POST")
            req.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            let (_, resp) = try await Self.send(req)
            return (200..<300).contains(resp.statusCode) ? nil : resp.statusCode
        } catch {
            return 0
        }
    }

    /// Lists the records folder page by page, as a launch would.
    func timeListing() async {
        await run("Listing") {
            guard let folder = UserDefaults.standard.string(forKey: Keys.recordsID) else {
                self.log("Write some records first.")
                return
            }
            let start = Date()
            var count = 0, pages = 0
            var token: String?
            repeat {
                var c = URLComponents(string: "\(Self.api)/files")!
                c.queryItems = [
                    .init(name: "q", value: "'\(folder)' in parents and trashed = false"),
                    .init(name: "pageSize", value: "1000"),
                    .init(name: "fields", value: "nextPageToken,files(id,name,modifiedTime,size)"),
                ] + (token.map { [.init(name: "pageToken", value: $0)] } ?? [])
                let (data, resp) = try await Self.send(self.authorized(c.url!.absoluteString))
                try Self.check(data, resp, "List")
                let body = Self.json(data)
                count += (body["files"] as? [Any])?.count ?? 0
                pages += 1
                token = body["nextPageToken"] as? String
            } while token != nil
            self.log("Listed \(count) records in \(self.ms(since: start)) ms (\(pages) page(s)).")
        }
    }

    // MARK: Changes

    /// Remembers "now" in Drive's change feed.
    func markChanges() async {
        await run("Changes") {
            let (data, resp) = try await Self.send(self.authorized("\(Self.api)/changes/startPageToken"))
            try Self.check(data, resp, "Start token")
            guard let token = Self.json(data)["startPageToken"] as? String else { throw DriveError("No start token") }
            UserDefaults.standard.set(token, forKey: Keys.pageToken)
            self.log("Marked the change feed. Make changes (here, or later from the Mac app), then Check.")
        }
    }

    /// Everything that changed since the mark, and how long asking took.
    func checkChanges() async {
        await run("Changes") {
            guard var token = UserDefaults.standard.string(forKey: Keys.pageToken) else {
                self.log("Mark the change feed first.")
                return
            }
            let start = Date()
            var names: [String] = []
            var removed = 0
            while true {
                var c = URLComponents(string: "\(Self.api)/changes")!
                c.queryItems = [
                    .init(name: "pageToken", value: token), .init(name: "pageSize", value: "1000"),
                    .init(name: "fields", value: "nextPageToken,newStartPageToken,changes(fileId,removed,time,file(name))"),
                ]
                let (data, resp) = try await Self.send(self.authorized(c.url!.absoluteString))
                try Self.check(data, resp, "Changes")
                let body = Self.json(data)
                for change in body["changes"] as? [[String: Any]] ?? [] {
                    if change["removed"] as? Bool == true { removed += 1 }
                    if let file = change["file"] as? [String: Any], let name = file["name"] as? String { names.append(name) }
                }
                if let next = body["nextPageToken"] as? String { token = next; continue }
                if let fresh = body["newStartPageToken"] as? String { token = fresh }
                break
            }
            UserDefaults.standard.set(token, forKey: Keys.pageToken)
            let sample = names.prefix(5).joined(separator: ", ")
            self.log("\(names.count + removed) change(s) in \(self.ms(since: start)) ms\(removed > 0 ? " (\(removed) removed)" : "")\(sample.isEmpty ? "" : ": \(sample)\(names.count > 5 ? "…" : "")").")
        }
    }

    // MARK: Download

    /// Downloads the newest original in the probe folder, to time getting an original back.
    func downloadNewest() async {
        await run("Download") {
            let parent = try await self.probeFolder()
            var c = URLComponents(string: "\(Self.api)/files")!
            c.queryItems = [
                .init(name: "q", value: "'\(parent)' in parents and name contains '.RAF' and trashed = false"),
                .init(name: "orderBy", value: "modifiedTime desc"), .init(name: "pageSize", value: "1"),
                .init(name: "fields", value: "files(id,name,size)"),
            ]
            let (data, resp) = try await Self.send(self.authorized(c.url!.absoluteString))
            try Self.check(data, resp, "Find original")
            guard let file = (Self.json(data)["files"] as? [[String: Any]])?.first,
                  let id = file["id"] as? String, let name = file["name"] as? String else {
                self.log("No uploaded original yet.")
                return
            }
            let start = Date()
            let req = try await self.authorized("\(Self.api)/files/\(id)?alt=media")
            let (url, dresp) = try await URLSession.shared.download(for: req)
            let http = dresp as! HTTPURLResponse
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try? FileManager.default.removeItem(at: url)
            guard http.statusCode == 200 else { throw DriveError("Download: HTTP \(http.statusCode)") }
            let secs = Date().timeIntervalSince(start)
            self.log("Downloaded \(name) (\(size / 1_048_576) MB) in \(String(format: "%.1f", secs)) s, \(String(format: "%.1f", Double(size) / 1_048_576 / max(secs, 0.001))) MB/s.")
        }
    }

    // MARK: Helpers

    private func run(_ what: String, _ body: @escaping () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do { try await body() } catch { log("\(what) failed: \(error.localizedDescription)") }
    }

    private func authorized(_ url: String, method: String = "GET") async throws -> URLRequest {
        let token = try await validToken()
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return req
    }

    nonisolated private static func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, resp as! HTTPURLResponse)
    }

    nonisolated private static func check(_ data: Data, _ resp: HTTPURLResponse, _ what: String) throws {
        guard (200..<300).contains(resp.statusCode) else {
            throw DriveError("\(what): HTTP \(resp.statusCode) \(String(data: data.prefix(300), encoding: .utf8) ?? "")")
        }
    }

    nonisolated private static func json(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    nonisolated private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func stagingURL(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DriveProbe", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    /// Random bytes, so nothing along the way can compress them.
    nonisolated private static func makeRandomFile(name: String, megabytes: Int) async throws -> URL {
        let url = stagingURL(name)
        try await Task.detached {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            var chunk = [UInt8](repeating: 0, count: 1_048_576)
            for _ in 0..<megabytes {
                _ = SecRandomCopyBytes(kSecRandomDefault, chunk.count, &chunk)
                try handle.write(contentsOf: chunk)
            }
        }.value
        return url
    }

    private static func ago(_ date: Date) -> String {
        let s = Int(Date().timeIntervalSince(date))
        if s < 3600 { return "\(s / 60) min" }
        if s < 86_400 { return "\(s / 3600) h" }
        return "\(s / 86_400) days"
    }

    private func ms(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    private func savePending() {
        if let pending, let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: Keys.pending)
        } else {
            UserDefaults.standard.removeObject(forKey: Keys.pending)
        }
    }

    private static let logKey = "driveProbe.log"

    /// Kept across launches (the last 300 lines), since the checks involve quitting and
    /// relaunching.
    func log(_ text: String) {
        lines.append(Line(text: text))
        if lines.count > 300 { lines.removeFirst(lines.count - 300) }
        if let data = try? JSONEncoder().encode(lines) { UserDefaults.standard.set(data, forKey: Self.logKey) }
    }

    func clearLog() {
        lines = []
        UserDefaults.standard.removeObject(forKey: Self.logKey)
    }

    private static func savedLog() -> [Line] {
        guard let data = UserDefaults.standard.data(forKey: logKey),
              let lines = try? JSONDecoder().decode([Line].self, from: data) else { return [] }
        return lines
    }

    var report: String {
        let fmt = Date.FormatStyle().month(.abbreviated).day().hour().minute().second()
        var out = ["## Google Drive direct (spike 8)", "Signed in: \(signedIn ? "yes" : "no")",
                   "Storage: \(quota ?? "-")"]
        if let p = pending { out.append("Pending upload: \(p.name), \(sent / 1_048_576) of \(p.size / 1_048_576) MB, \(p.attempts) attempt(s)") }
        out.append("\nLog:")
        out += lines.map { "\($0.date.formatted(fmt))  \($0.text)" }
        return out.joined(separator: "\n")
    }
}

struct DriveError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Owns the background `URLSession` for originals. Made at launch (see SpikeApp) so a
/// transfer that finished while the app was gone reports back.
final class DriveUploads: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = DriveUploads()
    static let identifier = "fujidrop.spike.drive-uploads"

    /// From `application(_:handleEventsForBackgroundURLSession:)`; called once events are in.
    var backgroundCompletion: (() -> Void)?
    private var bodies: [Int: Data] = [:]
    private let lock = NSLock()

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func wake() { _ = session }

    func start(_ request: URLRequest, file: URL) {
        session.uploadTask(with: request, fromFile: file).resume()
    }

    func runningTaskCount() async -> Int {
        await session.allTasks.filter { $0.state == .running || $0.state == .suspended }.count
    }

    func cancelAll() async -> Int {
        let tasks = await session.allTasks
        tasks.forEach { $0.cancel() }
        return tasks.count
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        Task { @MainActor in DriveProbe.shared.progressed(totalBytesSent) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); bodies[dataTask.taskIdentifier, default: Data()].append(data); lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let body = bodies.removeValue(forKey: task.taskIdentifier) ?? Data(); lock.unlock()
        let status = (task.response as? HTTPURLResponse)?.statusCode
        Task { @MainActor in
            let background = UIApplication.shared.applicationState == .background
            DriveProbe.shared.finished(data: body, status: status, error: error, inBackground: background)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

/// The refresh token, in the Keychain.
private enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "fujidrop.spike.drive",
        kSecAttrAccount as String: "refresh-token",
    ]

    static func save(_ token: String) {
        delete()
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    static func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

/// The section in the Spike app's list.
struct DriveProbeSection: View {
    @ObservedObject var probe: DriveProbe
    @Environment(\.webAuthenticationSession) private var webAuth

    var body: some View {
        Section {
            if !probe.signedIn {
                TextField("iOS client ID (….apps.googleusercontent.com)", text: $probe.clientID)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Sign in with Google") { Task { await signIn() } }
                    .disabled(probe.callbackScheme == nil)
            } else {
                LabeledContent("Storage", value: probe.quota ?? "–")
                if let p = probe.pending {
                    ProgressView(value: Double(probe.sent), total: Double(p.size)) {
                        Text("\(p.name): \(probe.sent / 1_048_576) of \(p.size / 1_048_576) MB").font(.caption)
                    }
                    Button("Cancel transfer (to test resuming)") { Task { await probe.cancelTransfer() } }
                    Button("Resume / check upload") { Task { await probe.resumeUpload() } }
                    Button("Forget this upload", role: .destructive) { probe.forgetUpload() }
                } else {
                    Button("Upload a 34 MB original") { Task { await probe.uploadOriginal() } }
                    Button("Upload 34 MB in the foreground (keep app open)") { Task { await probe.uploadForeground() } }
                }
                Button("Download newest original") { Task { await probe.downloadNewest() } }
                Button("Write 100 small records") { Task { await probe.writeRecords(count: 100) } }
                Button("Write 1,000 small records") { Task { await probe.writeRecords(count: 1000) } }
                Button("Time listing records") { Task { await probe.timeListing() } }
                Button("Mark change feed") { Task { await probe.markChanges() } }
                Button("Check for changes") { Task { await probe.checkChanges() } }
                Button("Refresh storage") { Task { try? await probe.readQuota() } }
                Button("Sign out", role: .destructive) { probe.signOut() }
            }
            ForEach(probe.lines.suffix(30).reversed()) { line in
                Text(line.text).font(.caption2.monospaced()).textSelection(.enabled)
            }
            if !probe.lines.isEmpty { Button("Clear log", role: .destructive) { probe.clearLog() } }
        } header: {
            Text("7. Google Drive direct (no camera needed)")
        } footer: {
            Text("""
            Upload an original, then leave the app and lock the phone: the log says when it \
            finished and whether the app was in the background. Cancel partway and Resume to \
            test picking up where it stopped; force-quit once mid-upload, reopen, and Resume. \
            Write 1,000 records and Time listing them. Mark the change feed, write 100 records, \
            then Check. Come back after 8 days: if the token refresh fails, the OAuth app needs \
            publishing. Only files this app made are visible to it, so files added to the \
            folder from Drive's website won't show.
            """)
        }
        .disabled(probe.busy)
    }

    private func signIn() async {
        guard let url = probe.signInURL(), let scheme = probe.callbackScheme else { return }
        do {
            let callback = try await webAuth.authenticate(using: url, callbackURLScheme: scheme)
            await probe.finishSignIn(callback)
        } catch {
            probe.signInFailed(error)
        }
    }
}
