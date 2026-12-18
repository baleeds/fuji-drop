import AppKit
import LightsmithKit
import SwiftUI

/// Lightsmith as an MCP server for Claude on this Mac (docs/CLAUDE-MCP-PLAN.md): off until the
/// owner turns it on in Settings › Claude, then on 127.0.0.1 only, behind a token. Claude Code
/// connects to it directly; Claude Desktop through `mcp-remote`, which carries stdio to HTTP.
@MainActor
final class ClaudeConnection: ObservableObject {
    static let enabledKey = "claude.mcp.enabled"
    static let portKey = "claude.mcp.port"
    static let tokenKey = "claude.mcp.token"
    static let defaultPort = 47811

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            restart()
        }
    }
    @Published private(set) var state = MCPHTTPListener.State.stopped
    @Published private(set) var port: Int
    /// Kept in the app's own container (sandboxed: no other app reads it). Anyone with it can
    /// read the photo open, so it can be made anew (`newToken`).
    @Published private(set) var token: String

    private let editor: MacEditorModel
    private var listener: MCPHTTPListener?
    /// Bumped on each restart: an earlier listener's late news (its own stop) is ignored.
    private var generation = 0

    init(editor: MacEditorModel) {
        self.editor = editor
        let defaults = UserDefaults.standard
        enabled = defaults.bool(forKey: Self.enabledKey)
        let saved = defaults.integer(forKey: Self.portKey)
        port = (1024...65535).contains(saved) ? saved : Self.defaultPort
        if let t = defaults.string(forKey: Self.tokenKey), !t.isEmpty {
            token = t
        } else {
            token = MCPHTTPGateway.makeToken()
            defaults.set(token, forKey: Self.tokenKey)
        }
        restart()
    }

    var url: String { "http://127.0.0.1:\(port)\(MCPHTTPGateway.path)" }

    /// For Terminal: adds Lightsmith to Claude Code for every project (`--scope user`).
    var claudeCodeCommand: String {
        "claude mcp add --transport http --scope user lightsmith \(url) --header \"Authorization: Bearer \(token)\""
    }

    /// For Claude Desktop's `claude_desktop_config.json`, under `mcpServers`.
    var claudeDesktopConfig: String {
        """
        "lightsmith": {
          "command": "npx",
          "args": ["-y", "mcp-remote", "\(url)", "--header", "Authorization: Bearer \(token)"]
        }
        """
    }

    func setPort(_ p: Int) {
        guard (1024...65535).contains(p), p != port else { return }
        port = p
        UserDefaults.standard.set(p, forKey: Self.portKey)
        restart()
    }

    /// A new token: Claude needs the new connection command; the old one stops working at once.
    func newToken() {
        token = MCPHTTPGateway.makeToken()
        UserDefaults.standard.set(token, forKey: Self.tokenKey)
        restart()
    }

    private func restart() {
        listener?.stop()
        listener = nil
        generation += 1
        guard enabled else { state = .stopped; return }
        let generation = self.generation
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let server = MCPServer(name: "lightsmith", version: version, instructions: ClaudeTools.instructions,
                               tools: ClaudeTools.all(editor: editor))
        let listener = MCPHTTPListener(gateway: MCPHTTPGateway(server: server, token: token)) { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, generation == self.generation else { return }
                self.state = state
            }
        }
        self.listener = listener
        listener.start(port: UInt16(port))
    }
}

/// Settings › Claude: turning the server on, and the commands that connect Claude to it.
struct ClaudeSettings: View {
    @ObservedObject var connection: ClaudeConnection
    @State private var portText = ""
    @State private var copied: String?

    var body: some View {
        Form {
            Section {
                Toggle("Let Claude read the photo open in the editor", isOn: $connection.enabled)
                LabeledContent("Status") { Text(status).foregroundStyle(statusColor) }
                LabeledContent("Port") {
                    TextField("Port", text: $portText)
                        .frame(width: 80)
                        .multilineTextAlignment(.trailing)
                        .onSubmit { if let p = Int(portText) { connection.setPort(p) }; portText = String(connection.port) }
                }
            } footer: {
                Text("Claude can see the photo open, its sliders and its histogram, on this Mac only. It can't change the edit yet.")
                    .foregroundStyle(.secondary)
            }
            Section("Claude Code") {
                copyRow(connection.claudeCodeCommand, id: "code", note: "Paste in Terminal, then restart Claude Code.")
            }
            Section("Claude Desktop") {
                copyRow(connection.claudeDesktopConfig, id: "desktop",
                        note: "Add under \"mcpServers\" in Settings › Developer › Edit Config, then restart Claude Desktop. Needs Node.js (for npx).")
            }
            Section {
                Button("Make a New Token") { connection.newToken() }
            } footer: {
                Text("Anything with the token can read the photo open. A new one stops the old one working: copy the commands again.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { portText = String(connection.port) }
    }

    private func copyRow(_ text: String, id: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Text(note).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(copied == id ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = id
                }
            }
        }
    }

    private var status: String {
        switch connection.state {
        case .stopped: return "Off"
        case .starting: return "Starting…"
        case .ready(let port): return "On, at 127.0.0.1:\(port)"
        case .failed(let why): return why
        }
    }

    private var statusColor: Color {
        switch connection.state {
        case .ready: return .green
        case .failed: return .red
        default: return .secondary
        }
    }
}
