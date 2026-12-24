@testable import LightsmithKit
import CryptoKit
import Foundation

/// Google Drive in memory, behind `DriveTransport`: files, folders, revisions, the change
/// feed, searches, ranged downloads and resumable upload sessions, with failures to inject.
/// Several `DriveStore`s on one `FakeDrive` play several devices on one Google account.
final class FakeDrive: DriveTransport, @unchecked Sendable {
    struct File {
        var id: String
        var name: String
        var mimeType: String
        var parents: [String]
        var appProperties: [String: String]
        var trashed = false
        var content = Data()
        var revision = 0
        /// Made by the owner, not by Lightsmith: hidden from `drive.file` requests while
        /// `ownFilesHidden` is set.
        var ownersOwn = false
        /// Made by `files.copy`.
        var copied = false
        var isFolder: Bool { mimeType == DriveClient.folderType }
    }

    struct Session {
        var name: String
        var parents: [String]
        var appProperties: [String: String]
        var size: Int64
        var received = Data()
        var fileId: String?
        var expired = false
    }

    enum Failure {
        /// The connection drops (`URLError`).
        case network
        /// Google answers with a status and an error reason ("userRateLimitExceeded").
        case status(Int, reason: String)
        /// A chunk upload where Google gets the first `n` bytes before the connection drops.
        case partialThenNetwork(Int)
    }

    private struct Rule {
        var matches: (DriveRequest) -> Bool
        var failure: Failure
        var times: Int
    }

    private let lock = NSLock()
    private var files: [String: File] = [:]
    private var changeLog: [(seq: Int, fileId: String)] = []
    private var seq = 0
    private var nextID = 1000
    private var nextRevision = 1
    private var sessions: [String: Session] = [:]
    private var rules: [Rule] = []
    private var _requests: [DriveRequest] = []

    /// Every request that isn't a plain read fails with a network error (offline).
    var failWrites: Bool {
        get { lock.withLock { _failWrites } }
        set { lock.withLock { _failWrites = newValue } }
    }
    private var _failWrites = false
    /// Searches by `appProperties` find nothing: Drive's search index lagging behind.
    var searchLags: Bool {
        get { lock.withLock { _searchLags } }
        set { lock.withLock { _searchLags = newValue } }
    }
    private var _searchLags = false
    /// Runs before each request is handled (outside the lock), to race another device in.
    var beforeRequest: (@Sendable (DriveRequest) async -> Void)? {
        get { lock.withLock { _before } }
        set { lock.withLock { _before = newValue } }
    }
    private var _before: (@Sendable (DriveRequest) async -> Void)?
    /// Changes per page of the feed.
    var changePageSize = 1000
    /// On cellular: an original's bytes not allowed on it are refused, as iOS does.
    var onCellular: Bool {
        get { lock.withLock { _onCellular } }
        set { lock.withLock { _onCellular = newValue } }
    }
    private var _onCellular = false

    /// The owner's own files (`addOwnersFile`) are invisible to requests made with
    /// `FakeTokens` (Lightsmith's `drive.file` sign-in), as Drive keeps them from an app that
    /// didn't make them; `FullAccessTokens` sees everything.
    var ownFilesHidden: Bool {
        get { lock.withLock { _ownFilesHidden } }
        set { lock.withLock { _ownFilesHidden = newValue } }
    }
    private var _ownFilesHidden = false

    /// Copies made with `FullAccessTokens` hidden from `drive.file` requests too, as Drive would
    /// if a copy didn't count as the app's own.
    var copiesHidden: Bool {
        get { lock.withLock { _copiesHidden } }
        set { lock.withLock { _copiesHidden = newValue } }
    }
    private var _copiesHidden = false

    /// The account's storage limit (`about.storageQuota.limit`); usage counts every file, the
    /// trash's too, as Drive does.
    var storageLimit: Int64 {
        get { lock.withLock { _storageLimit } }
        set { lock.withLock { _storageLimit = newValue } }
    }
    private var _storageLimit: Int64 = 1_000_000_000

    /// A thumbnail Drive has made of each file, by ID (served at `thumbnailLink`).
    private var thumbnails: [String: Data] = [:]

    var requests: [DriveRequest] { lock.withLock { _requests } }
    func resetRequests() { lock.withLock { _requests = [] } }

    /// Fails the next `times` requests matching `matches`.
    func fail(_ failure: Failure, times: Int = 1, when matches: @escaping (DriveRequest) -> Bool) {
        lock.withLock { rules.append(Rule(matches: matches, failure: failure, times: times)) }
    }

