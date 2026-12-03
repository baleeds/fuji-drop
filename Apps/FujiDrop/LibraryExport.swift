import FujiDropKit
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Exports from the Keepers library (docs/KEEPERS-LIBRARY-PLAN.md, "Export"): renders each
/// variant as the export sheet asked, one at a time in the background, with a bar like the
/// SaveBar so the screen can be left. Photos saves (and records) each as it goes; Share and
/// Files collect the files and open the share sheet or the Files picker at the end.
@MainActor
final class LibraryExportQueue: ObservableObject {
    static let shared = LibraryExportQueue()

    enum To: String, CaseIterable, Identifiable {
        case photos, share, files
        var id: String { rawValue }
        var title: String {
            switch self {
            case .photos: return "Photos"
            case .share: return "Share…"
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

    /// One variant to export.
    struct Job: Equatable {
        let key: String
        let variant: UUID
        /// Part of the file name after the keeper's ("B&W"), for all-variants exports.
        var suffix: String?
        /// A Photos asset made by an earlier export on this iPhone, deleted once this one is saved.
        var replacing: String?
    }

    struct Failure: Equatable {
        let name: String
        let reason: String
    }

    struct Progress: Equatable {
        enum Phase: Equatable { case running, done, partial, stopped }
        var phase = Phase.running
        var to: To
        var total: Int
        var done = 0
        /// The keeper being exported, for the bar's thumbnail.
        var current: LibraryPicture?
        /// "Getting the original · 40 %" while downloading.
        var status: String?
        var failures: [Failure] = []

        var exported: Int { done - failures.count }
        var position: Int { min(done + 1, total) }

        static func == (a: Progress, b: Progress) -> Bool {
            a.phase == b.phase && a.to == b.to && a.total == b.total && a.done == b.done
                && a.current?.version == b.current?.version && a.status == b.status && a.failures == b.failures
        }
    }

    /// Rendered files waiting for the share sheet or the Files picker.
    struct Ready: Identifiable {
        let id = UUID()
        let to: To
        let files: [URL]
        /// What to record once they're shared or saved.
        let exported: [Job]
        let preset: ExportPreset
        let folder: URL
    }

    @Published private(set) var progress: Progress?
    @Published var ready: Ready?
    private var jobs: [Job] = []
    private var preset = ExportPreset.standard
    private var failedJobs: [Job] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    var isRunning: Bool { progress?.phase == .running }

    /// Starts an export (one run at a time: the sheet isn't offered while one runs).
    func start(_ jobs: [Job], to: To, preset: ExportPreset) {
        guard !isRunning, !jobs.isEmpty else { return }
        discardReady()
        self.jobs = jobs
        self.preset = preset
        failedJobs = []
        progress = Progress(to: to, total: jobs.count)
        generation += 1
        let run = generation
        worker = Task { await self.run(run, to: to, preset: preset) }
    }

    /// Stops after the current one.
    func cancel() {
        generation += 1
        worker?.cancel()
        worker = nil
        if progress?.phase == .running { progress?.phase = .stopped; progress?.status = nil }
    }

    func retryFailed() {
        guard let to = progress?.to else { return }
        let again = failedJobs
        progress = nil
        start(again, to: to, preset: preset)
    }

    func dismiss() {
        guard !isRunning else { return }
        progress = nil
    }

    /// The share sheet or Files picker closed: record what went out, remove the files.
    func finishReady(_ ready: Ready, completed: Bool) {
        if completed {
            Task {
                for job in ready.exported {
                    try? await LibraryExporting.record(job.key, variant: job.variant,
                                                       destination: ready.to.destination, preset: ready.preset)
                }
            }
        }
        try? FileManager.default.removeItem(at: ready.folder)
        if self.ready?.id == ready.id { self.ready = nil }
        if progress?.phase != .running { progress = nil }
    }

    /// Opens the share sheet or Files picker again for the files waiting (it was closed, or
    /// another sheet was open).
    func presentAgain() {
        guard let r = ready else { return }
        ready = Ready(to: r.to, files: r.files, exported: r.exported, preset: r.preset, folder: r.folder)
    }

    private func discardReady() {
        if let ready { try? FileManager.default.removeItem(at: ready.folder) }
        ready = nil
    }

    // MARK: Work

    private func run(_ run: Int, to: To, preset: ExportPreset) async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Export-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [URL] = []
        var exported: [Job] = []
        var replaced: [String] = []
        var names = Set<String>()
        for job in jobs {
            guard !Task.isCancelled, generation == run else { break }
            let name = await displayName(job)
            progress?.current = await picture(job)
            progress?.status = nil
            do {
                let made = try await export(job, to: to, preset: preset, into: folder, names: &names)
                guard generation == run else { break }
                switch to {
                case .photos:
                    if let old = job.replacing { replaced.append(old) }
                    // Each Photos export is its own temporary pair; done with it now.
                    for file in made { try? FileManager.default.removeItem(at: file) }
                case .share, .files:
                    files += made
                    exported.append(job)
                }
            } catch {
                guard generation == run else { break }
                progress?.failures.append(Failure(name: name, reason: error.localizedDescription))
                failedJobs.append(job)
            }
            progress?.done += 1
        }
        let current = generation == run
        if current {
            progress?.current = nil
            progress?.status = nil
            if progress?.phase == .running {
                progress?.phase = (progress?.failures.isEmpty ?? true) ? .done : .partial
            }
            worker = nil
        }
        // Replaced: the old Photos assets go once the new ones are in (one confirmation).
        if !replaced.isEmpty { _ = await PhotoSaver.delete(assetIDs: replaced) }
        if current, !files.isEmpty {
            ready = Ready(to: to, files: files, exported: exported, preset: preset, folder: folder)
        } else {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Renders one variant into `folder`; to Photos, saves it there and records it. Returns
    /// the files made (the picture, then the RAW when included).
    private func export(_ job: Job, to: To, preset: ExportPreset, into folder: URL,
                        names: inout Set<String>) async throws -> [URL] {
        guard let library = AppLibrary.shared.library, let item = await library.item(job.key),
              let variant = await library.variant(job.variant, of: job.key), !variant.deleted
        else { throw LibraryExporting.ExportError.notInLibrary }
        // No original to render from: the variant's preview, at its size.
        switch await library.originalStatus(of: job.key) {
        case .missing, .notArrivedYet:
            let base = unique([item.name, job.suffix].compactMap { $0 }.joined(separator: " "), in: &names)
            let picture = folder.appendingPathComponent(base).appendingPathExtension(preset.fileExtension)
            let preview = await library.previewURL(for: VariantRef(key: job.key, id: job.variant))
            try await Self.convert(preview, to: picture, preset: preset)
            if to == .photos {
                let assetID = try await PhotoSaver.savePair(jpeg: picture, raw: nil, creationDate: item.captureDate)
                try await LibraryExporting.record(job.key, variant: job.variant,
                                                  destination: .photos(localIdentifier: assetID), preset: preset)
            }
            return [picture]
        default:
            break
        }
        let original = try await AppLibrary.shared.originalFile(for: job.key) { fraction in
            Task { @MainActor in
                LibraryExportQueue.shared.progress?.status = fraction < 1 ? "Getting the original · \(Int(fraction * 100)) %" : nil
            }
        }
        progress?.status = nil
        let base = unique([item.name, job.suffix].compactMap { $0 }.joined(separator: " "), in: &names)
        let picture = folder.appendingPathComponent(base).appendingPathExtension(preset.fileExtension)
        let settings = variant.isUnedited ? nil : variant.settings
        try await Background.raw { () -> Result<Void, Error> in
            Result { try RecipeRender.write(original: original, settings: settings, to: picture, preset: preset) }
        }.get()
        var made = [picture]
        if preset.includeRAW {
            // Named after the keeper, as Photos and the share sheet show the file's name.
            let raw = folder.appendingPathComponent(base).appendingPathExtension(original.pathExtension)
            try FileManager.default.linkOrCopy(original, to: raw)
            made.append(raw)
        }
        if to == .photos {
            let assetID = try await PhotoSaver.savePair(jpeg: picture, raw: preset.includeRAW ? made[1] : nil,
                                                        creationDate: item.captureDate, rawIsEditingBase: false)
            try await LibraryExporting.record(job.key, variant: job.variant,
                                              destination: .photos(localIdentifier: assetID), preset: preset)
        }
        return made
    }

    /// The preview as the preset's format (its own size; no location, which previews don't carry).
    private static func convert(_ preview: URL, to out: URL, preset: ExportPreset) async throws {
        let ok = await Background.decode { () -> Bool in
            guard let source = CGImageSourceCreateWithURL(preview as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
            let type = preset.format == .heic ? UTType.heic : UTType.jpeg
            guard let dest = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil) else { return false }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: preset.compression] as CFDictionary)
            return CGImageDestinationFinalize(dest)
        }
        guard ok else { throw LibraryExporting.ExportError.originalMissing }
    }

    /// `name`, or "name 2", "name 3"… if a file in this export already has it.
    private func unique(_ name: String, in names: inout Set<String>) -> String {
        var candidate = name
        var n = 2
        while names.contains(candidate) {
            candidate = "\(name) \(n)"
            n += 1
        }
        names.insert(candidate)
        return candidate
    }

    private func displayName(_ job: Job) async -> String {
        let name = await AppLibrary.shared.library?.item(job.key)?.name ?? CullingModel.Shot.name(fromKey: job.key)
        return [name, job.suffix].compactMap { $0 }.joined(separator: " ")
    }

    private func picture(_ job: Job) async -> LibraryPicture? {
        guard let library = AppLibrary.shared.library, let variant = await library.variant(job.variant, of: job.key)
        else { return nil }
        let url = await library.previewURL(for: VariantRef(key: job.key, id: job.variant))
        return LibraryPicture(key: job.key, variant: job.variant, url: url,
                              version: "\(job.variant.uuidString)|\(variant.modified.date.timeIntervalSince1970)")
    }
}

// MARK: - Bar

/// At the bottom of every screen while the library exports: progress, the keeper being
/// exported, stop; then done (hides itself), failures with Retry, or Share/Save for files
/// waiting for the share sheet or Files.
struct ExportBar: View {
    @ObservedObject var queue: LibraryExportQueue
    @Environment(\.openURL) private var openURL
    @State private var image: UIImage?

