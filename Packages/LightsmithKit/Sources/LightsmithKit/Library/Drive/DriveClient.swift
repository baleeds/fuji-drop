import Foundation
import os

/// Gives `DriveClient` an access token (`DriveAuth` does, with refresh).
public protocol DriveTokenProvider: Sendable {
    func accessToken() async throws -> String
    /// Google answered 401 with the last token: drop it so the next call refreshes.
    func tokenRejected() async
}

/// When and how often a failed request is tried again: 403 rate limits, 429, 5xx and network
/// errors, with exponential backoff and jitter.
public struct DriveRetryPolicy: Sendable {
    public var maxAttempts: Int
    public var baseDelay: TimeInterval
    public var maxDelay: TimeInterval
    /// Waits between attempts (tests pass one that returns at once).
    public var sleep: @Sendable (TimeInterval) async throws -> Void

    public init(maxAttempts: Int = 6, baseDelay: TimeInterval = 1, maxDelay: TimeInterval = 32,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.maxAttempts = maxAttempts
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.sleep = sleep
    }

    /// The wait before attempt `attempt + 1` (attempt counts from 1).
    public func delay(after attempt: Int) -> TimeInterval {
        let exp = min(maxDelay, baseDelay * pow(2, Double(attempt - 1)))
        return exp + Double.random(in: 0...(baseDelay / 2))
    }
}

/// The Drive v3 REST calls the store needs, over an injectable transport. Request shapes are
/// the ones spike 8 proved on the phone (`Apps/Spike/DriveProbe.swift`).
public struct DriveClient: Sendable {
    public static let folderType = "application/vnd.google-apps.folder"
    /// What every file call asks Drive for.
    public static let fileFields = "id,name,mimeType,parents,appProperties,trashed,headRevisionId,size"

    public var api = URL(string: "https://www.googleapis.com/drive/v3")!
    public var upload = URL(string: "https://www.googleapis.com/upload/drive/v3/files")!
    public let transport: DriveTransport
    public let tokens: DriveTokenProvider
    public var retry: DriveRetryPolicy

    static let log = Logger(subsystem: "LightsmithKit", category: "Drive")

    public init(transport: DriveTransport, tokens: DriveTokenProvider, retry: DriveRetryPolicy = DriveRetryPolicy()) {
        self.transport = transport
        self.tokens = tokens
        self.retry = retry
    }

    // MARK: Sending

    /// Sends with the access token, retrying what's worth retrying, and returns a 2xx (or one
    /// of `accept`). Throws `DriveError` for other statuses and the last network error when
    /// retries run out.
    func send(_ request: DriveRequest, authorized: Bool = true, accept: Set<Int> = [], retries: Bool = true) async throws -> DriveResponse {
        var attempt = 0
        var refreshed = false
        while true {
            attempt += 1
            var req = request
            if authorized { req.headers["Authorization"] = "Bearer \(try await tokens.accessToken())" }
            let response: DriveResponse
            do {
                response = try await transport.send(req)
            } catch let error as URLError where error.code != .cancelled {
                guard retries, attempt < retry.maxAttempts else { throw error }
                try await retry.sleep(retry.delay(after: attempt))
                continue
            }
            if (200..<300).contains(response.status) || accept.contains(response.status) { return response }
            let (reason, message) = Self.reason(response)
            if response.status == 401, authorized, !refreshed {
                refreshed = true
                await tokens.tokenRejected()
                continue
            }
            if response.status == 401 { throw DriveError.signedOut }
            if response.status == 404 { throw DriveError.notFound }
            if Self.isStorageFull(reason: reason, message: message) { throw DriveError.storageFull }
            if retries, Self.isRetryable(response.status, reason: reason), attempt < retry.maxAttempts {
                Self.log.info("Drive \(response.status) (\(reason ?? "-", privacy: .public)); retrying")
                try await retry.sleep(retry.delay(after: attempt))
                continue
            }
            throw DriveError.http(status: response.status, reason: reason, message: message)
        }
    }

