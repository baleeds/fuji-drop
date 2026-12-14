import LightsmithKit
import SwiftUI

// MARK: - In the editor

/// Presets, beside Auto in the editor's panel: a click lists them, for the photo open. It
/// watches neither the editor nor the presets: the panel redraws on every slider move.
struct PresetsButton: View {
    let presets: PresetsModel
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
    @ObservedObject var presets: PresetsModel
    /// Watched for a paste under way, which a preset waits for.
    @ObservedObject private var paste: PasteModel
    let editor: MacEditorModel
    let close: () -> Void
    @State private var hovered: UUID?

    init(presets: PresetsModel, editor: MacEditorModel, close: @escaping () -> Void) {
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
                presets.paste.apply(preset, onto: [photo])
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
            .help(preset.isReadOnly ? "Made by a newer version of Lightsmith: it can be applied and deleted here, not edited." : groups)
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
    private func later(_ action: @escaping @MainActor (PresetsModel) -> Void) {
        close()
        presets.afterClosing(action)
    }
}

// MARK: - The sheet

/// A new preset (from a photo) or one being edited: its name, then Off · Fixed · Auto per
/// group, as in the paste sheet. Editing changes the name and what it applies, never its values.
private struct PresetSheet: View {
    let request: PresetsModel.SheetRequest
    let presets: PresetsModel
    @State private var name: String
    @State private var choices: PasteChoices
    @Environment(\.dismiss) private var dismiss

    init(request: PresetsModel.SheetRequest, presets: PresetsModel) {
        self.request = request
        self.presets = presets
        _name = State(initialValue: request.startName)
        _choices = State(initialValue: request.startChoices)
    }

    var body: some View {
        let edit = request.edit
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                switch request {
                case .new(let clip):
                    Text("New Preset from \(clip.name)").font(.headline)
                    Text("Choose what it applies and how. Clicking the preset applies exactly this.").foregroundStyle(.secondary)
                case .edit:
                    Text("Edit Preset").font(.headline)
                    Text(request.madeNote ?? "").foregroundStyle(.secondary)
                }
            }
            TextField("Name", text: $name, prompt: Text("Name"))
                .textFieldStyle(.roundedBorder)
            GroupModesGrid(edit: edit, choices: $choices)
            if let note = request.autoOffNote { SheetNote(text: note) }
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
                Button(request.preset == nil ? "Create" : "Save") {
                    presets.save(request, name: name, choices: choices)
                    dismiss()
                }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680)
    }
}

// MARK: - The sheet's host

extension View {
    /// The preset sheet, Delete's confirmation and failures, over the Library.
    func presetSheet(_ presets: PresetsModel) -> some View {
        modifier(PresetSheetHost(presets: presets))
    }
}

private struct PresetSheetHost: ViewModifier {
    @ObservedObject var presets: PresetsModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $presets.sheet) { request in PresetSheet(request: request, presets: presets) }
            .presetDeleteConfirmation(presets)
            .failureAlert($presets.failure)
    }
}
