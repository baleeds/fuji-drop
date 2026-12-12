import Combine
import FujiDropKit
import SwiftUI

/// Presets on the Mac (docs/PRESETS-PLAN.md, B6). A preset is made from a photo: its name and
/// Off · Fixed · Auto per group are chosen then, and clicking it applies exactly that, with no
/// sheet. In the editor, Presets beside Auto lists them for the photo open; in the grid and the
/// viewer, Apply Preset applies one to the selection or the photo shown. Applying is a paste
/// (`MacPasteModel.apply`): the footer's progress and one Undo for every photo. Presets sync
/// (B5): made, changed or deleted here, they are on every device.
@MainActor
final class MacPresetsModel: ObservableObject {
    /// The sheet: a new preset from a photo's edit, or one to edit.
    enum SheetRequest: Identifiable {
        case new(MacPasteModel.Clip)
        case edit(Preset)

        var id: String {
            switch self {
            case .new(let clip): return "new-\(clip.name)"
            case .edit(let preset): return preset.id.uuidString
            }
        }

        /// The edit the preset applies.
        var edit: CopiedEdit {
            switch self {
            case .new(let clip): return clip.edit
            case .edit(let preset): return preset.edit
            }
        }

        /// The preset being edited; nil for a new one.
        var preset: Preset? {
            if case .edit(let preset) = self { return preset }
            return nil
        }
    }

    /// Every preset, by name.
    @Published private(set) var presets: [Preset] = []
    @Published var sheet: SheetRequest?
    /// A preset waiting for Delete to be confirmed.
    @Published var confirmDelete: Preset?
    /// Something that couldn't be done, shown once.
    @Published var failure: String?
    /// A photo's edit being read for a new preset.
    @Published private(set) var reading = false

    let session: LibrarySession
    let paste: MacPasteModel
    private var watching: AnyCancellable?

    init(session: LibrarySession, paste: MacPasteModel) {
        self.session = session
        self.paste = paste
        // When the library opens, and after a sync brings presets changed elsewhere; changes
        // made here reload themselves.
        watching = session.$library.map { _ in () }.merge(with: session.$presetsRevision.map { _ in () })
            .sink { [weak self] in Task { await self?.reload() } }
    }

    private func reload() async {
        let new = await session.library?.presets() ?? []
        if new != presets { presets = new }
    }

    /// Applies `preset` to `targets` (their main variants), as a paste.
    func apply(_ preset: Preset, onto targets: [VariantRef]) {
        paste.apply(preset, onto: targets)
    }

    /// The sheet for a new preset from `ref`'s edit: the editor's as it is, if it's the photo
    /// open; else read from the library (downloading its original if it isn't here).
    func new(from ref: VariantRef) {
        guard !reading, let library = session.library else { return }
        reading = true
        Task {
            defer { reading = false }
            do {
                if let clip = try await paste.read(ref, library: library) { sheet = .new(clip) }
            } catch {
                failure = "Couldn't read the edit for a preset: \(error.localizedDescription)"
            }
        }
    }

    func edit(_ preset: Preset) {
        guard !preset.isReadOnly else { return }
        sheet = .edit(preset)
    }

    func create(name: String, choices: PasteChoices, edit: CopiedEdit) {
        change("make the preset") { try await $0.createPreset(name: name, choices: choices, edit: edit) }
    }

    func update(_ preset: Preset, name: String, choices: PasteChoices) {
        change("save the preset") { try await $0.updatePreset(preset.id, name: name, choices: choices) }
    }

    func delete(_ preset: Preset) {
        change("delete the preset") { try await $0.deletePreset(preset.id) }
    }

    private func change<T>(_ what: String, _ body: @escaping (KeepersLibrary) async throws -> T) {
        guard let library = session.library else { return }
        Task {
            do { _ = try await body(library) } catch { failure = "Couldn't \(what): \(error.localizedDescription)" }
            await reload()
        }
    }

    /// After whatever asked for it (a popover or a sheet) has closed: a sheet or a dialog
    /// opened while another is still going doesn't show.
    func afterClosing(_ action: @escaping @MainActor (MacPresetsModel) -> Void) {
        DispatchQueue.main.async { action(self) }
    }
}

// MARK: - In the editor

/// Presets, beside Auto in the editor's panel: a click lists them, for the photo open. It
/// watches neither the editor nor the presets: the panel redraws on every slider move.
struct PresetsButton: View {
    let presets: MacPresetsModel
    let editor: MacEditorModel
    let disabled: Bool
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: { Label("Presets", systemImage: "square.stack") }
            .help("Apply a preset to this photo, or make one from it")
            .disabled(disabled)
            .popover(isPresented: $showing, arrowEdge: .leading) {
                PresetsList(presets: presets, editor: editor) { showing = false }
            }
    }
}

/// The Presets popover: + makes one from the photo open; clicking one applies it; Edit (on
/// hover, or right-click) changes its name and what it applies.
private struct PresetsList: View {
    @ObservedObject var presets: MacPresetsModel
    /// Watched for a paste under way, which a preset waits for.
    @ObservedObject private var paste: MacPasteModel
    let editor: MacEditorModel
    let close: () -> Void
    @State private var hovered: UUID?

