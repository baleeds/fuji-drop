import AppKit
import os
import LightsmithKit
import SwiftUI

/// Lightsmith on the Mac (docs/DESKTOP-PLAN.md): the shared library, from a folder the owner picks
/// or Google Drive. Phase 1: the Library (browse, view, variants, export). Culling and the
/// editor come in later phases.
@main
struct LightsmithMacApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @NSApplicationDelegateAdaptor(LightsmithMacDelegate.self) private var delegate
    /// Syncing started (at launch, or back from the background): switching between apps only
    /// makes Lightsmith inactive, which mustn't restart it each time.
    @State private var foreground = false
    @StateObject private var library: MacLibraryModel
    @StateObject private var exports: MacExportQueue
    @StateObject private var editor: MacEditorModel
    @StateObject private var paste: PasteModel
    @StateObject private var presets: PresetsModel
    @StateObject private var actions: LibraryActions
    /// Claude's read-only tools on the editor (Settings › Claude), off until turned on.
    @StateObject private var claude: ClaudeConnection

    init() {
        ImportConfiguration.mac.moveOldKeptFolder(named: "Kept RAF")   // → "Kept RAW", once
        let library = MacLibraryModel(session: .shared, culling: .mac)
        let exports = MacExportQueue(session: .shared)
        let editor = MacEditorModel(session: .shared)
        let paste = PasteModel(session: .shared, editor: editor, choicesKey: "mac.paste.choices")
        let presets = PresetsModel(session: .shared, paste: paste)
        _library = StateObject(wrappedValue: library)
        _exports = StateObject(wrappedValue: exports)
        _editor = StateObject(wrappedValue: editor)
        _paste = StateObject(wrappedValue: paste)
        _presets = StateObject(wrappedValue: presets)
        _actions = StateObject(wrappedValue: LibraryActions(model: library, paste: paste, presets: presets, editor: editor, exports: exports))
        _claude = StateObject(wrappedValue: ClaudeConnection(editor: editor))
    }

    var body: some Scene {
        WindowGroup("Lightsmith") {
            RootView(session: .shared, library: library, exports: exports, actions: actions)
                .frame(minWidth: 820, minHeight: 520)
                .tint(.lightsmith)
                .background(WindowFrameMemory(name: "Keepers Main Window"))
                .background(NeutralWindow())
                // The editor's Claude badge and question (`ClaudeEditorOverlay`).
                .environment(\.claudeConnection, claude)
        }
        .commands {
            // The editor's render timings (`MacRenderLog`), kept in the app's own container, which
            // nothing else may read: saved where the owner picks.
            CommandGroup(after: .importExport) {
                Button("Export Auto Misses…") { MacEditorModel.exportAutoMisses(session: .shared) }
            }
            CommandGroup(after: .help) {
                KeyboardShortcutsButton()
                Button("Save Render Log…") { MacRenderLog.save() }
            }
        }
        .onChange(of: scenePhase, initial: true) {
            switch scenePhase {
            case .active:
                // At launch, or back from the background (every window closed or hidden).
                if !foreground { LibrarySession.shared.enterForeground(); foreground = true }
            case .inactive:
                // Another app in front: save, and carry on syncing.
                Task { await LibrarySession.shared.save() }
            case .background:
                LibrarySession.shared.enterBackground()
                foreground = false
            @unknown default:
                break
            }
        }

        Window("Keyboard Shortcuts", id: KeyboardShortcutsView.windowID) {
            KeyboardShortcutsView()
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)

        Settings {
            TabView {
                GeneralSettings()
                    .tabItem { Label("General", systemImage: "gearshape") }
                LibraryStatusView(session: .shared)
                    .tabItem { Label("Library", systemImage: "photo.on.rectangle") }
                ClaudeSettings(connection: claude)
                    .tabItem { Label("Claude", systemImage: "sparkles") }
            }
            .frame(width: 540, height: 560)
        }
    }
}

/// The window's own background a fixed neutral grey (`Neutral`), not the system's tinted one.
private struct NeutralWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Hook() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Hook: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.backgroundColor = Neutral.nsWindow
        }
    }
}

/// Opens the window where and at the size it was last. SwiftUI only restores windows when
/// macOS reopens them, which "Close windows when quitting an application" (on by default)
/// turns off, and it sizes the window itself after it appears (so AppKit's frame autosave set
/// from here was overridden). So the frame is saved here as it moves and resizes, and put
/// back once the window is on screen.
private struct WindowFrameMemory: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> NSView { FrameView(key: "WindowFrame \(name)") }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class FrameView: NSView {
        private static let log = Logger(subsystem: "Lightsmith", category: "window")
        let key: String
        private var observers: [NSObjectProtocol] = []

        init(key: String) { self.key = key; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            // After SwiftUI has placed and sized the window for its first appearance.
            DispatchQueue.main.async { [key] in
                if let saved = UserDefaults.standard.string(forKey: key) {
                    let frame = NSRectFromString(saved)
                    if frame.width > 0, frame.height > 0 {
                        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
                        Self.log.notice("Window: restored \(saved, privacy: .public)")
                    }
                }
                let save: (Notification) -> Void = { [weak window] _ in
                    guard let window, !window.isMiniaturized, !window.styleMask.contains(.fullScreen) else { return }
                    UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: key)
                }
                self.observers = [NSWindow.didEndLiveResizeNotification, NSWindow.didMoveNotification, NSWindow.willCloseNotification]
                    .map { NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main, using: save) }
            }
        }
    }
}

/// The Library once there is one; until then, choosing where it lives.
private struct RootView: View {
    @ObservedObject var session: LibrarySession
    @ObservedObject var library: MacLibraryModel
    @ObservedObject var exports: MacExportQueue
    let actions: LibraryActions

    var body: some View {
        if session.isEnabled {
            LibraryBrowser(model: library, session: session, exports: exports, culling: .mac, actions: actions)
                // Plugging the X-T1 in shows it under Import, wherever you are.
                .onAppear { CullingModel.mac.camera.startIfAllowed() }
        } else {
            LibraryStatusView(session: session)
        }
    }
}

/// Always dark, whatever the system setting: photos are judged against a dark surround. Set on
/// the app so every window, sheet, menu and alert follows. Saves the catalog and the store's
/// state before Lightsmith quits (⌘Q gives no scene phase).
final class LightsmithMacDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await LibrarySession.shared.save()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// How the photo is shown in the viewer and editor: the neutral grey round it, and how much.
private struct GeneralSettings: View {
    @AppStorage(PhotoSurround.backdropKey) private var backdrop = PhotoSurround.Backdrop.dark
    @AppStorage(PhotoSurround.marginKey) private var margin = PhotoSurround.defaultMargin

    var body: some View {
        Form {
            Section {
                Picker("Background", selection: $backdrop) {
                    ForEach(PhotoSurround.Backdrop.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Margin") {
                    HStack {
                        Slider(value: $margin, in: PhotoSurround.marginRange, step: 4)
                        Text("\(Int(margin)) pt").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                }
            } header: {
                Text("Photo")
            } footer: {
                Text("Behind and around the photo in the viewer and the editor. Neutral greys, so judging colour isn't thrown by the wallpaper's tint.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