    func clearFailures() { lock.withLock { rules = [] } }

    var pendingFailures: Int { lock.withLock { rules.reduce(0) { $0 + $1.times } } }

    // MARK: The owner's own files

    /// A folder the owner made in My Drive (or inside `parent`).
    @discardableResult
    func addOwnersFolder(_ name: String, in parent: String = "root") -> String {
        lock.withLock {
            let file = File(id: newID(), name: name, mimeType: DriveClient.folderType, parents: [parent], appProperties: [:],
                            ownersOwn: true)
            files[file.id] = file
            logChange(file.id)
            return file.id
        }
    }

    /// A file the owner put in Drive, with a thumbnail Drive made of it if `thumbnail`.
    @discardableResult
    func addOwnersFile(_ name: String, in parent: String, content: Data, thumbnail: Data? = nil) -> String {
        lock.withLock {
            let file = File(id: newID(), name: name, mimeType: "application/octet-stream", parents: [parent], appProperties: [:],
                            content: content, revision: takeRevision(), ownersOwn: true)
            files[file.id] = file
            thumbnails[file.id] = thumbnail
            logChange(file.id)
            return file.id
        }
    }

    // MARK: Looking inside

    func folder(named name: String) -> File? {
        lock.withLock { files.values.first { $0.isFolder && $0.name == name && !$0.trashed } }
    }

    /// Live folders called `name`, anywhere.
    func folderCount(named name: String) -> Int {
        lock.withLock { files.values.filter { $0.isFolder && $0.name == name && !$0.trashed }.count }
    }

    func liveFiles(in folderName: String) -> [File] {
        lock.withLock {
            guard let folder = files.values.first(where: { $0.isFolder && $0.name == folderName && !$0.trashed }) else { return [] }
            return files.values.filter { $0.parents.contains(folder.id) && !$0.trashed }.sorted { $0.id < $1.id }
        }
    }

    var recordCount: Int { liveFiles(in: DriveStore.recordsName).count }

    func file(_ id: String) -> File? { lock.withLock { files[id] } }

    /// Downloads (`alt=media`) of files in `folderName` among the requests so far.
    func downloads(in folderName: String) -> Int {
        let ids = Set(liveFiles(in: folderName).map(\.id))
        return requests.filter { $0.query("alt") == "media" && ids.contains($0.url.lastPathComponent) }.count
    }

    /// Changes a file's content as another app or device would.
    func setContent(_ id: String, _ data: Data) {
        lock.withLock {
            files[id]?.content = data
            files[id]?.revision = takeRevision()
            logChange(id)
        }
    }

    /// Puts a file in `parent` with `appProperties` (as the first trial's move did).
    func place(_ id: String, in parent: String, appProperties: [String: String]) {
        lock.withLock {
            files[id]?.parents = [parent]
            files[id]?.appProperties = appProperties
            logChange(id)
        }
    }

    func trash(_ id: String) {
        lock.withLock {
            files[id]?.trashed = true
            logChange(id)
        }
    }

    func expireSessions() { lock.withLock { for id in sessions.keys { sessions[id]?.expired = true } } }

    func sessionBytes() -> [Int64] { lock.withLock { sessions.values.map { Int64($0.received.count) } } }

    // MARK: Transport

    func send(_ request: DriveRequest) async throws -> DriveResponse {
        if let hook = beforeRequest { await hook(request) }
        if onCellular, request.bulkOnCellular == false { throw DriveError.waitingForWiFi }
        return try lock.withLock { try handle(request) }
    }

    private func takeRevision() -> Int {
        nextRevision += 1
        return nextRevision
    }

    private func logChange(_ id: String) {
        seq += 1
        changeLog.append((seq, id))
    }

    private func newID() -> String {
        nextID += 1
        return "f\(nextID)"
    }

    private func json(_ file: File) -> [String: Any] {
        var out: [String: Any] = ["id": file.id, "name": file.name, "mimeType": file.mimeType, "parents": file.parents,
                                  "trashed": file.trashed]
        if !file.appProperties.isEmpty { out["appProperties"] = file.appProperties }
        if !file.isFolder {
            out["headRevisionId"] = "r\(file.revision)"
            out["size"] = "\(file.content.count)"
            out["md5Checksum"] = Insecure.MD5.hash(data: file.content).map { String(format: "%02x", $0) }.joined()
        }
        return out
    }