    init(presets: MacPresetsModel, editor: MacEditorModel, close: @escaping () -> Void) {
        self.presets = presets
        paste = presets.paste
        self.editor = editor
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionHeader("Presets", first: true)
                Button { later { if let photo = editor.photo { $0.new(from: photo) } } } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .disabled(editor.photo == nil || presets.reading)
                    .help("New preset from this photo")
            }
            if presets.presets.isEmpty {
                Text("No presets yet. + makes one from this photo: what it applies and how is chosen then.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
            } else {
                let canApply = editor.photo != nil && !paste.isRunning
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(presets.presets) { preset in row(preset, canApply: canApply) }
                    }
                }
                .frame(maxHeight: 360)
            }
            Divider()
            Text("Click to apply to this photo. ⌘Z undoes it.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 280)
    }

    private func row(_ preset: Preset, canApply: Bool) -> some View {
        let groups = preset.groupsLine
        return HStack(alignment: .top, spacing: 4) {
            Button {
                guard let photo = editor.photo else { return }
                presets.apply(preset, onto: [photo])
                close()
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(preset.displayName).fontWeight(.semibold).lineLimit(1)
                    Text(groups).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canApply)
            .help(preset.isReadOnly ? "Made by a newer Keepers: it can be applied and deleted here, not edited." : groups)
            if hovered == preset.id, !preset.isReadOnly {
                Button("Edit") { later { $0.edit(preset) } }.controlSize(.small)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(hovered == preset.id ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .onHover { inside in
            if inside { hovered = preset.id } else if hovered == preset.id { hovered = nil }
        }
        .contextMenu {
            Button("Edit…") { later { $0.edit(preset) } }.disabled(preset.isReadOnly)
            Button("Delete…") { later { $0.confirmDelete = preset } }
        }
    }

    /// Closes the popover first, then opens what it asked for over the window.
    private func later(_ action: @escaping @MainActor (MacPresetsModel) -> Void) {
        close()
        presets.afterClosing(action)
    }
}

// MARK: - The sheet

/// A new preset (from a photo) or one being edited: its name, then Off · Fixed · Auto per
/// group, as in the paste sheet. Editing changes the name and what it applies, never its values.
private struct PresetSheet: View {
    let request: MacPresetsModel.SheetRequest
    let presets: MacPresetsModel
    @State private var name: String
    @State private var choices: PasteChoices
    @Environment(\.dismiss) private var dismiss

    init(request: MacPresetsModel.SheetRequest, presets: MacPresetsModel) {
        self.request = request
        self.presets = presets
        _name = State(initialValue: request.preset?.name ?? "")
        _choices = State(initialValue: request.preset?.choices ?? .defaults)
    }

    var body: some View {
        let edit = request.edit
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                switch request {
                case .new(let clip):
                    Text("New Preset from \(clip.name)").font(.headline)
                    Text("Choose what it applies and how. Clicking the preset applies exactly this.").foregroundStyle(.secondary)
                case .edit(let preset):
                    Text("Edit Preset").font(.headline)
                    Text("Made \(preset.created.formatted(date: .abbreviated, time: .omitted)). Its values stay; change its name and what it applies.")
                        .foregroundStyle(.secondary)
                }
            }
            TextField("Name", text: $name, prompt: Text("Name"))
                .textFieldStyle(.roundedBorder)
            GroupModesGrid(edit: edit, choices: $choices)
            if !edit.hasAuto {
                SheetNote(text: "Auto is off: \(request.preset == nil ? "this photo" : "the photo it was made from") had no Auto to compare with, so those groups apply Fixed.")
            }
            HStack {
                if let preset = request.preset {
                    Button("Delete…") {
                        dismiss()
                        presets.afterClosing { $0.confirmDelete = preset }
                    }
                } else {
                    Text("Syncs to your other devices").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(request.preset == nil ? "Create" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680)
    }

    private func save() {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let preset = request.preset {
            presets.update(preset, name: name, choices: choices)
        } else {
            presets.create(name: name, choices: choices, edit: request.edit)
        }
        dismiss()
    }
}

// MARK: - Menus and the sheet's host


/// Edit Preset: a submenu of every preset (the grid's toolbar, where there's no editor popover
/// to edit from). A newer app's presets are listed but can't be edited.
struct EditPresetMenu: View {
    @ObservedObject var presets: MacPresetsModel

    var body: some View {
        Menu("Edit Preset") {
            ForEach(presets.presets) { preset in
                Button(preset.displayName) { presets.edit(preset) }.disabled(preset.isReadOnly)
            }
        }
        .disabled(presets.presets.isEmpty)
    }
}

extension View {
    /// The preset sheet, Delete's confirmation and failures, over the Library.
    func presetSheet(_ presets: MacPresetsModel) -> some View {
        modifier(PresetSheetHost(presets: presets))
    }
}

private struct PresetSheetHost: ViewModifier {
    @ObservedObject var presets: MacPresetsModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $presets.sheet) { request in PresetSheet(request: request, presets: presets) }
            .confirmationDialog("Delete “\(presets.confirmDelete?.displayName ?? "")”?",
                                isPresented: Binding(get: { presets.confirmDelete != nil }, set: { if !$0 { presets.confirmDelete = nil } }),
                                presenting: presets.confirmDelete) { preset in
                Button("Delete", role: .destructive) { presets.delete(preset) }
            } message: { _ in
                Text("It's deleted on every device. Photos it was applied to keep their edits.")
            }
            .failureAlert($presets.failure)
    }
}
