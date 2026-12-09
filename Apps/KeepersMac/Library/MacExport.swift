import AppKit
import FujiDropKit
import SwiftUI

/// One variant to export.
struct ExportTarget: Hashable {
    let key: String
    let variant: UUID
}

/// Exports from the Library on the Mac: one variant at a time in the background, to a folder
/// or to Photos, each recorded on its variant (✓, or ● once it changes). Progress shows in the
/// Library's footer.
@MainActor
final class MacExportQueue: ObservableObject {
    enum To: String, CaseIterable, Identifiable {
        case folder, photos
        var id: String { rawValue }
        var title: String { self == .folder ? "Folder" : "Photos" }
    }

    struct Progress: Equatable {
        enum Phase: Equatable { case running, done, stopped }
        var phase = Phase.running
        var to: To
        var total: Int
        var done = 0
        var current: String?
        /// "Getting the original · 40 %".
        var status: String?
        var failures: [String] = []
        /// Where a folder export went, to show in Finder.
        var folder: URL?
    }

    @Published private(set) var progress: Progress?
    private var worker: Task<Void, Never>?
    /// Moves on at each start and stop: a stopped run still finishing its file can't touch the
    /// progress of the one after it.
    private var run = 0
    let session: LibrarySession

    init(session: LibrarySession) { self.session = session }

    var isRunning: Bool { progress?.phase == .running }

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