    private func reply(_ status: Int, _ object: [String: Any] = [:], headers: [String: String] = [:]) -> DriveResponse {
        DriveResponse(status: status, headers: headers, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    private func error(_ status: Int, reason: String) -> DriveResponse {
        reply(status, ["error": ["code": status, "message": reason, "errors": [["reason": reason]]]])
    }

    private func handle(_ r: DriveRequest) throws -> DriveResponse {
        _requests.append(r)
        if r.url.host == "thumbnails.test" {
            // "/f1001=s1920": the file's ID, then the size asked for.
            let id = r.url.lastPathComponent.split(separator: "=").first.map(String.init) ?? ""
            guard let data = thumbnails[id] else { return error(404, reason: "notFound") }
            return DriveResponse(status: 200, body: data)
        }
        if _ownFilesHidden, r.header("Authorization") == "Bearer test-token", r.url.path.hasPrefix("/drive/v3/files/"),
           files[r.url.lastPathComponent]?.ownersOwn == true {
            return error(404, reason: "notFound")
        }
        if _copiesHidden, r.header("Authorization") == "Bearer test-token", r.url.path.hasPrefix("/drive/v3/files/"),
           files[r.url.lastPathComponent]?.copied == true {
            return error(404, reason: "notFound")
        }
        if let i = rules.firstIndex(where: { $0.matches(r) }) {
            let failure = rules[i].failure
            rules[i].times -= 1
            if rules[i].times <= 0 { rules.remove(at: i) }
            switch failure {
            case .network: throw URLError(.networkConnectionLost)
            case .status(let status, let reason): return error(status, reason: reason)
            case .partialThenNetwork(let n):
                _ = putSession(r, limit: n)
                throw URLError(.networkConnectionLost)
            }
        }
        if _failWrites && r.method != "GET" { throw URLError(.notConnectedToInternet) }

        let path = r.url.path
        if path.hasPrefix("/upload/session/") { return putSession(r, limit: nil) }
        if path == "/upload/drive/v3/files", r.method == "POST" {
            return r.query("uploadType") == "resumable" ? startSession(r) : createMultipart(r)
        }
        if path.hasPrefix("/upload/drive/v3/files/"), r.method == "PATCH" {
            let id = r.url.lastPathComponent
            guard files[id] != nil else { return error(404, reason: "notFound") }
            var content = r.body ?? Data()
            if r.query("uploadType") == "multipart" {
                guard let parts = multipartParts(r) else { return error(400, reason: "badRequest") }
                for (k, v) in parts.meta["appProperties"] as? [String: Any] ?? [:] { files[id]!.appProperties[k] = v as? String }
                content = parts.content
            }
            files[id]!.content = content
            files[id]!.revision = takeRevision()
            logChange(id)
            return reply(200, json(files[id]!))
        }
        if path == "/drive/v3/files" {
            if r.method == "POST" { return createMetadata(r) }
            return list(r)
        }
        if path.hasPrefix("/drive/v3/files/"), path.hasSuffix("/copy"), r.method == "POST" {
            let id = r.url.deletingLastPathComponent().lastPathComponent
            guard let source = files[id] else { return error(404, reason: "notFound") }
            let meta = (try? JSONSerialization.jsonObject(with: r.body ?? Data())) as? [String: Any] ?? [:]
            let copy = File(id: newID(), name: meta["name"] as? String ?? source.name, mimeType: source.mimeType,
                            parents: meta["parents"] as? [String] ?? source.parents,
                            appProperties: meta["appProperties"] as? [String: String] ?? [:],
                            content: source.content, revision: takeRevision(), copied: true)
            files[copy.id] = copy
            logChange(copy.id)
            return reply(200, json(copy))
        }
        if path.hasPrefix("/drive/v3/files/") {
            let id = r.url.lastPathComponent
            guard let file = files[id] else { return error(404, reason: "notFound") }
            if r.method == "PATCH" {
                let changes = (try? JSONSerialization.jsonObject(with: r.body ?? Data())) as? [String: Any] ?? [:]
                if let trashed = changes["trashed"] as? Bool { files[id]!.trashed = trashed }
                if let name = changes["name"] as? String { files[id]!.name = name }
                // As Drive: given properties are merged in (a null value removes one).
                if let properties = changes["appProperties"] as? [String: Any] {
                    for (k, v) in properties { files[id]!.appProperties[k] = v as? String }
                }
                logChange(id)
                return reply(200, json(files[id]!))
            }
            if r.query("alt") == "media" {
                if let range = r.header("Range"), range.hasPrefix("bytes=") {
                    let parts = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                    let end = min(parts[1] + 1, file.content.count)
                    return DriveResponse(status: 206, body: file.content.subdata(in: parts[0]..<end))
                }
                return DriveResponse(status: 200, body: file.content)
            }
            if r.query("fields") == "thumbnailLink" {
                return reply(200, thumbnails[id] == nil ? [:] : ["thumbnailLink": "https://thumbnails.test/\(id)=s220"])
            }
            return reply(200, json(file))
        }
        if path == "/drive/v3/changes/startPageToken" { return reply(200, ["startPageToken": "\(seq + 1)"]) }
        if path == "/drive/v3/changes" {
            let from = Int(r.query("pageToken") ?? "1") ?? 1
            let entries = changeLog.filter { $0.seq >= from }
            let page = entries.prefix(changePageSize)
            let changes: [[String: Any]] = page.map { entry in
                guard let file = files[entry.fileId] else { return ["fileId": entry.fileId, "removed": true] }
                return ["fileId": entry.fileId, "removed": false, "file": json(file)]
            }
            if entries.count > page.count, let last = page.last {
                return reply(200, ["changes": changes, "nextPageToken": "\(last.seq + 1)"])
            }
            return reply(200, ["changes": changes, "newStartPageToken": "\(seq + 1)"])
        }
        if path == "/drive/v3/about" {
            return reply(200, ["storageQuota": ["usage": "\(files.values.reduce(0) { $0 + $1.content.count })", "limit": "\(_storageLimit)"]])
        }
        return error(400, reason: "badRequest")
    }

    private func createMetadata(_ r: DriveRequest) -> DriveResponse {
        let meta = (try? JSONSerialization.jsonObject(with: r.body ?? Data())) as? [String: Any] ?? [:]
        let file = File(id: newID(), name: meta["name"] as? String ?? "", mimeType: meta["mimeType"] as? String ?? "application/octet-stream",
                        parents: meta["parents"] as? [String] ?? ["root"], appProperties: meta["appProperties"] as? [String: String] ?? [:],
                        revision: takeRevision())
        files[file.id] = file
        logChange(file.id)
        return reply(200, json(file))
    }

    private func createMultipart(_ r: DriveRequest) -> DriveResponse {
        guard let (meta, content) = multipartParts(r) else { return error(400, reason: "badRequest") }
        let file = File(id: newID(), name: meta["name"] as? String ?? "", mimeType: meta["mimeType"] as? String ?? "application/octet-stream",
                        parents: meta["parents"] as? [String] ?? ["root"], appProperties: meta["appProperties"] as? [String: String] ?? [:],
                        content: content, revision: takeRevision())
        files[file.id] = file
        logChange(file.id)
        return reply(200, json(file))
    }

    /// A multipart body's metadata and content.
    private func multipartParts(_ r: DriveRequest) -> (meta: [String: Any], content: Data)? {
        guard let type = r.header("Content-Type"), let b = type.components(separatedBy: "boundary=").last, let body = r.body else {
            return nil
        }
        let delimiter = Data("--\(b)".utf8)
        let separator = Data("\r\n\r\n".utf8)
        var parts: [Data] = []
        var rest = body[...]
        while let range = rest.range(of: delimiter) {
            let part = rest[rest.startIndex..<range.lowerBound]
            if !part.isEmpty { parts.append(Data(part)) }
            rest = rest[range.upperBound...]
        }
        let contents: [Data] = parts.compactMap { part in
            guard let headerEnd = part.range(of: separator) else { return nil }
            var content = Data(part[headerEnd.upperBound...])
            if content.suffix(2) == Data("\r\n".utf8) { content.removeLast(2) }
            return content
        }
        guard contents.count == 2, let meta = (try? JSONSerialization.jsonObject(with: contents[0])) as? [String: Any] else {
            return nil
        }
        return (meta, contents[1])
    }

    private func startSession(_ r: DriveRequest) -> DriveResponse {
        let meta = (try? JSONSerialization.jsonObject(with: r.body ?? Data())) as? [String: Any] ?? [:]
        let size = Int64(r.header("X-Upload-Content-Length") ?? "0") ?? 0
        let id = "s\(newID())"
        sessions[id] = Session(name: meta["name"] as? String ?? "", parents: meta["parents"] as? [String] ?? ["root"],
                               appProperties: meta["appProperties"] as? [String: String] ?? [:], size: size)
        return DriveResponse(status: 200, headers: ["Location": "https://fake.drive/upload/session/\(id)"])
    }

    private func sessionStatus(_ session: Session) -> DriveResponse {
        if let id = session.fileId, let file = files[id] { return reply(200, json(file)) }
        let headers = session.received.isEmpty ? [:] : ["Range": "bytes=0-\(session.received.count - 1)"]
        return DriveResponse(status: 308, headers: headers)
    }

    /// A PUT to a session: a status query (`bytes */size`) or a chunk, of which only `limit`
    /// bytes arrive when set.
    private func putSession(_ r: DriveRequest, limit: Int?) -> DriveResponse {
        let id = r.url.lastPathComponent
        guard var session = sessions[id], !session.expired else { return error(404, reason: "notFound") }
        let range = r.header("Content-Range") ?? ""
        if range.hasPrefix("bytes */") { return sessionStatus(session) }
        guard session.fileId == nil else { return sessionStatus(session) }
        let spec = range.dropFirst("bytes ".count).split(separator: "/")[0].split(separator: "-").compactMap { Int64($0) }
        var body = r.body ?? Data()
        let start = spec.first ?? 0
        let have = Int64(session.received.count)
        guard start <= have else { return sessionStatus(session) }
        body = body.dropFirst(Int(have - start))
        if let limit { body = body.prefix(limit) }
        session.received.append(body)
        if Int64(session.received.count) >= session.size, limit == nil {
            let file = File(id: newID(), name: session.name, mimeType: "application/octet-stream", parents: session.parents,
                            appProperties: session.appProperties, content: session.received, revision: takeRevision())
            files[file.id] = file
            logChange(file.id)
            session.fileId = file.id
        }
        sessions[id] = session
        return sessionStatus(session)
    }

    // MARK: Searching

    private func list(_ r: DriveRequest) -> DriveResponse {
        let q = r.query("q") ?? ""
        let clauses = Self.parse(q)
        if _searchLags, clauses.contains(where: { if case .property = $0 { return true }; return false }) {
            return reply(200, ["files": []])
        }
        let found = files.values.filter { file in clauses.allSatisfy { $0.matches(file) } }.sorted { $0.id < $1.id }
        return reply(200, ["files": found.map(json)])
    }

    enum Clause {
        case parent(String), name(String), mimeType(String), notTrashed, property(String, String)

        func matches(_ f: File) -> Bool {
            switch self {
            case .parent(let id): return f.parents.contains(id)
            case .name(let n): return f.name == n
            case .mimeType(let m): return f.mimeType == m
            case .notTrashed: return !f.trashed
            case .property(let k, let v): return f.appProperties[k] == v
            }
        }
    }

    /// The query grammar `DriveQuery` writes.
    static func parse(_ q: String) -> [Clause] {
        var s = Substring(q)
        var out: [Clause] = []
        func skipSpaces() { while s.first == " " { s.removeFirst() } }
        func eat(_ text: String) -> Bool {
            skipSpaces()
            guard s.hasPrefix(text) else { return false }
            s.removeFirst(text.count)
            return true
        }
        func quoted() -> String {
            skipSpaces()
            precondition(s.first == "'", "expected a quoted string in \(q)")
            s.removeFirst()
            var text = ""
            while let c = s.first {
                s.removeFirst()
                if c == "\\" { text.append(s.removeFirst()); continue }
                if c == "'" { break }
                text.append(c)
            }
            return text
        }
        while true {
            skipSpaces()
            if s.isEmpty { break }
            if s.first == "'" {
                let id = quoted()
                precondition(eat("in parents"))
                out.append(.parent(id))
            } else if eat("name =") {
                out.append(.name(quoted()))
            } else if eat("mimeType =") {
                out.append(.mimeType(quoted()))
            } else if eat("trashed = false") {
                out.append(.notTrashed)
            } else if eat("appProperties has { key=") {
                let k = quoted()
                precondition(eat("and value="))
                let v = quoted()
                precondition(eat("}"))
                out.append(.property(k, v))
            } else {
                preconditionFailure("can't parse \(s) in \(q)")
            }
            _ = eat("and")
        }
        return out
    }
}

/// A fixed access token: Lightsmith's own `drive.file` sign-in.
struct FakeTokens: DriveTokenProvider {
    func accessToken() async throws -> String { "test-token" }
    func tokenRejected() async {}
}

/// A fixed access token for the full-access sign-in (`DriveAdoption.mover`).
struct FullAccessTokens: DriveTokenProvider {
    func accessToken() async throws -> String { "full-token" }
    func tokenRejected() async {}
}
