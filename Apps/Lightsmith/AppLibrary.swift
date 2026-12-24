import LightsmithKit
import Network
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The Lightsmith Library on this iPhone (docs/LIBRARY-FORMAT-PLAN.md): where keeps go. The
/// session itself is `LibrarySession` in LightsmithKit, shared with the Mac; this is what only the
/// iPhone does. Always on once the first-run choice is made (`LibraryChoiceView`). One of two
/// stores for now:
/// - **On this iPhone** (Local folder): On My iPhone › Lightsmith › Lightsmith Library, excluded from
///   the phone's backup (the owner's choice, Dec 2: their iCloud space is tight).
/// - **Google Drive**: `Lightsmith Library` in My Drive, through the Drive API (`DriveStore`), after
///   signing in with Google.
typealias AppLibrary = LibrarySession

extension LibrarySession {
    static let shared = LibrarySession(host: PhoneLibraryHost())

    /// On My iPhone › Lightsmith › Lightsmith Library (Documents is shown in the Files app).
    nonisolated static var folderURL: URL {
        URL.documentsDirectory.appendingPathComponent("Lightsmith Library", isDirectory: true)
    }
}

extension LibrarySession.StoreKind {
    var title: String { self == .local ? "On this iPhone" : "Google Drive" }
    /// Where originals are kept, in a sentence: "in Google Drive", "in the library folder".
    var placeName: String { self == .local ? "the library folder" : "Google Drive" }
    /// What choosing it means (the first-run choice and Settings).
    var detail: String {
        switch self {
        case .drive:
            return "Originals and edits go to a Lightsmith Library folder in your Google Drive, so they're backed up and other devices can use them. Each photo takes about 30–50 MB of Drive space."
        case .local:
            return "Originals and edits stay on this iPhone, in Files › On My iPhone › Lightsmith."
        }
    }
    /// The risk to say plainly when choosing it.
    var warning: String? {
        self == .local
            ? "Not in your iPhone's backup: if this iPhone is lost, broken or erased, these photos are gone. Photos you exported stay where you put them."
            : nil
    }
}

/// The iPhone's side of the library session: app state, the local folder, and handing uploads
/// to iOS's background transfers (`BackgroundUploads`).
@MainActor
final class PhoneLibraryHost: LibrarySessionHost {
    var isActive: Bool { UIApplication.shared.applicationState == .active }
    var isInBackground: Bool { UIApplication.shared.applicationState == .background }
    var deviceName: String { UIDevice.current.name }

    /// The iPhone indexes the library (`LibraryIndexer`) only while charging, and not in Low
    /// Power Mode: Vision on thousands of photos is heavy on the battery. The Mac's rows come
    /// through the store meanwhile.
    var indexesLibrary: Bool {
        let battery = UIDevice.current.batteryState
        return (battery == .charging || battery == .full) && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        // For the app's life, as the host is.
        for name in [UIDevice.batteryStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AppLibrary.shared.indexingChanged() }
            }
        }
    }

    func localFolder() throws -> URL? {
        var folder = LibrarySession.folderURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Excluded with everything inside it: the originals aren't in the phone's backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return folder
    }

    func handOverUploads(from store: DriveStore) async {
        await BackgroundUploads.shared.handOver(from: store)
    }

    func takeBackUploads() async {
        await BackgroundUploads.shared.takeBack()
    }

    func beginBackgroundWork(_ name: String) -> () -> Void {
        let app = UIApplication.shared
        var id = UIBackgroundTaskIdentifier.invalid
        id = app.beginBackgroundTask(withName: name) { app.endBackgroundTask(id) }
        return { app.endBackgroundTask(id) }
    }
}

/// Export records from the Lightsmith Library (the export itself is `LibraryExportQueue`). Each
/// export is recorded on the variant (✓, or ● once it changes).
@MainActor
enum LibraryExporting {
    typealias ExportError = LibraryOriginalError

    /// Records one export; the caller refreshes the Library (`AppLibrary.changed`) once for a batch.
    static func record(_ key: String, variant: UUID, destination: Destination, preset: ExportPreset) async throws {
        guard let library = AppLibrary.shared.library else { return }
        try await library.recordExport(of: key, variant: variant, destination: destination, preset: preset)
    }
}

/// The share sheet for exported files; reports whether they were actually shared.
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    let completed: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, done, _, _ in completed(done) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

