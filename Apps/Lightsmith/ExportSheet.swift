import LightsmithKit
import SwiftUI

/// The export sheet (docs/KEEPERS-LIBRARY-PLAN.md, "Export"): where to, size, format, RAW,
/// location and which variants, for one keeper from the viewer or a selection. Remembers the
/// last settings on this iPhone. The export itself runs in `LibraryExportQueue`, with a bar.
struct ExportSheet: View {
    let keys: [String]
    /// The variant shown in the viewer, for one keeper; nil for a selection.
    let variant: UUID?
    /// The export started (not called when the sheet is cancelled).
    var onExport: () -> Void = {}
    @ObservedObject private var queue = LibraryExportQueue.shared
    @Environment(\.dismiss) private var dismiss
    @State private var to = LibraryExportQueue.To.lastUsed
    @State private var preset = ExportPreset.lastUsed()
    @State private var allVariants = false
    @State private var replace = false
    @State private var showMore = false
    @State private var choices: Choices?

    init(keys: [String], variant: UUID? = nil, onExport: @escaping () -> Void = {}) {
        self.keys = keys
        self.variant = variant
        self.onExport = onExport
    }

    /// The jobs for each choice of Which, and the earlier Photos exports from this iPhone.
    struct Choices {
        /// The variant shown (one keeper), or each keeper's main variant.
        var shown: [LibraryExportQueue.Job] = []
        var all: [LibraryExportQueue.Job] = []
        /// Variant → the Photos asset its last export from this iPhone made.
        var inPhotos: [UUID: String] = [:]
        /// Keepers whose original can't be had: they export their preview.
        var previewOnly = 0
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("To", selection: $to) {
                        ForEach(LibraryExportQueue.To.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                Section {
                    Picker("Size", selection: size) {
                        ForEach([nil, 4096, 2048] as [Int?], id: \.self) { edge in
                            Text(ExportPreset(longEdge: edge).sizeTitle).tag(edge ?? 0)
                        }
                    }
                    Picker("Format", selection: $preset.format) {
                        ForEach([ExportPreset.Format.jpeg, .heic], id: \.self) { Text($0.title).tag($0) }
                    }
                    Toggle("Include RAW", isOn: $preset.includeRAW)
                    Toggle("Location", isOn: $preset.includeLocation)
                } footer: {
                    Text(rawNote)
                }
                if let choices, choices.all.count > choices.shown.count {
                    Section {
                        Picker("Which", selection: $allVariants) {
                            Text(variant != nil ? "This variant" : "Main variants").tag(false)
                            Text("All variants (\(choices.all.count))").tag(true)
                        }
                    }
                }
                if to == .photos, inPhotosCount > 0 {
                    Section {
                        Picker(inPhotosCount == 1 ? "Already in Photos" : "\(inPhotosCount) already in Photos",
                               selection: $replace) {
                            Text("Add as new").tag(false)
                            Text("Replace").tag(true)
                        }
                    } footer: {
                        Text("Replace deletes the photo this iPhone exported before (iOS asks first). Google Photos keeps its own copy either way.")
                    }
                }
                Section {
                    DisclosureGroup("More", isExpanded: $showMore) {
                        Picker("Quality", selection: $preset.quality) {
                            Text("High").tag(ExportPreset.Quality.high)
                            Text("Standard").tag(ExportPreset.Quality.standard)
                        }
                    }
                }
                if let choices, choices.previewOnly > 0 {
                    let size = "preview size (\(LibraryKeeping.previewPixels) px)"
                    Text(keys.count == 1 ? "The original isn't available, so this exports at \(size)."
                         : "\(choices.previewOnly) without their original export at \(size).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if queue.isRunning {
                    Text("An export is under way. Start this one when it's done.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(keys.count == 1 ? "Export" : "Export \(keys.count) photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export", action: export)
                        .disabled(jobs.isEmpty || queue.isRunning)
                }
            }
            .task { choices = await Self.choices(keys: keys, shown: variant) }
        }
    }

    private var size: Binding<Int> {
        Binding(get: { preset.longEdge ?? 0 }, set: { preset.longEdge = $0 == 0 ? nil : $0 })
    }

    private var rawNote: String {
        guard preset.includeRAW else { return "" }
        return to == .photos ? "Photos gets one RAW+\(preset.format.title) photo." : "The RAW goes along as a second file."
    }

    private var jobs: [LibraryExportQueue.Job] {
        guard let choices else { return [] }
        let picked = allVariants ? choices.all : choices.shown
        guard to == .photos, replace else { return picked }
        return picked.map { job in
            var job = job
            job.replacing = choices.inPhotos[job.variant]
            return job
        }
    }

    private var inPhotosCount: Int {
        guard let choices else { return 0 }
        return jobs.filter { choices.inPhotos[$0.variant] != nil }.count
    }

    private func export() {
        preset.remember()
        to.remember()
        queue.start(jobs, to: to, preset: preset)
        onExport()
        dismiss()
    }

    private static func choices(keys: [String], shown: UUID?) async -> Choices {
        guard let library = AppLibrary.shared.library else { return Choices() }
        var choices = Choices()
        for key in keys {
            guard let main = await library.mainVariant(of: key) else { continue }
            let variants = await library.variants(of: key)
            if await !library.originalStatus(of: key).isAvailable { choices.previewOnly += 1 }
            let shownID = shown.flatMap { id in variants.contains { $0.id == id } ? id : nil } ?? main.id
            choices.shown.append(.init(key: key, variant: shownID))
            for v in variants {
                // The main variant keeps the keeper's name; the others add theirs.
                choices.all.append(.init(key: key, variant: v.id, suffix: v.id == main.id ? nil : v.name))
                let mine = v.exports.last {
                    if case .photos(let id) = $0.destination { return !id.isEmpty && $0.device.id == library.device.id }
                    return false
                }
                if case .photos(let id)? = mine?.destination { choices.inPhotos[v.id] = id }
            }
        }
        return choices
    }
}
