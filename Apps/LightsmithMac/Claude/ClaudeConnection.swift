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
    /// The ports Settings may pick: above the privileged ones.
    static let ports = 1024...65535

    /// The app group's preferences; this app's own if it has no group (an unsigned build).
    private static var defaults: UserDefaults { SharedSettings.defaults ?? .standard }

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            Self.defaults.set(enabled, forKey: SharedSettings.enabledKey)
            // Off forgets which photos were allowed: on again, Claude asks afresh.
            if !enabled { access.reset() }
            restart()
        }
    }
    @Published private(set) var state = MCPHTTPListener.State.stopped
    /// Each change is written to the app group at once, for the helper.
    @Published private(set) var port: Int {
        didSet { Self.defaults.set(port, forKey: SharedSettings.portKey) }
    }
    /// Kept in the app group's container, which only Lightsmith and its helper can read in the
    /// sandbox. Anything with it can read the photo open, so it can be made anew (`newToken`).
    @Published private(set) var token: String {
        didSet { Self.defaults.set(token, forKey: SharedSettings.tokenKey) }
    }

    /// Which photos Claude may see, and the log of what it read.
    let access: ClaudeAccess
    private let editor: MacEditorModel
    private var listener: MCPHTTPListener?
    /// Bumped on each restart: an earlier listener's late news (its own stop) is ignored.
    private var generation = 0

    init(editor: MacEditorModel) {
        self.editor = editor
        access = ClaudeAccess(editor: editor)
        let defaults = Self.defaults
        enabled = defaults.bool(forKey: SharedSettings.enabledKey)
        let saved = defaults.integer(forKey: SharedSettings.portKey)
        let port = Self.ports.contains(saved) ? saved : RelayConfig.defaultPort
        self.port = port
        // Written even when it's the default, so the helper never has to guess (didSet doesn't
        // run in init).
        defaults.set(port, forKey: SharedSettings.portKey)
        if let t = defaults.string(forKey: SharedSettings.tokenKey), !t.isEmpty {
            token = t
        } else {
            token = MCPHTTPGateway.makeToken()
            defaults.set(token, forKey: SharedSettings.tokenKey)
        }
        restart()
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
    static let helperMissing = "This copy of Lightsmith is missing its helper (Contents/Helpers/lightsmith-mcp): build the LightsmithMac scheme again."

    /// For Claude Desktop's `claude_desktop_config.json`, under `mcpServers`: only where the
    /// helper is. It reads the port and token from the app group, so a new token or port needs no
    /// change here.
    var claudeDesktopConfig: String {
        let entry: [String: Any] = ["command": Self.helperURL.path]
        guard let data = try? JSONSerialization.data(withJSONObject: entry,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else { return "" }
        // The entry alone, without outer braces, to paste inside "mcpServers": { … }.
        return "\"lightsmith\" : " + json
    }

    /// Claude Code's command on the pasteboard, to paste in Terminal. Turns the server on too: the
    /// command is no use without it.
    func copyClaudeCodeCommand() {
        Self.copy(claudeCodeCommand)
        enabled = true
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func setPort(_ p: Int) {
        guard Self.ports.contains(p), p != port else { return }
        port = p
        restart()
    }

    /// A new token: the old one stops working at once. Claude Desktop's helper picks the new one
    /// up by itself; Claude Code needs its command again.
    func newToken() {
        token = MCPHTTPGateway.makeToken()
        restart()
    }

    private func restart() {
        listener?.stop()
        listener = nil
        generation += 1
        guard enabled else { state = .stopped; return }
        let generation = self.generation
        let server = MCPServer(name: "lightsmith", version: Self.appVersion, instructions: ClaudeTools.instructions,
                               tools: ClaudeTools.all(editor: editor, access: access))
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
            throw ExtensionError(Self.helperMissing)
        }
        let tools = ClaudeTools.all(editor: editor, access: access).map { ExtensionBundle.Tool(name: $0.name, description: $0.description) }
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

/// Anthropic's page for what Claude keeps of conversations, and whether it trains on them.
private let claudePrivacySettings = URL(string: "https://claude.ai/settings/data-privacy-controls")!

/// Settings › Claude: one flow to connect Lightsmith to Claude (the switch, then Claude Desktop or
/// Claude Code), what Claude can see and where it goes, and asking before each photo. The port,
/// token, hand setup and the log of reads are under Advanced.
struct ClaudeSettings: View {
    @ObservedObject var connection: ClaudeConnection
    @State private var portText = ""
    @State private var copied: String?
    @State private var showingAdvanced = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $connection.enabled) {
                    Text("Let Claude see the photo open in the editor")
                    if let status { Text(status).foregroundStyle(statusColor) }
                }
                HStack {
                    Button("Add to Claude Desktop") { connection.addToClaudeDesktop() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!connection.helperInstalled)
                    Button(copied == "code" ? "Copied: Paste in Terminal" : "Copy Command for Claude Code") {
                        connection.copyClaudeCodeCommand()
                        copied = "code"
                    }
                }
                if let note = connection.extensionNote {
                    Text(note.text).font(.caption).foregroundStyle(note.isError ? .red : .secondary)
                }
                if !connection.helperInstalled {
                    Text(ClaudeConnection.helperMissing)
                        .font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Connect Lightsmith to Claude")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Claude can look at the photo open in the editor, its sliders and histogram, and propose changes for you to apply. What it sees is sent to Anthropic as part of your conversation.")
                    Link("Your Claude privacy settings", destination: claudePrivacySettings)
                }
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            ClaudePolicySection(access: connection.access)
            Section {
                DisclosureGroup("Advanced", isExpanded: $showingAdvanced) {
                    LabeledContent("Port") {
                        TextField("Port", text: $portText)
                            .frame(width: 80)
                            .multilineTextAlignment(.trailing)
                            .onSubmit { if let p = Int(portText) { connection.setPort(p) }; portText = String(connection.port) }
                    }
                    LabeledContent {
                        Button("Make a New Token") { connection.newToken() }
                    } label: {
                        Text("Token")
                        Text("A new one stops the old working. Claude Desktop picks it up by itself; Claude Code needs its command again.")
                    }
                    LabeledContent {
                        Button("Save Extension…") { connection.saveExtension() }
                            .disabled(!connection.helperInstalled)
                    } label: {
                        Text("Claude Desktop extension")
                        Text("To install by opening it with Claude Desktop.")
                    }
                    copyRow(connection.claudeCodeCommand, id: "code", note: "Claude Code: paste in Terminal, then restart Claude Code.") {
                        connection.copyClaudeCodeCommand()
                    }
                    copyRow(connection.claudeDesktopConfig, id: "desktop",
                            note: "Claude Desktop by hand: add inside \"mcpServers\" in Settings › Developer › Edit Config. Use this or the extension, not both.") {
                        ClaudeConnection.copy(connection.claudeDesktopConfig)
                    }
                }
            }
            // Its own section, which can't sit inside the disclosure group's rows.
            if showingAdvanced { ClaudeLogSection(access: connection.access) }
        }
        .formStyle(.grouped)
        .onAppear { portText = String(connection.port) }
    }

    private func copyRow(_ text: String, id: String, note: String, copy: @escaping () -> Void) -> some View {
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
                    copy()
                    copied = id
                }
            }
        }
    }

    /// Under the switch, only when it says more than the switch does.
    private var status: String? {
        switch connection.state {
        case .starting: return "Starting…"
        case .failed(let why): return why
        case .stopped, .ready: return nil
        }
    }

    private var statusColor: Color {
        switch connection.state {
        case .failed: return .red
        default: return .secondary
        }
    }
}

