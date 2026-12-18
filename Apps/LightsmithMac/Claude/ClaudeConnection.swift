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
        let server = MCPServer(name: "lightsmith", version: Self.appVersion, instructions: ClaudeTools.instructions,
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

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
    }

    // MARK: Claude Desktop extension

    /// What became of the last "Add to Claude Desktop" or "Save Extension…", for Settings.
    @Published private(set) var extensionNote: (text: String, isError: Bool)?

    /// Claude Desktop's bundle id.
    static let claudeDesktopID = "com.anthropic.claudefordesktop"

    /// The extension (`ExtensionBundle`): a copy of the bundled helper, signed as it is, the
    /// tools' names for Claude Desktop's dialog, and the app's icon. No token: the helper reads it
    /// from the app group.
    func extensionBundle() throws -> Data {
        guard let helper = try? Data(contentsOf: Self.helperURL) else {
            throw ExtensionError("This copy of Lightsmith is missing its helper (Contents/Helpers/lightsmith-mcp).")
        }
        let tools = ClaudeTools.all(editor: editor).map { ExtensionBundle.Tool(name: $0.name, description: $0.description) }
        return ExtensionBundle.make(version: Self.appVersion, tools: tools, helper: helper, icon: Self.iconPNG())
    }

    struct ExtensionError: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// Writes the extension and opens it with Claude Desktop, which asks to install it. Turns the
    /// server on too: the extension is no use without it.
    func addToClaudeDesktop() {
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Lightsmith.mcpb")
            try extensionBundle().write(to: url, options: .atomic)
            // Claude Desktop by its id; else whatever Launch Services opens `.mcpb` with, if it's a Claude.
            let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.claudeDesktopID)
                ?? NSWorkspace.shared.urlForApplication(toOpen: url).flatMap {
                    $0.lastPathComponent.localizedCaseInsensitiveContains("claude") ? $0 : nil
                }
            guard let app else {
                extensionNote = ("Claude Desktop isn't installed (claude.ai/download). Or use Save Extension… and open the file with it.", true)
                return
            }
            enabled = true
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                Task { @MainActor [weak self] in
                    self?.extensionNote = error.map { ("Couldn't open Claude Desktop: \($0.localizedDescription)", true) }
                        ?? ("Claude Desktop is asking to install Lightsmith: click Install.", false)
                }
            }
        } catch {
            extensionNote = (error.localizedDescription, true)
        }
    }

    /// The extension saved where the owner picks: to install by opening it with Claude Desktop, or
    /// on another Mac with Lightsmith.
    func saveExtension() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Lightsmith.mcpb"
        panel.message = "Open the file with Claude Desktop to install it."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try extensionBundle().write(to: url, options: .atomic)
            extensionNote = ("Saved. Open it with Claude Desktop to install.", false)
        } catch {
            extensionNote = (error.localizedDescription, true)
        }
    }

    /// The app's icon as a 512 px PNG, for Claude Desktop's list of extensions.
    static func iconPNG() -> Data? {
        guard let icon = NSApp.applicationIconImage,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: 512, height: 512))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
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
            Section {
                HStack {
                    Button("Add to Claude Desktop") { connection.addToClaudeDesktop() }
                        .buttonStyle(.borderedProminent)
                    Button("Save Extension…") { connection.saveExtension() }
                }
                .disabled(!connection.helperInstalled)
                if let note = connection.extensionNote {
                    Text(note.text).font(.caption).foregroundStyle(note.isError ? .red : .secondary)
                }
                DisclosureGroup("Set up by hand") {
                    copyRow(connection.claudeDesktopConfig, id: "desktop",
                            note: "Add inside \"mcpServers\" in Claude Desktop's Settings › Developer › Edit Config, then restart Claude Desktop. Use this or the extension, not both: Claude would see Lightsmith twice.")
                }
            } header: {
                Text("Claude Desktop")
            } footer: {
                Text(connection.helperInstalled
                     ? "Claude Desktop asks to install Lightsmith as an extension. It holds no token, and keeps working if you make a new one."
                     : "This copy of Lightsmith is missing its helper (Contents/Helpers/lightsmith-mcp): build the LightsmithMac scheme again.")
                    .foregroundStyle(.secondary)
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
