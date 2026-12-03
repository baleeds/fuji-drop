import FujiDropKit
import SwiftUI

/// Keepers on the Mac (docs/DESKTOP-PLAN.md): the shared library, from a folder the owner picks
/// or Google Drive. Phase 1: the Library (browse, view, variants, export). Culling and the
/// editor come in later phases.
@main
struct KeepersMacApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var library = MacLibraryModel(session: .shared)
    @StateObject private var exports = MacExportQueue(session: .shared)

    var body: some Scene {
        WindowGroup("Keepers") {
            RootView(session: .shared, library: library, exports: exports)
                .frame(minWidth: 820, minHeight: 520)
        }
        .onChange(of: scenePhase, initial: true) {
            // The catalog is saved when Keepers goes inactive; syncing carries on while it runs.
            if scenePhase == .active { LibrarySession.shared.enterForeground() }
            if scenePhase == .background { LibrarySession.shared.enterBackground() }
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
            LibraryBrowser(model: library, session: session, exports: exports)
        } else {
            LibraryStatusView(session: session)
        }
    }
}
