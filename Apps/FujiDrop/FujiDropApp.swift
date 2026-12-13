import FujiDropKit
import SwiftUI
import TipKit

@main
struct FujiDropApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(LightworkAppDelegate.self) private var appDelegate

    init() {
        try? Tips.configure()
        ImportConfiguration.iPhone.moveOldKeptFolder(named: "RAF")   // Documents/RAF → Documents/RAW, once
        ModelGate.log = { RenderLog.write($0) }
        SceneSegmenter.warmUp()
        SceneClassifier.warmUp()
        SubjectMatting.warmUp()
        DepthEstimation.warmUp()
        #if DEBUG
        SceneSegmenter.debugProbeSaved()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .onChange(of: scenePhase, initial: true) {
            // The Lightwork Library's catalog is saved going to the background (and after syncs).
            if scenePhase == .background { AppLibrary.shared.enterBackground() }
            if scenePhase == .active { AppLibrary.shared.enterForeground() }
        }
    }
}
