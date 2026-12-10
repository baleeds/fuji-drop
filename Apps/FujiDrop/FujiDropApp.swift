import FujiDropKit
import OSLog
import Photos
import SwiftUI
import TipKit

@main
struct FujiDropApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(KeepersAppDelegate.self) private var appDelegate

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
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-editLatestRAW") {
                DebugEditorLauncher()
            } else {
                RootView()
            }
            #else
            RootView()
            #endif
        }
        .onChange(of: scenePhase, initial: true) {
            // The Keepers library's catalog is saved going to the background (and after syncs).
            if scenePhase == .background { AppLibrary.shared.enterBackground() }
            if scenePhase == .active { AppLibrary.shared.enterForeground() }
        }
    }
}

#if DEBUG
/// Debug builds launched with `-editLatestRAW` (from Xcode or `devicectl … launch`) open the
/// editor on the newest photo in the library that has a RAW, to work on the editor without the
/// camera.
private struct DebugEditorLauncher: View {
    private static let logger = Logger(subsystem: "FujiDrop", category: "editor")
    @State private var assetID: String?
    @State private var status = "Looking for a RAW in Photos…"

    var body: some View {
        Group {
            if let assetID {
                EditorView(assetID: assetID, name: "Latest RAW") { Self.logger.notice("\($0, privacy: .public)") }
            } else {
                Text(status).padding()
            }
        }
        .task {
            _ = await PhotoSaver.requestAccess()
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.fetchLimit = 200
            let assets = PHAsset.fetchAssets(with: .image, options: options)
            var found: String?
            assets.enumerateObjects { asset, _, stop in
                if PhotoEditor.rawResource(in: PHAssetResource.assetResources(for: asset)) != nil {
                    found = asset.localIdentifier
                    stop.pointee = true
                }
            }
            if let found { assetID = found } else { status = "No photo with a RAW among the newest 200." }
        }
    }
}
#endif
