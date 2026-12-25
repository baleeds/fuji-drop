import AppKit
import Combine
import LightsmithKit
import SwiftUI

/// Exports from the Library on the Mac: the kit's runner (`LibraryExportRunner`) renders each
/// variant in the background, to a folder or to Photos, each recorded on its variant (✓, or ●
/// once it changes). Progress shows in the Library's footer.
@MainActor
final class MacExportQueue: ObservableObject {
    enum To: String, CaseIterable, Identifiable {
        case folder, photos
        var id: String { rawValue }
        var title: String { self == .folder ? "Folder" : "Photos" }
    }

    let runner: LibraryExportRunner
    /// Where the last run went, and the folder of a folder export (Show in Finder).
    @Published private(set) var to = To.folder
    @Published private(set) var folder: URL?
    private var following: AnyCancellable?

    init(session: LibrarySession) {
        runner = LibraryExportRunner(session: session)
        // The footer and toolbar follow the run through this queue.
        following = runner.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var progress: LibraryExportRunner.Progress? { runner.progress }
    var isRunning: Bool { runner.isRunning }

    // MARK: Remembered choices

    private static let presetKey = "mac.export.preset", toKey = "mac.export.to", folderKey = "mac.export.folder"

    static var lastPreset: ExportPreset {
        get {
            UserDefaults.standard.data(forKey: presetKey).flatMap { try? JSONDecoder().decode(ExportPreset.self, from: $0) }
                ?? .standard
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: presetKey) }
    }

    static var lastTo: To {
        get { To(rawValue: UserDefaults.standard.string(forKey: toKey) ?? "") ?? .folder }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: toKey) }
    }

    static var lastFolder: URL? {
        get { UserDefaults.standard.url(forKey: folderKey) }
        set { UserDefaults.standard.set(newValue, forKey: folderKey) }
    }

    // MARK: Running

    /// Exports `jobs`. For a folder, `folder` is where (picked in the open panel, so the
    /// sandbox lets Lightsmith write there while it runs); Photos takes files from a temporary
    /// folder.
    func start(_ jobs: [LibraryExportRunner.Job], to: To, folder: URL?, preset: ExportPreset) {
        guard !isRunning, !jobs.isEmpty else { return }
        self.to = to
        self.folder = folder
        let scoped = folder?.startAccessingSecurityScopedResource() ?? false
        // Photos takes each pair from a temporary folder.
        let temp = to == .photos || folder == nil ? LibraryExportRunner.temporaryFolder() : nil
        guard let into = temp ?? folder else { return }
        runner.start(jobs, preset: preset, into: into, deliver: { files in
            to == .folder ? .files : try await files.saveToPhotos()
        }, finished: { _ in
            if scoped { folder?.stopAccessingSecurityScopedResource() }
            if let temp { try? FileManager.default.removeItem(at: temp) }
        })
    }

    func cancel() { runner.cancel() }
    func dismiss() { runner.dismiss() }
}

// MARK: - Sheet

/// Export… : where (a folder or Photos), the size, the format, and whether the RAW and the
/// location go too. Remembers the last choices.
struct ExportSheet: View {
    let targets: [LibraryExportRunner.Job]
    @ObservedObject var queue: MacExportQueue
    @ObservedObject var model: MacLibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var to = MacExportQueue.lastTo
    @State private var preset = MacExportQueue.lastPreset

    private static let sizes: [(String, Int?)] = [("Full size", nil), ("4096 px", 4096), ("2048 px", 2048),
                                                  ("Preview size (\(LibraryKeeping.previewPixels) px)", LibraryKeeping.previewPixels)]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(targets.count == 1 ? "Export \(name(targets[0]))" : "Export \(targets.count) Photos").font(.headline)
            Form {
                Picker("To", selection: $to) {
                    ForEach(MacExportQueue.To.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Size", selection: $preset.longEdge) {
                    ForEach(Self.sizes, id: \.0) { Text($0.0).tag($0.1) }
                }
                Picker("Format", selection: $preset.format) {
                    Text("JPEG").tag(ExportPreset.Format.jpeg)
                    Text("HEIC").tag(ExportPreset.Format.heic)
                }
                Picker("Quality", selection: $preset.quality) {
                    Text("High").tag(ExportPreset.Quality.high)
                    Text("Standard").tag(ExportPreset.Quality.standard)
                }
                Toggle(to == .photos ? "Include the RAW (as RAW+JPEG in Photos)" : "Include the RAW file", isOn: $preset.includeRAW)
                Toggle("Include location", isOn: $preset.includeLocation)
            }
            if missingOriginals > 0 {
                Text("\(missingOriginals) \(missingOriginals == 1 ? "has" : "have") no original here: exported from the preview, at preview size.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(to == .folder ? "Choose Folder…" : "Export") { start() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func name(_ target: LibraryExportRunner.Job) -> String {
        model.listing.libraryPhotos[target.key]?.name ?? "Photo"
    }

    private var missingOriginals: Int {
        targets.filter { model.listing.libraryPhotos[$0.key].map { !$0.originalStatus.isAvailable } ?? false }.count
    }

    private func start() {
        var folder: URL?
        if to == .folder {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            panel.directoryURL = MacExportQueue.lastFolder
            guard panel.runModal() == .OK, let url = panel.url else { return }
            folder = url
            MacExportQueue.lastFolder = url
        }
        MacExportQueue.lastTo = to
        MacExportQueue.lastPreset = preset
        queue.start(targets, to: to, folder: folder, preset: preset)
        dismiss()
    }
}

/// The export in the footer (`ActivityFooterItem`): "Exporting 3 of 12 · DSCF2731" with Stop,
/// then what was exported, failures, Show in Finder.
struct ExportFooterItem: View {
    @ObservedObject var queue: MacExportQueue
    let progress: LibraryExportRunner.Progress

    var body: some View {
        ActivityFooterItem(activity: activity)
    }

    private var activity: Activity {
        let p = progress
        if p.phase == .running {
            return Activity(title: "Exporting \(p.position) of \(p.total)" + (p.currentName.map { " · \($0)" } ?? ""),
                            outcome: .running, progress: .init(done: p.done, total: p.total), detail: p.status,
                            symbol: "square.and.arrow.up", actions: [.stop(queue.cancel)])
        }
        var actions: [Activity.Action] = []
        if queue.to == .folder, let folder = queue.folder {
            actions.append(Activity.Action(title: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) })
        }
        actions.append(.close(queue.dismiss))
        return .finished((p.phase == .stopped ? "Stopped · " : "") + "Exported \(p.exported) of \(p.total)",
                         stopped: p.phase == .stopped, failures: p.failures.map { "\($0.name): \($0.reason)" }, actions: actions)
    }
}
