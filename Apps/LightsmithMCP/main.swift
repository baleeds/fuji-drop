import Foundation
import MCPRelay

// lightsmith-mcp: bundled in Lightsmith.app/Contents/Helpers. Claude Desktop starts it and speaks
// MCP over its stdin and stdout; it passes each message to Lightsmith's server on this Mac
// (docs/CLAUDE-MCP-PLAN.md). Nothing to install: Claude Desktop's config names this file.
// stdout carries only MCP messages; anything for a person goes to stderr, which Claude Desktop logs.

let version = "1.0"

func say(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Writes one message per line, whole, however many replies finish at once.
actor Output {
    func write(_ line: Data) {
        FileHandle.standardOutput.write(line + Data([0x0A]))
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
    say("lightsmith-mcp \(version): relaying to \(config.url.absoluteString)\(config.token.isEmpty ? " (no token yet)" : "")")
    let relay = Relay(config: config)
    let output = Output()
    // Each message handled as it arrives, so a long render doesn't hold up a ping behind it.
    await withTaskGroup(of: Void.self) { group in
        var framer = NewlineFramer()
        do {
            for try await byte in FileHandle.standardInput.bytes {
                guard let line = framer.append(byte) else { continue }
                group.addTask { if let reply = await relay.reply(to: line) { await output.write(reply) } }
            }
        } catch {
            say("lightsmith-mcp: reading stdin failed: \(error)")
        }
        if let last = framer.finish() {
            group.addTask { if let reply = await relay.reply(to: last) { await output.write(reply) } }
        }
        // Input closed (Claude Desktop quit or turned it off): the replies under way finish first.
        await group.waitForAll()
    }
}
