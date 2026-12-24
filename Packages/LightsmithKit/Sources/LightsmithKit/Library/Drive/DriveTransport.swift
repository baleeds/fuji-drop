import Foundation

/// One HTTP request to Google (Drive or OAuth). Plain values, so a fake Drive in tests can read
/// it without a network.
public struct DriveRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    /// Set for an original's bytes (a chunk up or down), as opposed to records and previews:
    /// whether it may go on cellular. Such a request always waits out Low Data Mode.
    public var bulkOnCellular: Bool?

    public init(method: String = "GET", url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }

    /// Marks it as an original's bytes, allowed on cellular only if `cellular`.
    func bulk(cellular: Bool) -> DriveRequest {
        var r = self
        r.bulkOnCellular = cellular
        return r
    }

    /// A query parameter's value.
    public func query(_ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

extension URLRequest {
    /// An original's bytes: iOS refuses it at once (no data spent) on cellular unless
    /// `cellular`, and always in Low Data Mode.
    mutating func applyBulk(cellular: Bool) {
        allowsExpensiveNetworkAccess = cellular
        allowsConstrainedNetworkAccess = false
    }
}

public struct DriveResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
}

/// Moves requests to Google. Throws for network failures (`URLError`); any HTTP status comes
/// back as a response.
public protocol DriveTransport: Sendable {
    func send(_ request: DriveRequest) async throws -> DriveResponse
}

/// The real transport: an ordinary foreground `URLSession` (the spike measured it at about
/// 1.8× the background session for uploads).
public struct URLSessionDriveTransport: DriveTransport {
    public let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: DriveRequest) async throws -> DriveResponse {
        var req = URLRequest(url: request.url)
        req.httpMethod = request.method
        for (name, value) in request.headers { req.setValue(value, forHTTPHeaderField: name) }
        if let cellular = request.bulkOnCellular { req.applyBulk(cellular: cellular) }
        let (data, response): (Data, URLResponse)
        do {
            if let body = request.body {
                (data, response) = try await session.upload(for: req, from: body)
            } else {
                (data, response) = try await session.data(for: req)
            }
        } catch let error as URLError where request.bulkOnCellular != nil && error.networkUnavailableReason != nil {
            throw DriveError.waitingForWiFi
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String { headers[name] = "\(value)" }
        }
        return DriveResponse(status: http.statusCode, headers: headers, body: data)
    }
}

public enum DriveError: Error, Equatable, Sendable {
    /// No refresh token, or Google refused it (revoked, or expired in "testing" status).
    case signedOut
    /// Sign-in came back without a code, or with a different state.
    case signInFailed(String)
    /// A status Google returned, with the reason from its error body ("rateLimitExceeded").
    case http(status: Int, reason: String?, message: String)
    case notFound
    /// Google's reply wasn't what the API documents.
    case malformed(String)
    /// The staged file an upload reads from is gone.
    case sourceMissing
    /// The store is full (Drive's `storageQuotaExceeded`).
    case storageFull
    /// `writeSnapshot()` before this device has synced (no page token yet).
    case notSynced
    /// A photo's record file kept moving under a write (other devices writing it too).
    case busy
    /// An original's bytes not sent or fetched: on cellular with "Use Cellular Data" off, or
    /// in Low Data Mode.
    case waitingForWiFi
}

extension DriveError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .waitingForWiFi: return "Waiting for Wi-Fi"
        default: return nil
        }
    }
}

/// A file as Drive describes it (the fields `DriveClient.fileFields` asks for).
public struct DriveFile: Sendable, Equatable {
    public var id: String
    public var name: String
    public var mimeType: String?
    public var parents: [String]
    public var appProperties: [String: String]
    public var trashed: Bool
    public var headRevisionId: String?
    public var size: Int64?
    /// The content's MD5, as Drive keeps it (files with content only).
    public var md5Checksum: String?

    public init(id: String, name: String, mimeType: String? = nil, parents: [String] = [], appProperties: [String: String] = [:],
                trashed: Bool = false, headRevisionId: String? = nil, size: Int64? = nil, md5Checksum: String? = nil) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.parents = parents
        self.appProperties = appProperties
        self.trashed = trashed
        self.headRevisionId = headRevisionId
        self.size = size
        self.md5Checksum = md5Checksum
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String else { return nil }
        self.id = id
        name = json["name"] as? String ?? ""
        mimeType = json["mimeType"] as? String
        parents = json["parents"] as? [String] ?? []
        appProperties = json["appProperties"] as? [String: String] ?? [:]
        trashed = json["trashed"] as? Bool ?? false
        headRevisionId = json["headRevisionId"] as? String
        // Drive sends sizes as strings (int64 in JSON).
        if let text = json["size"] as? String { size = Int64(text) } else { size = (json["size"] as? NSNumber)?.int64Value }
        md5Checksum = json["md5Checksum"] as? String
    }

    public var isFolder: Bool { mimeType == DriveClient.folderType }
}

/// A Drive search (`q`), built from the few clauses the store uses.
public struct DriveQuery: Sendable, Equatable {
    public var clauses: [String]

    public init(_ clauses: [String] = []) { self.clauses = clauses }

    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    public func inParent(_ id: String) -> DriveQuery { DriveQuery(clauses + ["\(Self.quoted(id)) in parents"]) }
    public func named(_ name: String) -> DriveQuery { DriveQuery(clauses + ["name = \(Self.quoted(name))"]) }
    public func folders() -> DriveQuery { DriveQuery(clauses + ["mimeType = \(Self.quoted(DriveClient.folderType))"]) }
    public func property(_ key: String, _ value: String) -> DriveQuery {
        DriveQuery(clauses + ["appProperties has { key=\(Self.quoted(key)) and value=\(Self.quoted(value)) }"])
    }
    public func notTrashed() -> DriveQuery { DriveQuery(clauses + ["trashed = false"]) }

    public var text: String { clauses.joined(separator: " and ") }
}

/// One change from Drive's change feed.
public struct DriveChange: Sendable {
    public var fileId: String
    /// Gone for good (or no longer visible to the app). A trashed file comes as `file.trashed`.
    public var removed: Bool
    public var file: DriveFile?
}

public struct DriveChangePage: Sendable {
    public var changes: [DriveChange]
    public var nextPageToken: String?
    /// Set on the last page: where to start next time.
    public var newStartPageToken: String?
}

/// Where a resumable upload stands, as Google reports it.
public enum DriveUploadStatus: Sendable, Equatable {
    /// Google has the first `confirmed` bytes.
    case incomplete(confirmed: Int64)
    /// The whole file arrived and Drive made it.
    case complete(DriveFile)
    /// The session URI no longer works (they last about a week): start again.
    case expired
}
