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
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DriveUploads.identifier else { return completionHandler() }
        DriveUploads.shared.backgroundCompletion = completionHandler
        DriveUploads.shared.wake()
    }
}
