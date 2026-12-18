import Foundation
import Network
import os

/// One HTTP/1.1 request, as much as the MCP server needs: method, path, headers (names in
/// lower case) and a body of `Content-Length` bytes. No chunked bodies (MCP clients send
/// lengths).
public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    /// The path without its query.
    public var path: String
    public var headers: [String: String]
    public var body: Data

    public init(method: String, path: String, headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }

    public enum Parse: Equatable {
        case incomplete
        case complete(HTTPRequest)
        case invalid(status: Int)
    }

    static let maxHeaderBytes = 16 << 10
    static let maxBodyBytes = 1 << 20

    /// The request in `data`, once it has all arrived.
    public static func parse(_ data: Data) -> Parse {
        let separator = Data("\r\n\r\n".utf8)
        guard let end = data.range(of: separator) else {
            return data.count > maxHeaderBytes ? .invalid(status: 431) : .incomplete
        }
        guard end.lowerBound <= maxHeaderBytes,
              let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else { return .invalid(status: 400) }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard start.count == 3, start[2].hasPrefix("HTTP/1.") else { return .invalid(status: 400) }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(status: 400) }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { return .invalid(status: 501) }
        var length = 0
        if let declared = headers["content-length"] {
            guard let n = Int(declared), n >= 0 else { return .invalid(status: 400) }
            length = n
        }
        guard length <= maxBodyBytes else { return .invalid(status: 413) }
        let bodyStart = end.upperBound
        guard data.distance(from: bodyStart, to: data.endIndex) >= length else { return .incomplete }
        let body = Data(data[bodyStart..<data.index(bodyStart, offsetBy: length)])
        let target = String(start[1])
        let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target
        return .complete(HTTPRequest(method: String(start[0]), path: path, headers: headers, body: body))
    }
}

public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func text(_ status: Int, _ text: String, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(status: status, headers: headers.merging(["Content-Type": "text/plain; charset=utf-8"]) { a, _ in a },
                     body: Data(text.utf8))
    }

    static let reasons = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
                          404: "Not Found", 405: "Method Not Allowed", 413: "Content Too Large",
                          415: "Unsupported Media Type", 431: "Request Header Fields Too Large", 501: "Not Implemented"]

    /// The bytes on the wire. Each connection carries one request (`Connection: close`).
    public func serialized() -> Data { head + body }

    /// The status line and headers, ending with the blank line before the body.
    var head: Data {
        var head = "HTTP/1.1 \(status) \(Self.reasons[status] ?? "Status")\r\n"
        var all = headers
        all["Content-Length"] = String(body.count)
        all["Connection"] = "close"
        for (name, value) in all.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        return Data(head.utf8)
    }
}

/// MCP's Streamable HTTP transport, the parts a local server needs: one endpoint (`/mcp`) taking
/// JSON-RPC messages by POST and answering each with JSON (never a stream). Every request needs
/// the bearer token; a browser page's request (an `Origin` other than this machine's) is
/// refused, so a website can't reach the server through DNS rebinding.
public struct MCPHTTPGateway: Sendable {
    public static let path = "/mcp"

    public let server: MCPServer
    public let token: String

    public init(server: MCPServer, token: String) {
        self.server = server
        self.token = token
    }

    public func respond(to request: HTTPRequest) async -> HTTPResponse {
        guard request.path == Self.path else { return .text(404, "Not found: the MCP endpoint is \(Self.path)") }
        if let origin = request.headers["origin"], !Self.isLocal(origin: origin) {
            return .text(403, "Forbidden origin")
        }
        guard Self.matches(request.headers["authorization"], token: token) else {
            return .text(401, "A bearer token is needed: copy the connection command from Lightsmith's Settings › Claude",
                         headers: ["WWW-Authenticate": "Bearer"])
        }
        switch request.method {
        case "POST":
            guard let reply = await server.handle(request.body) else { return HTTPResponse(status: 202) }
            return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: reply)
        default:
            // GET and DELETE too: no server-sent stream and no sessions to end.
            return .text(405, "Method not allowed", headers: ["Allow": "POST"])
        }
    }

    static func isLocal(origin: String) -> Bool {
        guard let host = URLComponents(string: origin)?.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    /// `Bearer <token>`, compared in time that doesn't depend on where it first differs.
    static func matches(_ header: String?, token: String) -> Bool {
        guard !token.isEmpty, let header, header.lowercased().hasPrefix("bearer ") else { return false }
        let given = Array(header.dropFirst(7).trimmingCharacters(in: .whitespaces).utf8), wanted = Array(token.utf8)
        guard given.count == wanted.count else { return false }
        return zip(given, wanted).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// A new random token: 32 bytes, hex.
    public static func makeToken() -> String {
        var rng = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &rng)) }.joined()
    }
}

/// Serves an `MCPHTTPGateway` on this Mac's loopback address only (127.0.0.1), one request per
/// connection. Nothing off the machine can connect.
public final class MCPHTTPListener: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case starting, ready(port: UInt16), failed(String), stopped
    }

    private static let log = Logger(subsystem: "Lightsmith", category: "mcp")
    private let gateway: MCPHTTPGateway
    private let queue = DispatchQueue(label: "Lightsmith.mcp")
    private var listener: NWListener?
    private let onState: @Sendable (State) -> Void

    public init(gateway: MCPHTTPGateway, onState: @escaping @Sendable (State) -> Void) {
        self.gateway = gateway
        self.onState = onState
    }

    public func start(port: UInt16) {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { onState(.failed("Port \(port) isn't valid")); return }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        let listener: NWListener
        do { listener = try NWListener(using: parameters) } catch {
            onState(.failed("Couldn't listen on port \(port): \(error.localizedDescription)"))
            return
        }
        self.listener = listener
        onState(.starting)
        listener.stateUpdateHandler = { [weak self, onState] state in
            switch state {
            case .ready:
                onState(.ready(port: port))
                Self.log.notice("MCP: listening on 127.0.0.1:\(port)")
            case .failed(let error):
                onState(.failed("Port \(port): \(error.localizedDescription)"))
                self?.listener?.cancel()
            case .cancelled:
                onState(.stopped)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch HTTPRequest.parse(buffer) {
            case .incomplete:
                if isComplete || error != nil { connection.cancel() } else { self.receive(on: connection, buffer: buffer) }
            case .invalid(let status):
                self.send(.text(status, "Bad request"), on: connection)
            case .complete(let request):
                let gateway = self.gateway
                Task {
                    let response = await gateway.respond(to: request)
                    self.send(response, on: connection)
                }
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        // One send: sent as head then body (the head not complete, the body as the final message),
        // the body never went out and every reply hung after its headers (Dec 18).
        connection.send(content: response.serialized(), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}
