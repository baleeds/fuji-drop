import Foundation

/// Where the relay sends Claude's messages: Lightsmith's MCP endpoint on this Mac and its token.
/// From the command line (`--port`, `--url`, `--token`) or, as Claude Desktop's config gives
/// them, the environment (`LIGHTSMITH_MCP_PORT`, `LIGHTSMITH_MCP_TOKEN`). The token is best in
/// the environment: other users on the Mac can see a process's arguments.
public struct RelayConfig: Equatable, Sendable {
    public static let defaultPort = 47811

    public var url: URL
    /// Empty when none was given: each request is then answered with how to set it up.
    public var token: String

    public init(url: URL, token: String) {
        self.url = url
        self.token = token
    }

    public enum Command: Equatable, Sendable {
        case relay(RelayConfig)
        case help
        case version
        /// A mistake on the command line, said on stderr before exiting.
        case invalid(String)
    }

    public static let usage = """
        lightsmith-mcp: connects Claude Desktop to Lightsmith's editor (MCP over stdio to Lightsmith's local server).

        Usage: lightsmith-mcp [--port N | --url URL] [--token TOKEN]

          --port N       Lightsmith's port on 127.0.0.1 (default \(defaultPort), or LIGHTSMITH_MCP_PORT)
          --url URL      The whole endpoint, in place of --port
          --token TOKEN  The token from Lightsmith's Settings > Claude (better: LIGHTSMITH_MCP_TOKEN)

        Turn the server on in Lightsmith's Settings > Claude, which also gives the token.
        """

    public static func parse(arguments: [String], environment: [String: String]) -> Command {
        var port = environment["LIGHTSMITH_MCP_PORT"].flatMap(Int.init) ?? defaultPort
        var url: URL?
        var token = environment["LIGHTSMITH_MCP_TOKEN"] ?? ""
        var rest = arguments[...]
        while let arg = rest.popFirst() {
            switch arg {
            case "-h", "--help": return .help
            case "--version": return .version
            case "--port":
                guard let v = rest.popFirst(), let p = Int(v), (1...65535).contains(p) else { return .invalid("--port needs a number from 1 to 65535") }
                port = p
            case "--url":
                guard let v = rest.popFirst(), let u = URL(string: v), u.scheme == "http" || u.scheme == "https" else {
                    return .invalid("--url needs an http URL")
                }
                url = u
            case "--token":
                guard let v = rest.popFirst() else { return .invalid("--token needs a value") }
                token = v
            default:
                return .invalid("Unknown argument \(arg)")
            }
        }
        let endpoint = url ?? URL(string: "http://127.0.0.1:\(port)/mcp")!
        return .relay(RelayConfig(url: endpoint, token: token.trimmingCharacters(in: .whitespaces)))
    }
}

/// What Lightsmith's server answered.
public struct RelayResponse: Sendable, Equatable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data = Data()) {
        self.status = status
        self.body = body
    }
}

/// Lightsmith couldn't be reached at all.
public struct RelayUnreachable: Error, Sendable {
    public let detail: String
    public init(_ detail: String) { self.detail = detail }
}

/// MCP's stdio transport on one side (one JSON-RPC message per line), Lightsmith's HTTP endpoint
/// on the other. Each line is POSTed as it is; the answer goes back as one line, or nothing for a
/// notification (202). When Lightsmith can't answer (not running, server off, an old token) a
/// request gets a JSON-RPC error saying what to do, so Claude can tell the owner, and the
/// relay keeps running: the next request may find Lightsmith open.
public struct Relay: Sendable {
    public typealias Send = @Sendable (_ body: Data) async throws -> RelayResponse

    public let config: RelayConfig
    let send: Send

    public init(config: RelayConfig, send: @escaping Send) {
        self.config = config
        self.send = send
    }

    /// The relay over HTTP to `config.url`. No proxy (it's this Mac), and long enough for a
    /// full-resolution render.
    public init(config: RelayConfig) {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.timeoutIntervalForRequest = 180
        c.httpShouldUsePipelining = false
        let session = URLSession(configuration: c)
        self.init(config: config) { body in
            var request = URLRequest(url: config.url)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
            do {
                let (data, response) = try await session.data(for: request)
                return RelayResponse(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
            } catch let e as URLError where [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost,
                                              .notConnectedToInternet, .timedOut].contains(e.code) {
                throw RelayUnreachable(e.localizedDescription)
            }
        }
    }

    static let serverError = -32000, parseError = -32700

    static let notRunning = "Lightsmith isn't answering. Open Lightsmith on this Mac and check that Settings > Claude is on."
    static let noToken = "lightsmith-mcp has no token. Set up Claude Desktop again from Lightsmith's Settings > Claude."
    static let wrongToken = "Lightsmith refused the token: it was made anew. Set up Claude Desktop again from Lightsmith's Settings > Claude."

    /// The line to write back for one line read, or nil (a notification, a blank line).
    public func reply(to line: Data) async -> Data? {
        let trimmed = line.trimmingWhitespace
        guard !trimmed.isEmpty else { return nil }
        guard let message = try? JSONSerialization.jsonObject(with: trimmed) as? [String: Any] else {
            return Self.error(id: NSNull(), code: Self.parseError, "Not a JSON-RPC message")
        }
        // Requests have an id; a notification or a client's response gets no reply, even on failure.
        let id = message["method"] != nil ? message["id"] : nil
        guard !config.token.isEmpty else { return id.map { Self.error(id: $0, code: Self.serverError, Self.noToken) } }
        let response: RelayResponse
        do {
            response = try await send(trimmed)
        } catch {
            return id.map { Self.error(id: $0, code: Self.serverError, Self.notRunning) }
        }
        switch response.status {
        case 200:
            return Self.oneLine(response.body)
        case 202:
            return nil
        case 401:
            return id.map { Self.error(id: $0, code: Self.serverError, Self.wrongToken) }
        default:
            let said = String(decoding: response.body.prefix(300), as: UTF8.self)
            return id.map { Self.error(id: $0, code: Self.serverError, "Lightsmith answered HTTP \(response.status): \(said)") }
        }
    }

    /// The body on a single line: stdio frames messages by newline, so one inside would split it.
    static func oneLine(_ body: Data) -> Data {
        let trimmed = body.trimmingWhitespace
        guard trimmed.contains(0x0A) || trimmed.contains(0x0D),
              let object = try? JSONSerialization.jsonObject(with: trimmed),
              let compact = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return trimmed }
        return compact
    }

    static func error(id: Any, code: Int, _ message: String) -> Data {
        let object: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}

/// Splits stdin's bytes into lines at each newline (only "\n", never the Unicode line
/// separators a JSON string may hold, which Foundation's `lines` would also split at).
public struct NewlineFramer: Sendable {
    private var buffer = Data()
    public init() {}

    /// The line `byte` ends, if it's a newline.
    public mutating func append(_ byte: UInt8) -> Data? {
        guard byte == 0x0A else { buffer.append(byte); return nil }
        defer { buffer = Data() }
        return buffer
    }

    /// What's left when the input ends without a final newline.
    public mutating func finish() -> Data? {
        defer { buffer = Data() }
        return buffer.isEmpty ? nil : buffer
    }
}

extension Data {
    var trimmingWhitespace: Data {
        let ws: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        guard let start = firstIndex(where: { !ws.contains($0) }), let end = lastIndex(where: { !ws.contains($0) }) else { return Data() }
        return Data(self[start...end])
    }
}
