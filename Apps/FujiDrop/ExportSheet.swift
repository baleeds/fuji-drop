import FujiDropKit
import SwiftUI

/// The export sheet (docs/KEEPERS-LIBRARY-PLAN.md, "Export"): where to, size, format, RAW,
/// location and which variants, for one keeper from the viewer or a selection. Remembers the
/// last settings on this iPhone. The export itself runs in `LibraryExportQueue`, with a bar.
struct ExportSheet: View {
    let keys: [String]
    /// The variant shown in the viewer, for one keeper; nil for a selection.
    let variant: UUID?
    @ObservedObject private var queue = LibraryExportQueue.shared
    @Environment(\.dismiss) private var dismiss
    @State private var to = LibraryExportQueue.To.lastUsed
    @State private var preset = ExportPreset.lastUsed()
    @State private var which = Which.main
    @State private var replace = false
    @State private var showMore = false
    @State private var choices: Choices?

    init(keys: [String], variant: UUID? = nil) {
        self.keys = keys
        self.variant = variant
        _which = State(initialValue: variant == nil ? .main : .this)
    }

    enum Which: Hashable { case this, main, all }

    /// The jobs for each choice of Which, and the earlier Photos exports from this iPhone.
    struct Choices {
        var this: [LibraryExportQueue.Job] = []
        var main: [LibraryExportQueue.Job] = []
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
                        Text("Full size").tag(0)
                        Text("4096 px").tag(4096)
                        Text("2048 px").tag(2048)
                    }
                    Picker("Format", selection: $preset.format) {
                        Text("JPEG").tag(ExportPreset.Format.jpeg)
                        Text("HEIC").tag(ExportPreset.Format.heic)
                    }
                    Toggle("Include RAW", isOn: $preset.includeRAW)
                    Toggle("Location", isOn: $preset.includeLocation)
                } footer: {
                    Text(rawNote)
                }
                if let choices, whichOffered(choices) {
                    Section {
                        Picker("Which", selection: $which) {
                            if variant != nil {
                                Text("This variant").tag(Which.this)
                            } else {
                                Text("Main variants").tag(Which.main)
                            }
                            Text("All variants (\(choices.all.count))").tag(Which.all)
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
                    Text(keys.count == 1 ? "The original isn't available, so this exports at preview size (1920 px)."
                         : "\(choices.previewOnly) without their original export at preview size (1920 px).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if queue.isRunning {
                    Text("An export is under way. Start this one when it's done.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(keys.count == 1 ? "Export" : "Export \(keys.count) keepers")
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
        let format = preset.format == .heic ? "HEIC" : "JPEG"
        return to == .photos ? "Photos gets one RAW+\(format) photo." : "The RAW goes along as a second file."
    }

    private func whichOffered(_ choices: Choices) -> Bool {
        choices.all.count > (variant != nil ? choices.this.count : choices.main.count)
    }

    private var jobs: [LibraryExportQueue.Job] {
        guard let choices else { return [] }
        let picked: [LibraryExportQueue.Job]
        switch which {
        case .this: picked = choices.this
        case .main: picked = choices.main
        case .all: picked = choices.all
        }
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
        dismiss()
    }

    private static func choices(keys: [String], shown: UUID?) async -> Choices {
        guard let library = AppLibrary.shared.library else { return Choices() }
        var choices = Choices()
        for key in keys {
            guard let main = await library.mainVariant(of: key) else { continue }
            let variants = await library.variants(of: key)
            switch await library.originalStatus(of: key) {
            case .missing, .notArrivedYet: choices.previewOnly += 1
            default: break
            }
            choices.main.append(.init(key: key, variant: main.id))
            if let shown, variants.contains(where: { $0.id == shown }) {
                choices.this.append(.init(key: key, variant: shown))
            }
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
