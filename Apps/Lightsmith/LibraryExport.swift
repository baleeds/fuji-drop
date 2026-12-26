import Combine
import LightsmithKit
import CoreImage
import Foundation
import SwiftUI
import Synchronization
import UIKit
import UniformTypeIdentifiers

/// Exports from the Lightsmith Library on the iPhone: the kit's runner (`LibraryExportRunner`)
/// renders each variant in the background, with a bar like the SaveBar so the screen can be
/// left. Photos saves (and records) each as it goes; Share and Files collect the files and open
/// the share sheet or the Files picker at the end, recording what went once it has.
@MainActor
final class LibraryExportQueue: ObservableObject {
    static let shared = LibraryExportQueue()

    typealias Job = LibraryExportRunner.Job

    enum To: String, CaseIterable, Identifiable {
        case photos, share, files
        var id: String { rawValue }
        var title: String {
            switch self {
            case .photos: return "Photos"
            case .share: return "Share"
            case .files: return "Files"
            }
        }
        var destination: Destination {
            switch self {
            case .photos: return .photos(localIdentifier: "")
            case .share: return .share
            case .files: return .files
            }
        }

        static let defaultsKey = "library.exportTo"
        static var lastUsed: To { To(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .photos }
        func remember() { UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey) }
    }

    /// Rendered files waiting for the share sheet or the Files picker.
    struct Ready {
        let to: To
        let files: [URL]
        /// What to record once they're shared or saved.
        let exported: [Job]
        let preset: ExportPreset
        let folder: URL
    }

    let runner = LibraryExportRunner(session: AppLibrary.shared)
    /// Where the last run went, for the bar.
    @Published private(set) var to = To.photos
    /// Files waiting for the share sheet or Files picker, and whether it's showing.
    @Published private(set) var ready: Ready?
    @Published var presenting = false
    /// The last run's preset, for Retry.
    private var preset = ExportPreset.standard
    private var following: AnyCancellable?

    private init() {
        // The sheet and bar follow the run through this queue.
        following = runner.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        runner.measure = { job, variant, preset in
            let meter = MemoryMeter.start()
            let bandedBefore = EditRenderer.bandedDraws.load(ordering: .relaxed)
            return {
                // Draws split into bands: memory ran short (`EditRenderer.bandsWhenShort`).
                let banded = EditRenderer.bandedDraws.load(ordering: .relaxed) - bandedBefore
                RenderLog.exportMemory("library export \(job.key) \(preset.format) long edge \(preset.longEdge.map(String.init) ?? "full"), \(banded) drawn in bands",
                                       settings: variant.isUnedited ? nil : variant.settings, meter.stop())
            }
        }
    }

    var progress: LibraryExportRunner.Progress? { runner.progress }
    var isRunning: Bool { runner.isRunning }

    /// Starts an export (one run at a time: the sheet isn't offered while one runs).
    func start(_ jobs: [Job], to: To, preset: ExportPreset) {
        guard !isRunning, !jobs.isEmpty else { return }
        discardReady()
        self.to = to
        self.preset = preset
        let folder = LibraryExportRunner.temporaryFolder()
        var replaced: [String] = []
        runner.start(jobs, preset: preset, into: folder, deliver: { files in
            guard to == .photos else { return nil }
            let destination = try await files.saveToPhotos()
            if let old = files.job.replacing { replaced.append(old) }
            return destination
        }, finished: { [weak self] delivered in
            // Replaced: the old Photos assets go once the new ones are in (one confirmation).
            if !replaced.isEmpty { _ = await PhotoSaver.delete(assetIDs: replaced) }
            guard let self, to != .photos, !delivered.isEmpty else {
                try? FileManager.default.removeItem(at: folder)
                return
            }
            self.ready = Ready(to: to, files: delivered.flatMap(\.all), exported: delivered.map(\.job), preset: preset, folder: folder)
            self.presenting = true
        })
    }

    func cancel() { runner.cancel() }
    /// Exports what failed again, as the last run did (into a new folder: the last one's gone).
    func retryFailed() { start(runner.failed, to: to, preset: preset) }
    func dismiss() { runner.dismiss() }

    /// The share sheet or Files picker answered. Shared or saved: record what went out and
    /// remove the files. Cancelled: the files stay, and the bar offers them again.
    func finishReady(completed: Bool) {
        presenting = false
        guard completed, let ready else { return }
        Task {
            for job in ready.exported {
                try? await AppLibrary.shared.library?.recordExport(of: job.key, variant: job.variant,
                                                                   destination: ready.to.destination, preset: ready.preset)
            }
            AppLibrary.shared.changed()
        }
        discardReady()
        runner.dismiss()
    }

