import Foundation

/// One tool Claude can call (`MCPServer`): its name, what it does, the JSON Schema of its
/// arguments, and the work. `readOnly` tools change nothing, which clients may use to run them
/// without asking each time (MCP's `readOnlyHint`).
public struct MCPTool: Sendable {
    public let name: String
    public let title: String
    public let description: String
    public let inputSchema: JSONValue
    public let readOnly: Bool
    public let call: @Sendable (JSONValue) async throws -> MCPToolResult

    public init(name: String, title: String, description: String, inputSchema: JSONValue = ["type": "object", "properties": [:]],
                readOnly: Bool, call: @escaping @Sendable (JSONValue) async throws -> MCPToolResult) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.readOnly = readOnly
        self.call = call
    }

    var listing: JSONValue {
        ["name": .string(name), "title": .string(title), "description": .string(description), "inputSchema": inputSchema,
         "annotations": ["title": .string(title), "readOnlyHint": .bool(readOnly), "openWorldHint": false]]
    }
}

/// What a tool gives back: text and pictures, in order.
public struct MCPToolResult: Sendable {
    public enum Content: Sendable {
        case text(String)
        /// Encoded image bytes (JPEG or PNG), sent base64 as MCP's image content.
        case image(Data, mimeType: String)
    }

    public var content: [Content]
    public var isError: Bool

    public init(_ content: [Content], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    /// JSON as the tool's text, for results Claude reads as data.
    public static func json(_ value: JSONValue) -> MCPToolResult { MCPToolResult([.text(value.jsonString)]) }

    var encoded: JSONValue {
        let items: [JSONValue] = content.map {
            switch $0 {
            case .text(let s): return ["type": "text", "text": .string(s)]
            case .image(let d, let mime): return ["type": "image", "data": .string(d.base64EncodedString()), "mimeType": .string(mime)]
            }
        }
        return ["content": .array(items), "isError": .bool(isError)]
    }
}

/// A tool's failure Claude should read and act on (no photo open, a bad region): sent as the
/// tool's result with `isError`, not as a protocol error.
public struct MCPToolError: Error, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// The Model Context Protocol's server side, transport aside (`MCPHTTPGateway` carries it):
/// JSON-RPC 2.0 messages in, replies out. Handles `initialize`, `ping`, `tools/list` and
/// `tools/call`; notifications get no reply. No resources, prompts or sampling.
public struct MCPServer: Sendable {
    /// Versions of the protocol this speaks, newest first. A client asking for one of these gets
    /// it; any other gets the newest.
    public static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]

    public let name: String
    public let version: String
    /// Told to the client at `initialize`: how to use the tools together.
    public let instructions: String?
    public let tools: [MCPTool]

    public init(name: String, version: String, instructions: String? = nil, tools: [MCPTool]) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.tools = tools
    }

    enum ErrorCode {
        static let parse = -32700, invalidRequest = -32600, methodNotFound = -32601, invalidParams = -32602
    }

    /// The reply to one message's bytes, or nil for a notification or a client's response.
    public func handle(_ body: Data) async -> Data? {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: body) else {
            return Self.error(id: .null, code: ErrorCode.parse, "Parse error").encoded()
        }
        return await handle(message)?.encoded()
    }

    public func handle(_ message: JSONValue) async -> JSONValue? {
        guard case .object(let m) = message, m["jsonrpc"] == "2.0" else {
            return Self.error(id: .null, code: ErrorCode.invalidRequest, "Not a JSON-RPC 2.0 message")
        }
        // A notification (no id) or a response to something we never ask: nothing back.
        guard let id = m["id"], let method = m["method"]?.string else { return nil }
        let params = m["params"] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"]?.string
            let version = asked.flatMap { Self.protocolVersions.contains($0) ? $0 : nil } ?? Self.protocolVersions[0]
            var result: [String: JSONValue] = [
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": .string(name), "version": .string(self.version)],
            ]
            if let instructions { result["instructions"] = .string(instructions) }
            return Self.result(id: id, .object(result))
        case "ping":
            return Self.result(id: id, [:])
        case "tools/list":
            return Self.result(id: id, ["tools": .array(tools.map(\.listing))])
        case "tools/call":
            guard let name = params["name"]?.string else {
                return Self.error(id: id, code: ErrorCode.invalidParams, "tools/call needs a tool name")
            }
            guard let tool = tools.first(where: { $0.name == name }) else {
                return Self.error(id: id, code: ErrorCode.invalidParams, "Unknown tool: \(name)")
            }
            let arguments = params["arguments"] ?? [:]
            do {
                return Self.result(id: id, try await tool.call(arguments).encoded)
            } catch let e as MCPToolError {
                return Self.result(id: id, MCPToolResult([.text(e.message)], isError: true).encoded)
            } catch {
                return Self.result(id: id, MCPToolResult([.text("\(name) failed: \(error)")], isError: true).encoded)
            }
        default:
            return Self.error(id: id, code: ErrorCode.methodNotFound, "Method not found: \(method)")
        }
    }

    static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: JSONValue, code: Int, _ message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }
}
