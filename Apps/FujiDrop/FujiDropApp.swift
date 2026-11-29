import FujiDropKit
import OSLog
import Photos
import SwiftUI
import TipKit
import UniformTypeIdentifiers

@main
struct FujiDropApp: App {
    init() {
        try? Tips.configure()
    }

    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("-editLatestRAW") {
                DebugEditorLauncher()
            } else {
                ImportView()
            }
        }
    }
}

/// Launched with `-editLatestRAW` (from Xcode or `devicectl … launch`; never from the home
/// screen), opens the editor on the newest photo in the library that has a RAW, to work on the
/// editor without the camera.
private struct DebugEditorLauncher: View {
    private static let logger = Logger(subsystem: "FujiDrop", category: "editor")
    @State private var assetID: String?
    @State private var status = "Looking for a RAW in Photos…"

    var body: some View {
        Group {
            if let assetID {
                EditorView(assetID: assetID, name: "Latest RAW", reference: nil) { Self.logger.notice("\($0, privacy: .public)") }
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
                let raw = PHAssetResource.assetResources(for: asset).contains {
                    UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) ?? false
                }
                if raw {
                    found = asset.localIdentifier
                    stop.pointee = true
                }
            }
            if let found { assetID = found } else { status = "No photo with a RAW among the newest 200." }
        }
    }
}