    static func isRetryable(_ status: Int, reason: String?) -> Bool {
        if status == 429 || (500..<600).contains(status) { return true }
        if status == 403, let reason, ["rateLimitExceeded", "userRateLimitExceeded", "backendError", "quotaExceeded"].contains(reason) {
            return true
        }
        return false
    }

    /// The owner's Drive is full. Google's `quotaExceeded` is also its reason for a request
    /// quota (a rate limit), so it counts only when the message says storage.
    static func isStorageFull(reason: String?, message: String?) -> Bool {
        if reason == "storageQuotaExceeded" { return true }
        return reason == "quotaExceeded" && (message ?? "").localizedCaseInsensitiveContains("storage")
    }

    /// Google's error body: `{"error": {"errors": [{"reason": …}], "message": …}}`.
    static func reason(_ response: DriveResponse) -> (String?, String) {
        let error = response.json["error"] as? [String: Any]
        let reason = (error?["errors"] as? [[String: Any]])?.first?["reason"] as? String
            ?? (error?["status"] as? String)
        let message = error?["message"] as? String ?? String(data: response.body.prefix(300), encoding: .utf8) ?? ""
        return (reason, message)
    }

    private func url(_ base: URL, _ path: String = "", _ query: [String: String] = [:]) -> URL {
        var c = URLComponents(url: path.isEmpty ? base : base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        // "+" in a query value reads as a space to Google.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    private static func jsonBody(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func file(_ response: DriveResponse) throws -> DriveFile {
        guard let file = DriveFile(json: response.json) else { throw DriveError.malformed("no file in the reply") }
        return file
    }

    // MARK: Files

    /// Every file matching `query`, page by page.
    public func list(_ query: DriveQuery, pageSize: Int = 1000) async throws -> [DriveFile] {
        var files: [DriveFile] = []
        var token: String?
        repeat {
            var params = ["q": query.text, "pageSize": "\(pageSize)", "spaces": "drive",
                          "fields": "nextPageToken,files(\(Self.fileFields))"]
            if let token { params["pageToken"] = token }
            let response = try await send(DriveRequest(url: url(api, "files", params)))
            let body = response.json
            files += (body["files"] as? [[String: Any]] ?? []).compactMap(DriveFile.init(json:))
            token = body["nextPageToken"] as? String
        } while token != nil
        return files
    }

    public func get(_ id: String) async throws -> DriveFile {
        try Self.file(try await send(DriveRequest(url: url(api, "files/\(id)", ["fields": Self.fileFields]))))
    }

    /// A file's bytes, or a range of them.
    /// `bulkOnCellular`: an original's bytes (see `DriveRequest.bulkOnCellular`).
    public func download(_ id: String, range: Range<Int64>? = nil, bulkOnCellular: Bool? = nil) async throws -> Data {
        var req = DriveRequest(url: url(api, "files/\(id)", ["alt": "media"]))
        req.bulkOnCellular = bulkOnCellular
        if let range { req.headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound - 1)" }
        return try await send(req).body
    }

    /// A file with no content (a folder).
    public func createFolder(_ name: String, parent: String?, appProperties: [String: String] = [:]) async throws -> DriveFile {
        var meta: [String: Any] = ["name": name, "mimeType": Self.folderType]
        if let parent { meta["parents"] = [parent] }
        if !appProperties.isEmpty { meta["appProperties"] = appProperties }
        let req = DriveRequest(method: "POST", url: url(api, "files", ["fields": Self.fileFields]),
                               headers: ["Content-Type": "application/json; charset=UTF-8"], body: try Self.jsonBody(meta))
        return try Self.file(try await send(req))
    }

    /// A small file with content, in one multipart request.
    public func create(_ name: String, parent: String, appProperties: [String: String], data: Data,
                       mimeType: String) async throws -> DriveFile {
        let meta: [String: Any] = ["name": name, "parents": [parent], "appProperties": appProperties, "mimeType": mimeType]
        let (type, body) = try Self.multipart(meta, data: data, mimeType: mimeType)
        let req = DriveRequest(method: "POST", url: url(upload, "", ["uploadType": "multipart", "fields": Self.fileFields]),
                               headers: ["Content-Type": type], body: body)
        return try Self.file(try await send(req))
    }

    /// Replaces a file's content (a new head revision), and with `appProperties`, those too,
    /// in the same request, so the two never disagree.
    public func update(_ id: String, data: Data, mimeType: String, appProperties: [String: String]? = nil) async throws -> DriveFile {
        let req: DriveRequest
        if let appProperties {
            let (type, body) = try Self.multipart(["appProperties": appProperties], data: data, mimeType: mimeType)
            req = DriveRequest(method: "PATCH", url: url(upload, id, ["uploadType": "multipart", "fields": Self.fileFields]),
                               headers: ["Content-Type": type], body: body)
        } else {
            req = DriveRequest(method: "PATCH", url: url(upload, id, ["uploadType": "media", "fields": Self.fileFields]),
                               headers: ["Content-Type": mimeType], body: data)
        }
        return try Self.file(try await send(req))
    }

    /// A `multipart/related` body: the metadata, then the content.
    static func multipart(_ meta: [String: Any], data: Data, mimeType: String) throws -> (contentType: String, body: Data) {
        let boundary = "keepers-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(try jsonBody(meta))
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return ("multipart/related; boundary=\(boundary)", body)
    }

    /// Changes a file's metadata (`["trashed": true]`, say).
    public func updateMetadata(_ id: String, _ changes: [String: Any]) async throws -> DriveFile {
        let req = DriveRequest(method: "PATCH", url: url(api, "files/\(id)", ["fields": Self.fileFields]),
                               headers: ["Content-Type": "application/json; charset=UTF-8"], body: try Self.jsonBody(changes))
        return try Self.file(try await send(req))
    }

    /// Moves a file from its folders to `parent` (a metadata change: no bytes travel), with
    /// `changes` (a new name, properties) in the same request (docs/DRIVE-ADOPT-PLAN.md).
    public func move(_ id: String, to parent: String, from parents: [String], _ changes: [String: Any] = [:]) async throws -> DriveFile {
        var query = ["fields": Self.fileFields, "addParents": parent]
        let removing = parents.filter { $0 != parent }
        if !removing.isEmpty { query["removeParents"] = removing.joined(separator: ",") }
        let req = DriveRequest(method: "PATCH", url: url(api, "files/\(id)", query),
                               headers: ["Content-Type": "application/json; charset=UTF-8"], body: try Self.jsonBody(changes))
        return try Self.file(try await send(req))
    }

    /// Drive's own thumbnail of a file, about `size` px on the long side, for formats the app
    /// can't find a preview in; nil when Drive has none.
    public func thumbnail(_ id: String, size: Int) async throws -> Data? {
        let meta = try await send(DriveRequest(url: url(api, "files/\(id)", ["fields": "thumbnailLink"]))).json
        guard let link = meta["thumbnailLink"] as? String else { return nil }
        // The link ends in "=s220" (its size); ask for ours.
        let sized = link.range(of: "=s", options: .backwards).map { String(link[..<$0.lowerBound]) } ?? link
        guard let thumb = URL(string: "\(sized)=s\(size)") else { return nil }
        let response = try await send(DriveRequest(url: thumb))
        return response.body.isEmpty ? nil : response.body
    }

    /// Moves a file to Drive's trash (the owner can restore it from there for 30 days).
    public func trash(_ id: String) async throws {
        do { _ = try await updateMetadata(id, ["trashed": true]) } catch DriveError.notFound {}
    }

    // MARK: Changes

    public func startPageToken() async throws -> String {
        let response = try await send(DriveRequest(url: url(api, "changes/startPageToken")))
        guard let token = response.json["startPageToken"] as? String else { throw DriveError.malformed("no startPageToken") }
        return token
    }

    public func changes(since token: String, pageSize: Int = 1000) async throws -> DriveChangePage {
        let params = ["pageToken": token, "pageSize": "\(pageSize)", "spaces": "drive", "includeRemoved": "true",
                      "fields": "nextPageToken,newStartPageToken,changes(fileId,removed,file(\(Self.fileFields)))"]
        let body = try await send(DriveRequest(url: url(api, "changes", params))).json
        let changes = (body["changes"] as? [[String: Any]] ?? []).compactMap { c -> DriveChange? in
            guard let id = c["fileId"] as? String else { return nil }
            return DriveChange(fileId: id, removed: c["removed"] as? Bool ?? false,
                               file: (c["file"] as? [String: Any]).flatMap(DriveFile.init(json:)))
        }
        return DriveChangePage(changes: changes, nextPageToken: body["nextPageToken"] as? String,
                               newStartPageToken: body["newStartPageToken"] as? String)
    }

    /// Storage used and the limit (nil limit: unlimited).
    public func storageQuota() async throws -> (used: Int64, limit: Int64?) {
        let body = try await send(DriveRequest(url: url(api, "about", ["fields": "storageQuota"]))).json
        let quota = body["storageQuota"] as? [String: Any] ?? [:]
        func int(_ key: String) -> Int64? { (quota[key] as? String).flatMap(Int64.init) }
        return (int("usage") ?? 0, int("limit"))
    }

    // MARK: Resumable uploads

    /// Starts a resumable upload session and returns its URI (good for about a week).
    public func startUpload(_ name: String, parent: String, appProperties: [String: String], size: Int64,
                            mimeType: String = "application/octet-stream") async throws -> URL {
        let meta: [String: Any] = ["name": name, "parents": [parent], "appProperties": appProperties]
        let req = DriveRequest(method: "POST", url: url(upload, "", ["uploadType": "resumable", "fields": Self.fileFields]),
                               headers: ["Content-Type": "application/json; charset=UTF-8",
                                         "X-Upload-Content-Type": mimeType, "X-Upload-Content-Length": "\(size)"],
                               body: try Self.jsonBody(meta))
        let response = try await send(req)
        guard let location = response.header("Location"), let uri = URL(string: location) else {
            throw DriveError.malformed("no upload session URI")
        }
        return uri
    }

    /// Asks Google how much of an upload arrived (`Content-Range: bytes */size`).
    public func uploadStatus(_ session: URL, size: Int64) async throws -> DriveUploadStatus {
        let req = DriveRequest(method: "PUT", url: session, headers: ["Content-Range": "bytes */\(size)", "Content-Length": "0"])
        return try Self.uploadStatus(try await send(req, authorized: false, accept: [308, 404, 410]))
    }

    /// Sends `data` as the bytes from `offset` on. Not retried here: after a failure the store
    /// asks for the status first, as Google recommends, and sends from there.
    public func uploadChunk(_ session: URL, data: Data, offset: Int64, size: Int64, cellular: Bool = true) async throws -> DriveUploadStatus {
        let last = offset + Int64(data.count) - 1
        let req = DriveRequest(method: "PUT", url: session,
                               headers: ["Content-Range": "bytes \(offset)-\(last)/\(size)", "Content-Type": "application/octet-stream"],
                               body: data).bulk(cellular: cellular)
        return try Self.uploadStatus(try await send(req, authorized: false, accept: [308, 404, 410], retries: false))
    }

    /// A request that sends the rest of an upload from `offset`, for a background session to
    /// take over (its body must come from a file).
    public func uploadRequest(_ session: URL, offset: Int64, size: Int64, cellular: Bool = true) -> URLRequest {
        var req = URLRequest(url: session)
        req.applyBulk(cellular: cellular)
        req.httpMethod = "PUT"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if offset > 0 { req.setValue("bytes \(offset)-\(size - 1)/\(size)", forHTTPHeaderField: "Content-Range") }
        return req
    }

    static func uploadStatus(_ response: DriveResponse) throws -> DriveUploadStatus {
        switch response.status {
        case 200, 201: return .complete(try file(response))
        case 308:
            // "Range: bytes=0-12345" is the last byte received; no header means nothing yet.
            guard let range = response.header("Range"), let last = range.split(separator: "-").last.flatMap({ Int64($0) }) else {
                return .incomplete(confirmed: 0)
            }
            return .incomplete(confirmed: last + 1)
        default: return .expired
        }
    }
}
