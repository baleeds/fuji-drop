import LightsmithKit
import SwiftUI
import TipKit

@main
struct LightsmithApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(LightsmithAppDelegate.self) private var appDelegate

    init() {
        LaunchTimeline.log = { RenderLog.write($0) }
        LaunchTimeline.mark("app init")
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
            // The Lightsmith Library's catalog is saved going to the background (and after syncs).
            if scenePhase == .background { AppLibrary.shared.enterBackground() }
            if scenePhase == .active { AppLibrary.shared.enterForeground() }
        }
    }
}