    /// Exports `targets`. For a folder, `folder` is where (picked in the open panel, so the
    /// sandbox lets Keepers write there while it runs).
    func start(_ targets: [ExportTarget], to: To, folder: URL?, preset: ExportPreset) {
        guard !isRunning, !targets.isEmpty, let library = session.library else { return }
        progress = Progress(to: to, total: targets.count, folder: folder)
        run += 1
        let current = run
        worker = Task {
            let scoped = folder?.startAccessingSecurityScopedResource() ?? false
            defer { if scoped { folder?.stopAccessingSecurityScopedResource() } }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Export-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temp) }
            for target in targets {
                guard !Task.isCancelled, run == current else { break }
                let item = await library.item(target.key)
                let name = item?.name ?? target.key
                progress?.current = name
                progress?.status = nil
                do {
                    try await export(target, library: library, to: to, folder: folder ?? temp, temp: temp, preset: preset,
                                     runID: current)
                } catch {
                    if run == current { progress?.failures.append("\(name): \(error.localizedDescription)") }
                }
                guard run == current else { break }
                progress?.done += 1
            }
            // What it exported is recorded either way; the rest belongs to this run only.
            session.changed()
            guard run == current else { return }
            progress?.current = nil
            progress?.status = nil
            if progress?.phase == .running { progress?.phase = .done }
            worker = nil
        }
    }

    func cancel() {
        run += 1
        worker?.cancel()
        worker = nil
        if progress?.phase == .running { progress?.phase = .stopped; progress?.status = nil }
    }

    func dismiss() {
        guard !isRunning else { return }
        progress = nil
    }

    private func export(_ target: ExportTarget, library: KeepersLibrary, to: To, folder: URL, temp: URL,
                        preset: ExportPreset, runID: Int) async throws {
        guard let item = await library.item(target.key), let variant = await library.variant(target.variant, of: target.key),
              !variant.deleted else { throw LibraryOriginalError.notInLibrary }
        let isMain = await library.mainVariant(of: target.key)?.id == variant.id
        let base = isMain ? item.name : "\(item.name) \(variant.name)"
        // Photos takes files from a temporary folder; a folder export writes straight into it.
        let into = to == .photos ? temp : folder
        let picture = Self.free(into.appendingPathComponent(base).appendingPathExtension(preset.fileExtension))
        let preview = await library.previewURL(for: target.variant.ref(target.key))
        var original: URL?
        if await library.originalStatus(of: target.key).isAvailable {
            original = try await session.originalFile(for: target.key) { fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.run == runID else { return }
                    self.progress?.status = fraction < 1 ? "Getting the original · \(Int(fraction * 100)) %" : nil
                }
            }
            if run == runID { progress?.status = nil }
        }
        let masks = await library.masks(for: variant, of: target.key, original: original)
        // Without a brush's or smart selection's pixels the export would quietly leave its mask out.
        guard library.hasDrawn(variant) else { throw KeepersLibrary.BrushesMissing() }
        try await LibraryExportRender.write(variant, original: original, masks: masks, preview: preview, to: picture, preset: preset)
        var raw: URL?
        if preset.includeRAW, let original {
            let link = Self.free(into.appendingPathComponent(picture.deletingPathExtension().lastPathComponent)
                .appendingPathExtension(original.pathExtension))
            try FileManager.default.linkOrCopy(original, to: link)
            raw = link
        }
        let destination: Destination
        switch to {
        case .folder:
            destination = .files
        case .photos:
            let id = try await PhotoSaver.savePair(jpeg: picture, raw: raw, creationDate: item.captureDate, rawIsEditingBase: false)
            destination = .photos(localIdentifier: id)
            try? FileManager.default.removeItem(at: picture)
            if let raw { try? FileManager.default.removeItem(at: raw) }
        }
        try await library.recordExport(of: target.key, variant: target.variant, destination: destination, preset: preset)
    }

    /// `url`, or "name 2.jpg", "name 3.jpg"… when a file is already there (never overwritten).
    private static func free(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let folder = url.deletingLastPathComponent(), name = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var n = 2
        while true {
            let candidate = folder.appendingPathComponent("\(name) \(n)").appendingPathExtension(ext)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}

private extension UUID {
    func ref(_ key: String) -> VariantRef { VariantRef(key: key, id: self) }
}

// MARK: - Sheet

/// Export… : where (a folder or Photos), the size, the format, and whether the RAW and the
/// location go too. Remembers the last choices.
struct ExportSheet: View {
    let targets: [ExportTarget]
    @ObservedObject var queue: MacExportQueue
    @ObservedObject var model: MacLibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var to = MacExportQueue.lastTo
    @State private var preset = MacExportQueue.lastPreset

    private static let sizes: [(String, Int?)] = [("Full size", nil), ("4096 px", 4096), ("2048 px", 2048),
                                                  ("Preview size (\(LibraryKeeping.previewPixels) px)", LibraryKeeping.previewPixels)]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(targets.count == 1 ? "Export \(name(targets[0]))" : "Export \(targets.count) Keepers").font(.headline)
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

    private func name(_ target: ExportTarget) -> String {
        model.listing.keepers[target.key]?.name ?? "Keeper"
    }

    private var missingOriginals: Int {
        targets.filter { model.listing.keepers[$0.key].map { !$0.originalStatus.isAvailable } ?? false }.count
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

/// The export's progress in the footer: "Exporting 3 of 12 · DSCF2731", then done or failures.
struct ExportProgressLine: View {
    @ObservedObject var queue: MacExportQueue
    let progress: MacExportQueue.Progress

    var body: some View {
        HStack(spacing: 8) {
            switch progress.phase {
            case .running:
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                    .frame(width: 80)
                Text("Exporting \(min(progress.done + 1, progress.total)) of \(progress.total)"
                     + (progress.current.map { " · \($0)" } ?? "") + (progress.status.map { " · \($0)" } ?? ""))
                    .lineLimit(1)
                Button("Stop") { queue.cancel() }.buttonStyle(.link)
            case .done, .stopped:
                let exported = progress.done - progress.failures.count
                Text((progress.phase == .stopped ? "Stopped · " : "") + "Exported \(exported) of \(progress.total)")
                if !progress.failures.isEmpty {
                    Text("· \(progress.failures.count) failed").foregroundStyle(.orange)
                        .help(progress.failures.joined(separator: "\n"))
                }
                if progress.to == .folder, let folder = progress.folder {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }.buttonStyle(.link)
                }
                Button("Close") { queue.dismiss() }.buttonStyle(.link)
            }
        }
    }
}