    var body: some View {
        if let p = queue.progress {
            HStack(spacing: 12) {
                thumbnail(p)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title(p)).font(.subheadline.weight(.semibold))
                    detail(p)
                }
                Spacer(minLength: 0)
                actions(p)
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .animation(.default, value: p)
            .task(id: p.current?.version) {
                guard let current = p.current else { return }
                if let loaded = await LibraryImageLoader.load(current, pixels: 120) { image = loaded }
            }
            // A clean run to Photos hides itself; failures and files waiting stay.
            .task(id: p.phase) {
                guard p.phase == .done, queue.ready == nil else { return }
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, queue.ready == nil { queue.dismiss() }
            }
        }
    }

    private func thumbnail(_ p: LibraryExportQueue.Progress) -> some View {
        Group {
            if p.phase == .running, let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                let (symbol, color) = icon(p.phase)
                Image(systemName: symbol).font(.title3).foregroundStyle(color)
            }
        }
        .frame(width: 40, height: 40)
        .background(Color(white: 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func title(_ p: LibraryExportQueue.Progress) -> String {
        switch p.phase {
        case .running: return "Exporting \(p.position) of \(p.total)"
        case .done:
            if let ready = queue.ready {
                return ready.files.count == 1 ? "1 file ready" : "\(ready.files.count) files ready"
            }
            switch p.to {
            case .photos: return p.exported == 1 ? "Exported to Photos" : "Exported \(p.exported) to Photos"
            case .share: return "Shared"
            case .files: return "Saved to Files"
            }
        case .partial: return "Exported \(p.exported) · \(p.failures.count) failed"
        case .stopped: return "Stopped · exported \(p.exported) of \(p.total)"
        }
    }

    @ViewBuilder private func detail(_ p: LibraryExportQueue.Progress) -> some View {
        switch p.phase {
        case .running:
            ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
            if let status = p.status { Text(status).font(.caption).foregroundStyle(.secondary) }
        case .partial:
            Text(p.failures.map { "\($0.name): \($0.reason)" }.joined(separator: "\n"))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        case .done, .stopped:
            EmptyView()
        }
    }

    @ViewBuilder private func actions(_ p: LibraryExportQueue.Progress) -> some View {
        switch p.phase {
        case .running:
            Button("Stop", systemImage: "xmark", action: queue.cancel).labelStyle(.iconOnly)
        case .done, .partial, .stopped:
            if let ready = queue.ready {
                Button(ready.to == .files ? "Save…" : "Share…", action: queue.presentAgain)
                .buttonStyle(.bordered)
            } else if p.phase == .done, p.to == .photos {
                Button("Open") { openURL(URL(string: "photos-redirect://")!) }.buttonStyle(.bordered)
            }
            if p.phase == .partial, queue.ready == nil {
                Button("Retry", action: queue.retryFailed).buttonStyle(.bordered)
            }
            Button("Close", systemImage: "xmark") {
                if let ready = queue.ready { queue.finishReady(ready, completed: false) }
                queue.dismiss()
            }
            .labelStyle(.iconOnly)
        }
    }

    private func icon(_ phase: LibraryExportQueue.Progress.Phase) -> (String, Color) {
        switch phase {
        case .running: return ("square.and.arrow.up", .secondary)
        case .done: return ("checkmark.circle.fill", .green)
        case .partial: return ("exclamationmark.triangle.fill", .orange)
        case .stopped: return ("stop.circle", .secondary)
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
    /// Set when the sheet reports back, so dismissing it afterwards doesn't count as cancelled.
    @State private var answered: UUID?

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ExportBar(queue: queue)
            }
            .sheet(item: presented, onDismiss: dismissed) { ready in
                Group {
                    if ready.to == .files {
                        FilesExporter(urls: ready.files) { done in finish(ready, done) }
                            .ignoresSafeArea()
                    } else {
                        ShareSheet(urls: ready.files) { done in finish(ready, done) }
                            .presentationDetents([.medium, .large])
                    }
                }
            }
    }

    /// Shown while files wait, until the sheet answers.
    private var presented: Binding<LibraryExportQueue.Ready?> {
        Binding(get: { queue.ready.flatMap { $0.id == answered ? nil : $0 } },
                set: { if $0 == nil, let ready = queue.ready, ready.id != answered { answered = ready.id } })
    }

    private func finish(_ ready: LibraryExportQueue.Ready, _ done: Bool) {
        answered = ready.id
        if done { queue.finishReady(ready, completed: true) }
    }

    /// Closed without sharing: the files stay, and the bar offers Share… again.
    private func dismissed() {}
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
