import LightsmithKit
import SwiftUI
import UIKit

@main
struct SpikeApp: App {
    @UIApplicationDelegateAdaptor(SpikeAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            SpikeView()
        }
    }
}

/// Reconnects the Google Drive background session at launch, including when iOS relaunches the
/// app in the background because an upload finished.
final class SpikeAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        DriveUploads.shared.wake()
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-renderProfile") || args.contains("-compareInteractive") { RenderProfileRun.start() }
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DriveUploads.identifier else { return completionHandler() }
        DriveUploads.shared.backgroundCompletion = completionHandler
        DriveUploads.shared.wake()
    }
}

/// Render spike (docs/render-spike.md): launched with `-renderProfile`, profiles the first RAF
/// in Documents and writes `render-profile.txt` beside it, line by line.
enum RenderProfileRun {
    static func start() {
        // Kept awake: a locked phone suspends the app and its GPU work mid-measurement. Set again
        // once the window is up (set during launch, it doesn't stick).
        UIApplication.shared.isIdleTimerDisabled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { UIApplication.shared.isIdleTimerDisabled = true }
        // `-renderProfile 4896`: only those long edges.
        let args = ProcessInfo.processInfo.arguments
        let edges = args.drop { $0 != "-renderProfile" }.dropFirst().compactMap(Double.init)
        let docs = URL.documentsDirectory
        let out = docs.appendingPathComponent("render-profile.txt")
        try? FileManager.default.removeItem(at: out)
        FileManager.default.createFile(atPath: out.path, contents: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let handle = try? FileHandle(forWritingTo: out)
            func log(_ line: String) {
                print("PROFILE \(line)")
                handle?.write(Data((line + "\n").utf8))
                try? handle?.synchronize()
            }
            let raws = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
            guard let raw = raws.first(where: { $0.pathExtension.uppercased() == "RAF" }) else { return log("No RAF in Documents") }
            log(UIDevice.current.model + " " + UIDevice.current.systemVersion)
            do {
                if args.contains("-compareInteractive") {
                    try RenderProfile.compareInteractive(raw: raw, log: log)
                } else {
                    try RenderProfile.run(raw: raw, longEdges: edges.isEmpty ? RenderProfile.longEdges : edges, log: log)
                }
            } catch { log("Failed: \(error)") }
            log("Done")
            DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }
}