/// Settings › Claude: whether Claude asks before each photo.
private struct ClaudePolicySection: View {
    @ObservedObject var access: ClaudeAccess

    var body: some View {
        Section {
            Picker("Before Claude sees a photo", selection: $access.policy) {
                ForEach(ClaudeAccess.Policy.allCases) { Text($0.label).tag($0) }
            }
        } footer: {
            Text(access.policy == .ask
                 ? "Lightsmith asks you over the editor. Your answer lasts until Lightsmith quits or you turn Claude off."
                 : "Claude sees any photo you open. A badge in the editor shows what it has looked at.")
                .foregroundStyle(.secondary)
        }
    }
}

/// Settings › Claude › Advanced: the log of what Claude read.
private struct ClaudeLogSection: View {
    @ObservedObject var access: ClaudeAccess
    @State private var showingAll = false
    /// Reads shown before Show All.
    private static let collapsedRows = 8

    var body: some View {
        Section {
            if access.log.isEmpty {
                Text("Claude hasn't asked for anything yet.").foregroundStyle(.secondary)
            } else {
                ForEach(showingAll ? access.log[...] : access.log.prefix(Self.collapsedRows)) { ClaudeActivityRow(entry: $0, showPhoto: true) }
                HStack {
                    if access.log.count > Self.collapsedRows {
                        Button(showingAll ? "Show Fewer" : "Show All \(access.log.count)") { showingAll.toggle() }
                    }
                    Spacer()
                    Button("Clear Log") { access.clearLog() }
                }
            }
        } header: {
            Text("What Claude asked for")
        } footer: {
            Text("Kept on this Mac, in Lightsmith's own settings: only the last \(ClaudeAccess.logLimit) reads.")
                .foregroundStyle(.secondary)
        }
    }
}
