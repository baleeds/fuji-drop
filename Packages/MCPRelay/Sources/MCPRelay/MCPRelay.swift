import Foundation

/// Where the relay sends Claude's messages, as given on the command line (`--port`, `--url`,
/// `--token`) or in the environment (`LIGHTSMITH_MCP_PORT`, `LIGHTSMITH_MCP_TOKEN`). Normally
/// neither: the helper reads Lightsmith's port and token from their app group
/// (`SharedSettings`) on each request. What's given here wins over that.
public struct RelayConfig: Equatable, Sendable {
    public static let defaultPort = 47811

    public var url: URL?
    public var token: String?

    public init(url: URL? = nil, token: String? = nil) {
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

        With no options it finds Lightsmith's port and token itself (Lightsmith shares them with it).
          --port N       Lightsmith's port on 127.0.0.1 (or LIGHTSMITH_MCP_PORT)
          --url URL      The whole endpoint, in place of --port
          --token TOKEN  A token from Lightsmith's Settings > Claude (or LIGHTSMITH_MCP_TOKEN)

        Turn the server on in Lightsmith's Settings > Claude.
        """

    public static func parse(arguments: [String], environment: [String: String]) -> Command {
        var url = environment["LIGHTSMITH_MCP_PORT"].flatMap(Int.init).flatMap(endpoint(port:))
        var token = environment["LIGHTSMITH_MCP_TOKEN"]
        var rest = arguments[...]
        while let arg = rest.popFirst() {
            switch arg {
            case "-h", "--help": return .help
            case "--version": return .version
            case "--port":
                guard let v = rest.popFirst(), let p = Int(v), let u = endpoint(port: p) else {
                    return .invalid("--port needs a number from 1 to 65535")
                }
                url = u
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
        let t = token?.trimmingCharacters(in: .whitespaces)
        return .relay(RelayConfig(url: url, token: t?.isEmpty == false ? t : nil))
    }

    static func endpoint(port: Int) -> URL? {
        (1...65535).contains(port) ? URL(string: "http://127.0.0.1:\(port)/mcp") : nil
    }

    /// Where to send and with what token now: what was given, else what Lightsmith shares.
    public func resolved(with shared: SharedSettings.Values?) -> (url: URL, token: String?) {
        (url ?? Self.endpoint(port: shared?.port ?? Self.defaultPort)!, token ?? shared?.token)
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
    public typealias Send = @Sendable (_ body: Data, _ url: URL, _ token: String) async throws -> RelayResponse

    public let config: RelayConfig
    /// What Lightsmith shares now (`SharedSettings`), read on each request; nil without a group.
    let shared: @Sendable () -> SharedSettings.Values?
    let send: Send

    public init(config: RelayConfig, shared: @escaping @Sendable () -> SharedSettings.Values? = { nil },
                send: @escaping Send) {
        self.config = config
        self.shared = shared
        self.send = send
    }

    /// The relay over HTTP, reading what Lightsmith shares through the app group. No proxy (it's
    /// this Mac), and long enough for a full-resolution render.
    public init(config: RelayConfig) {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.timeoutIntervalForRequest = 180
        let session = URLSession(configuration: c)
        let groupID = SharedSettings.groupID
        self.init(config: config, shared: {
            // A fresh read each time: a token made anew in Lightsmith works at once.
            groupID.flatMap(UserDefaults.init(suiteName:)).map(SharedSettings.read(from:))
        }) { body, url, token in
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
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
    static let turnedOff = "Claude is turned off in Lightsmith. Turn it on in Lightsmith's Settings > Claude."
    static let noToken = "Lightsmith hasn't shared its token yet. Open Lightsmith and turn on Settings > Claude."
    static let wrongToken = "Lightsmith refused the token. Open Lightsmith's Settings > Claude and set up Claude Desktop again."

    /// The line to write back for one line read, or nil (a notification, a blank line).
    public func reply(to line: Data) async -> Data? {
        let trimmed = line.trimmingWhitespace
        guard !trimmed.isEmpty else { return nil }
        guard let message = try? JSONSerialization.jsonObject(with: trimmed) as? [String: Any] else {
            return Self.error(id: NSNull(), code: Self.parseError, "Not a JSON-RPC message")
        }
        // Requests have an id; a notification or a client's response gets no reply, even on failure.
        let id = message["method"] != nil ? message["id"] : nil
        let current = self.shared()
        let (url, token) = config.resolved(with: current)
        guard let token else { return id.map { Self.error(id: $0, code: Self.serverError, Self.noToken) } }
        let response: RelayResponse
        do {
            response = try await send(trimmed, url, token)
        } catch {
            // Turned off says so; otherwise Lightsmith isn't open (or crashed).
            let why = current?.enabled == false && config.token == nil ? Self.turnedOff : Self.notRunning
            return id.map { Self.error(id: $0, code: Self.serverError, why) }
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
