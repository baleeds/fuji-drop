import FujiDropKit
import SwiftUI

/// Keepers on the Mac (docs/DESKTOP-PLAN.md). Phase 0: opens the shared library, from a folder
/// the owner picks or Google Drive, and syncs its catalog. The library browser, culling and the
/// editor come in later phases.
@main
struct KeepersMacApp: App {
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup("Keepers") {
            LibraryStatusView(session: .shared)
                .frame(minWidth: 520, minHeight: 360)
        }
        .onChange(of: scenePhase, initial: true) {
            // The catalog is saved when Keepers goes inactive; syncing carries on while it runs.
            if scenePhase == .active { LibrarySession.shared.enterForeground() }
            if scenePhase == .background { LibrarySession.shared.enterBackground() }
        }
    }
}
