import Foundation
import MCPRelay

// lightsmith-mcp: bundled in Lightsmith.app/Contents/Helpers. Claude Desktop starts it and speaks
// MCP over its stdin and stdout; it passes each message to Lightsmith's server on this Mac
// (docs/CLAUDE-MCP-PLAN.md). Nothing to install: Claude Desktop's config names this file, and
// the port and token come from Lightsmith through their app group. Sandboxed: it can only reach
// the network as a client and read the group's shared settings.
// stdout carries only MCP messages; anything for a person goes to stderr, which Claude Desktop logs.

let version = "1.0"

func say(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Writes one message per line, whole, however many replies finish at once.
actor Output {
    func write(_ line: Data) {
        // Two writes, not one joined copy of a large picture; the actor keeps them together.
        FileHandle.standardOutput.write(line)
        FileHandle.standardOutput.write(Data([0x0A]))
    }
}

switch RelayConfig.parse(arguments: Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment) {
case .help:
    print(RelayConfig.usage)
case .version:
    print("lightsmith-mcp \(version)")
case .invalid(let problem):
    say("lightsmith-mcp: \(problem)\n\n\(RelayConfig.usage)")
    exit(64)
case .relay(let config):
    let groupNote = SharedSettings.groupID.map { "app group \($0)" } ?? "no app group"
    let shared = SharedSettings.current
    let (url, token) = config.resolved(with: shared)
    say("lightsmith-mcp \(version): relaying to \(url.absoluteString) (\(groupNote)\(token == nil ? ", no token yet" : ""))")
    let relay = Relay(config: config)
    let output = Output()
    // Each message handled as it arrives, so a long render doesn't hold up a ping behind it.
    await withTaskGroup(of: Void.self) { group in
        func handle(_ line: Data) {
            group.addTask { if let reply = await relay.reply(to: line) { await output.write(reply) } }
        }
        var framer = NewlineFramer()
        do {
            for try await byte in FileHandle.standardInput.bytes {
                if let line = framer.append(byte) { handle(line) }
            }
        } catch {
            say("lightsmith-mcp: reading stdin failed: \(error)")
        }
        if let last = framer.finish() { handle(last) }
        // Input closed (Claude Desktop quit or turned it off): the replies under way finish first.
        await group.waitForAll()
    }
}
