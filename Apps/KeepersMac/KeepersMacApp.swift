import AppKit
import FujiDropKit
import SwiftUI

/// Keepers on the Mac (docs/DESKTOP-PLAN.md): the shared library, from a folder the owner picks
/// or Google Drive. Phase 1: the Library (browse, view, variants, export). Culling and the
/// editor come in later phases.
@main
struct KeepersMacApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @NSApplicationDelegateAdaptor(KeepersMacDelegate.self) private var delegate
    /// Syncing started (at launch, or back from the background): switching between apps only
    /// makes Keepers inactive, which mustn't restart it each time.
    @State private var foreground = false
    @StateObject private var library = MacLibraryModel(session: .shared, culling: .mac)
    @StateObject private var exports = MacExportQueue(session: .shared)

    var body: some Scene {
        WindowGroup("Keepers") {
            RootView(session: .shared, library: library, exports: exports)
                .frame(minWidth: 820, minHeight: 520)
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

        Settings {
            LibraryStatusView(session: .shared)
                .frame(width: 520, height: 460)
        }
    }
}

/// The Library once there is one; until then, choosing where it lives.
private struct RootView: View {
    @ObservedObject var session: LibrarySession
    @ObservedObject var library: MacLibraryModel
    @ObservedObject var exports: MacExportQueue

    var body: some View {
        if session.isEnabled {
            LibraryBrowser(model: library, session: session, exports: exports, culling: .mac)
                // Plugging the X-T1 in shows it under Import, wherever you are.
                .onAppear { CullingModel.mac.camera.startIfAllowed() }
        } else {
            LibraryStatusView(session: session)
        }
    }
}

/// Always dark, whatever the system setting: photos are judged against a dark surround. Set on
/// the app so every window, sheet, menu and alert follows. Saves the catalog and the store's
/// state before Keepers quits (⌘Q gives no scene phase).
final class KeepersMacDelegate: NSObject, NSApplicationDelegate {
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