    /// Opens the share sheet or Files picker again for the files waiting (it was closed, or
    /// another sheet was open).
    func presentAgain() {
        if ready != nil { presenting = true }
    }

    /// Drops the files waiting (Close on the bar, or a new export).
    func discardReady() {
        if let ready { try? FileManager.default.removeItem(at: ready.folder) }
        ready = nil
        presenting = false
    }
}

// MARK: - Bar

/// Exporting, as a job's bar (`ActivityBar`) at the bottom of every screen: progress, the
/// photo being exported, Stop; then Open for Photos, the failures with Retry, or Share/Save for
/// files waiting for the share sheet or Files.
struct ExportBar: View {
    @ObservedObject var queue: LibraryExportQueue
    @Environment(\.openURL) private var openURL
    @State private var image: UIImage?

    var body: some View {
        ActivityBar(activity: queue.progress.map(activity))
            .task(id: queue.progress?.current) {
                guard let ref = queue.progress?.current, let library = AppLibrary.shared.library,
                      let variant = await library.variant(ref.id, of: ref.key) else { return }
                let picture = LibraryPicture(key: ref.key, variant: variant, url: library.previewURL(for: ref))
                if let loaded = await LibraryImageLoader.load(picture, pixels: 120) { image = loaded }
            }
    }

    private func activity(_ p: LibraryExportRunner.Progress) -> Activity {
        if p.phase == .running {
            return Activity(title: title(p), outcome: .running, progress: .init(done: p.done, total: p.total), detail: p.status,
                            symbol: "square.and.arrow.up", thumbnail: image?.cgImage, actions: [.stop(queue.cancel)])
        }
        var actions: [Activity.Action] = []
        if let ready = queue.ready {
            actions.append(Activity.Action(title: ready.to == .files ? "Save…" : "Share…", perform: queue.presentAgain))
        } else if p.phase == .done, queue.to == .photos {
            actions.append(Activity.Action(title: "Open") { openURL.photos() })
        }
        if p.phase == .partial, queue.ready == nil {
            actions.append(Activity.Action(title: "Retry", perform: queue.retryFailed))
        }
        actions.append(.close {
            queue.discardReady()
            queue.dismiss()
        })
        // Files waiting for the share sheet or Files stay until shared or closed.
        return .finished(title(p), stopped: p.phase == .stopped, failures: p.failures.map { "\($0.name): \($0.reason)" },
                         waitsForYou: queue.ready != nil, actions: actions)
    }

    private func title(_ p: LibraryExportRunner.Progress) -> String {
        switch p.phase {
        case .running: return "Exporting \(p.position) of \(p.total)"
        case .done:
            if let ready = queue.ready {
                return ready.files.count == 1 ? "1 file ready" : "\(ready.files.count) files ready"
            }
            switch queue.to {
            case .photos: return p.exported == 1 ? "Saved to Photos" : "Saved \(p.exported) to Photos"
            case .share: return "Shared"
            case .files: return "Saved to Files"
            }
        case .partial: return "Exported \(p.exported) of \(p.total)"
        case .stopped: return "Stopped · exported \(p.exported) of \(p.total)"
        }
    }
}

// MARK: - Presenting the files

extension View {
    /// The export bar under the screen, and the share sheet or Files picker when an export's
    /// files are ready.
    func libraryExports() -> some View {
        modifier(LibraryExportsModifier())
    }
}

private struct LibraryExportsModifier: ViewModifier {
    @ObservedObject private var queue = LibraryExportQueue.shared

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ExportBar(queue: queue)
            }
            // Closed without sharing: the files stay, and the bar offers them again.
            .sheet(isPresented: $queue.presenting) {
                if let ready = queue.ready {
                    if ready.to == .files {
                        FilesExporter(urls: ready.files, completed: queue.finishReady)
                            .ignoresSafeArea()
                    } else {
                        ShareSheet(urls: ready.files, completed: queue.finishReady)
                            .presentationDetents([.medium, .large])
                    }
                }
            }
    }
}

/// The Files picker for exported files (copies them where the owner picks).
struct FilesExporter: UIViewControllerRepresentable {
    let urls: [URL]
    let completed: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(completed: completed) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completed: (Bool) -> Void
        init(completed: @escaping (Bool) -> Void) { self.completed = completed }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { completed(true) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completed(false) }
    }
}
