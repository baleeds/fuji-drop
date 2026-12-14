import LightsmithKit
import SwiftUI

/// The paste's bar (`ActivityBar`), the iPhone's version of the Mac's footer line: a paste's
/// (or preset's, or Auto's) progress with Stop, then what it did with Undo; else what Copy Edit
/// copied. Its wording is shared (`PasteModel.activity`). Watches the status (each photo pasted
/// redraws only the bar) and the model, for whether Undo still applies.
struct PasteBanner: View {
    @ObservedObject var paste: PasteModel
    @ObservedObject private var status: PasteStatus

    init(paste: PasteModel) {
        self.paste = paste
        status = paste.status
    }

    var body: some View {
        ActivityBar(activity: status.progress.map(paste.activity) ?? status.copy.map(paste.activity))
    }
}

/// Off · Fixed · Auto for each group, with what each holds, and an All row (the kit's rules:
/// `CopiedEdit.allMode`, `settingAll`), as the Mac's `GroupModesGrid` but as list rows.
private struct GroupModesSection: View {
    let edit: CopiedEdit
    @Binding var choices: PasteChoices

    var body: some View {
        Section {
            AllModesPicker(edit: edit, choices: $choices)
        } header: {
            Text("All groups")
        }
        Section {
            ForEach(EditSettings.Group.allCases, id: \.self) { group in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(group.title)
                        Spacer()
                        Text(edit.summary(group, mode: edit.mode(group, in: choices)))
                            .font(.caption)
                            .foregroundStyle(choices[group] == .off ? .tertiary : .secondary)
                            .multilineTextAlignment(.trailing)
                            .lineLimit(2)
                    }
                    GroupModePicker(group: group, edit: edit, choices: $choices)
                }
            }
            if choices[.regions] != .off {
                Toggle("Include gradients and masks combined with them", isOn: $choices.gradients)
            }
        } header: {
            Text("Each group")
        }
    }
}

/// Choose What to Paste: the groups, where it lands, Defaults; then Paste.
struct PhonePasteSheet: View {
    let request: PasteModel.SheetRequest
    /// The targets' cameras, for the mixed-camera warning.
    let cameras: Set<String>
    let paste: (PasteChoices) -> Void
    @State private var choices: PasteChoices
    @Environment(\.dismiss) private var dismiss

    init(request: PasteModel.SheetRequest, cameras: Set<String>, paste: @escaping (PasteChoices) -> Void) {
        self.request = request
        self.cameras = cameras
        self.paste = paste
        _choices = State(initialValue: request.choices)
    }

    var body: some View {
        let title = request.targets.count == 1 ? "Paste to 1 Photo" : "Paste to \(request.targets.count) Photos"
        NavigationStack {
            Form {
                Section {
                    Picker("Apply to", selection: $choices.newVariant) {
                        Text("Main variant").tag(false)
                        Text("New variant").tag(true)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let note = request.autoOffNote { Text(note) }
                        if let warning = request.mixedCameraWarning(cameras) {
                            Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                    }
                }
                GroupModesSection(edit: request.clip.edit, choices: $choices)
                Section {
                    Button("Defaults") { choices = .defaults }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(title).font(.headline)
                        Text("From \(request.clip.name)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Paste") {
                        paste(choices)
                        dismiss()
                    }
                }
            }
        }
    }
}

/// A new preset from a photo's edit, or one to edit: its name, then what it applies and how.
struct PhonePresetSheet: View {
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
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                } footer: {
                    Text(request.madeNote ?? "Applying the preset applies exactly this. It syncs to your other devices.")
                }
                GroupModesSection(edit: edit, choices: $choices)
                if let note = request.autoOffNote {
                    Section {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let preset = request.preset {
                    Section {
                        Button("Delete Preset…", role: .destructive) {
                            dismiss()
                            presets.afterClosing { $0.confirmDelete = preset }
                        }
                    }
                }
            }
            .navigationTitle(newTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.preset == nil ? "Create" : "Save") {
                        presets.save(request, name: name, choices: choices)
                        dismiss()
                    }
                }
            }
        }
    }

    private var newTitle: String {
        switch request {
        case .new(let clip): return "Preset from \(clip.name)"
        case .edit: return "Edit Preset"
        }
    }
}
