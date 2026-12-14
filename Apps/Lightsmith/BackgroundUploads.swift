import LightsmithKit
import Foundation
import OSLog
import UIKit

/// Hands Google Drive uploads of originals to iOS's background transfer service when Lightsmith
/// leaves the foreground, so they carry on while it's suspended or the phone is locked
/// (Spike 8: ~0.17 MB/s in the background against ~0.30 MB/s in the app, on a ~4 Mbps line).
///
/// Leaving: the Drive store stops its own uploads and asks Google how much of each arrived;
/// each unfinished one becomes a background upload task of the remaining bytes to the same
/// resumable session. A finished task wakes Lightsmith (`handleEventsForBackgroundURLSession`):
/// the store asks Google, records the original as stored, and the library saves, so it's
/// remembered even if iOS ends the app right after. Coming back: the background tasks are
/// cancelled (Google keeps what arrived) and the store's faster in-app uploads carry on.
/// Force-quitting Lightsmith stops background transfers until it's opened again, as for any app.
final class BackgroundUploads: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = BackgroundUploads()
    static let identifier = "fujidrop.library.drive-uploads"
    static let log = Logger(subsystem: "Lightsmith", category: "BackgroundUploads")

    /// From `application(_:handleEventsForBackgroundURLSession:)`; called once events are in.
    var backgroundCompletion: (() -> Void)?
    private let lock = NSLock()
    private var bodies: [Int: URL] = [:]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Reconnects to transfers started before this launch (call at launch).
    func wake() { _ = session }

    /// At launch: removes upload bodies no transfer uses any more (one whose transfer ended
    /// while Lightsmith wasn't running, or a hand-over cut short).
    func removeOrphanedBodies() {
        Task {
            let tasks = await session.allTasks
            let live = Set(tasks.compactMap(\.taskDescription).map {
                DriveStore.backgroundBodyURL(for: $0, in: AppLibrary.driveCacheURL).standardizedFileURL
            })
            let folder = DriveStore.backgroundBodyURL(for: "", in: AppLibrary.driveCacheURL).deletingLastPathComponent()
            let recent = Date().addingTimeInterval(-60)
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where !live.contains(url.standardizedFileURL) {
                // One written just now may be a hand-over about to start its transfer.
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, modified > recent { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Leaving the foreground: hands every unfinished upload to the background session.
    /// Returns how many were handed over.
    @discardableResult
    func handOver(from store: DriveStore) async -> Int {
        let pending = await store.suspendUploads()
        var started = 0
        for upload in pending {
            do {
                guard let (request, body) = try await store.backgroundTransfer(for: upload.id) else { continue }
                let task = session.uploadTask(with: request, fromFile: body)
                lock.withLock { bodies[task.taskIdentifier] = body }
                task.taskDescription = upload.id
                task.resume()
                started += 1
            } catch {
                Self.log.error("Handing \(upload.fileName, privacy: .public) to the background failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if started > 0 { Self.log.notice("Handed \(started) upload(s) to the background") }
        return started
    }

    /// Back in the foreground: stop the background transfers so the store's own (faster)
    /// uploads continue from what Google has.
    func takeBack() async {
        let tasks = await session.allTasks
        tasks.forEach { $0.cancel() }
        if !tasks.isEmpty { Self.log.notice("Took back \(tasks.count) background upload(s)") }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Its body: remembered from this launch, or found by the upload's id after a relaunch.
        let body = lock.withLock { bodies.removeValue(forKey: task.taskIdentifier) }
            ?? task.taskDescription.map { DriveStore.backgroundBodyURL(for: $0, in: AppLibrary.driveCacheURL) }
        if let body { try? FileManager.default.removeItem(at: body) }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        if let error = error as? URLError, error.code == .cancelled { return }
        Self.log.notice("Background upload \(task.taskDescription ?? "?", privacy: .public) ended: HTTP \(status.map(String.init) ?? "-", privacy: .public) \(error.map(DriveStore.describe) ?? "", privacy: .public)")
        // Finished (or failed): the store asks Google what it has and records or continues.
        Task { @MainActor in await AppLibrary.shared.backgroundUploadEnded() }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            // Give the store a moment to record and save before iOS suspends Lightsmith again.
            Task { @MainActor in
                await AppLibrary.shared.backgroundUploadEnded()
                self.backgroundCompletion?()
                self.backgroundCompletion = nil
            }
        }
    }
}

/// Reconnects the background upload session at launch, including when iOS launches Lightsmith
/// in the background because an upload finished.
final class LightsmithAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundUploads.shared.wake()
        BackgroundUploads.shared.removeOrphanedBodies()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundUploads.identifier else { return completionHandler() }
        BackgroundUploads.shared.backgroundCompletion = completionHandler
        BackgroundUploads.shared.wake()
    }
}
