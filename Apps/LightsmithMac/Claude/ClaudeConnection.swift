import AppKit
import LightsmithKit
import MCPRelay
import SwiftUI

/// Lightsmith as an MCP server for Claude on this Mac (docs/CLAUDE-MCP-PLAN.md): off until the
/// owner turns it on in Settings › Claude, then on 127.0.0.1 only, behind a token. Claude Code
/// connects to it directly; Claude Desktop through the bundled helper (`lightsmith-mcp`, in
/// Contents/Helpers), which it starts and speaks stdio to. The settings live in the app group
/// Lightsmith shares with the helper (`SharedSettings`), which reads the port and token there.
@MainActor
final class ClaudeConnection: ObservableObject {
    static let defaultPort = RelayConfig.defaultPort

    /// The app group's preferences; this app's own if it has no group (an unsigned build).
    private static var defaults: UserDefaults { SharedSettings.defaults ?? .standard }

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            Self.defaults.set(enabled, forKey: SharedSettings.enabledKey)
            restart()
        }
    }
    @Published private(set) var state = MCPHTTPListener.State.stopped
    @Published private(set) var port: Int
    /// Kept in the app group's container, which only Lightsmith and its helper can read in the
    /// sandbox. Anything with it can read the photo open, so it can be made anew (`newToken`).
    @Published private(set) var token: String

    private let editor: MacEditorModel
    private var listener: MCPHTTPListener?
    /// Bumped on each restart: an earlier listener's late news (its own stop) is ignored.
    private var generation = 0

    init(editor: MacEditorModel) {
        self.editor = editor
        let defaults = Self.defaults
        Self.moveFromAppDefaults(to: defaults)
        enabled = defaults.bool(forKey: SharedSettings.enabledKey)
        let saved = defaults.integer(forKey: SharedSettings.portKey)
        let port = (1024...65535).contains(saved) ? saved : Self.defaultPort
        self.port = port
        // Written even when it's the default, so the helper never has to guess.
        defaults.set(port, forKey: SharedSettings.portKey)
        if let t = defaults.string(forKey: SharedSettings.tokenKey), !t.isEmpty {
            token = t
        } else {
            token = MCPHTTPGateway.makeToken()
            defaults.set(token, forKey: SharedSettings.tokenKey)
        }
        restart()
    }

    /// The first version kept these in the app's own defaults: moved to the group's, once.
    private static func moveFromAppDefaults(to group: UserDefaults) {
        let own = UserDefaults.standard
        guard group !== own else { return }
        for key in [SharedSettings.enabledKey, SharedSettings.portKey, SharedSettings.tokenKey] {
            guard let value = own.object(forKey: key) else { continue }
            if group.object(forKey: key) == nil { group.set(value, forKey: key) }
            own.removeObject(forKey: key)
        }
    }

    var url: String { "http://127.0.0.1:\(port)\(MCPHTTPGateway.path)" }

    /// For Terminal: adds Lightsmith to Claude Code for every project (`--scope user`).
    var claudeCodeCommand: String {
        "claude mcp add --transport http --scope user lightsmith \(url) --header \"Authorization: Bearer \(token)\""
    }

    /// The bundled relay Claude Desktop starts (Apps/LightsmithMCP): where this copy of
    /// Lightsmith is, so moving the app means setting Claude Desktop up again.
    static var helperURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/lightsmith-mcp") }

    var helperInstalled: Bool { FileManager.default.isExecutableFile(atPath: Self.helperURL.path) }

    /// For Claude Desktop's `claude_desktop_config.json`, under `mcpServers`: only where the
    /// helper is. It reads the port and token from the app group, so a new token or port needs no
    /// change here.
    var claudeDesktopConfig: String {
        let entry: [String: Any] = ["command": Self.helperURL.path]
        guard let data = try? JSONSerialization.data(withJSONObject: ["lightsmith": entry],
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else { return "" }
        // The entry alone, without the outer braces, to paste inside "mcpServers": { … }.
        return json.split(separator: "\n").dropFirst().dropLast().map { String($0.dropFirst(2)) }.joined(separator: "\n")
    }

    func setPort(_ p: Int) {
        guard (1024...65535).contains(p), p != port else { return }
        port = p
        Self.defaults.set(p, forKey: SharedSettings.portKey)
        restart()
    }

    /// A new token: the old one stops working at once. Claude Desktop's helper picks the new one
    /// up by itself; Claude Code needs its command again.
    func newToken() {
        token = MCPHTTPGateway.makeToken()
        Self.defaults.set(token, forKey: SharedSettings.tokenKey)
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
                        note: connection.helperInstalled
                            ? "Add inside \"mcpServers\" in Claude Desktop's Settings › Developer › Edit Config, then restart Claude Desktop. It holds no token. If you move Lightsmith, set this up again."
                            : "This copy of Lightsmith is missing its helper (Contents/Helpers/lightsmith-mcp): build the LightsmithMac scheme again.")
            }
            Section {
                Button("Make a New Token") { connection.newToken() }
            } footer: {
                Text("Anything with the token can read the photo open. A new one stops the old one working: Claude Desktop picks it up by itself; Claude Code needs its command again.")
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
                .lineLimit(12)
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
