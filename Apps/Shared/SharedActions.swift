import LightsmithKit
import SwiftUI

// What the Mac's `LibraryActions` and the iPhone's `PhoneLibraryActions` share: the copy, paste
// and preset actions, what the menu knows of them, the variant a rename or delete is about, and
// the paste and preset sheets' controls, menus and alerts.

extension PhotoAction.State {
    /// What the paste and the presets add: whether there's a clip to paste, whose, a paste under
    /// way, how many presets, one being read.
    @MainActor mutating func take(_ paste: PasteModel, _ presets: PresetsModel) {
        canPaste = paste.clip != nil && !paste.copying
        clipName = paste.clip?.name
        busy = paste.isRunning
        self.presets = presets.presets.count
        readingPreset = presets.reading
    }
}

extension PresetsModel {
    /// Copy Edit, Choose What to Paste, Paste Edit, Apply Auto and New Preset onto `refs`
    /// (`source`: the one photo Copy and New Preset take). False for the other actions, each
    /// app's own.
    func perform(_ action: PhotoAction, onto refs: [VariantRef], source: VariantRef?) -> Bool {
        switch action {
        case .copyEdit: if let source { paste.copy(source) }
        case .choosePaste: paste.askAndPaste(onto: refs)
        case .pasteEdit: paste.paste(onto: refs)
        case .applyAuto: paste.applyAuto(onto: refs)
        case .newPreset: if let source { new(from: source) }
        default: return false
        }
        return true
    }
}

/// A variant and its name: one to rename, or to delete.
struct NamedVariant: Identifiable {
    let ref: VariantRef
    let name: String
    var id: String { "\(ref.key)/\(ref.id)" }
}

/// A Delete waiting to be confirmed.
enum LibraryDelete: Identifiable {
    case libraryPhotos([String])
    case variant(NamedVariant)

    var id: String {
        switch self {
        case .libraryPhotos(let keys): return keys.joined(separator: ",")
        case .variant(let v): return v.id
        }
    }
}

// MARK: - The sheets' controls

/// The All row's control: sets every group at once (`CopiedEdit.allMode`, `settingAll`). Set
/// once, from a copy: through a binding, each group set on its own started from the choices
/// before, so only the last moved.
struct AllModesPicker: View {
    let edit: CopiedEdit
    @Binding var choices: PasteChoices

    var offersAuto: Bool { EditSettings.Group.allCases.contains(where: edit.offersAuto) }

    var body: some View {
        Picker("All", selection: Binding(get: { edit.allMode(in: choices) }, set: { mode in
            if let mode { choices = edit.settingAll(mode, in: choices) }
        })) {
            Text("Off").tag(GroupMode?.some(.off))
            Text("Fixed").tag(GroupMode?.some(.fixed))
            if offersAuto { Text("Auto").tag(GroupMode?.some(.auto)) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

/// One group's Off · Fixed · Auto (Look: Off · As Is). It shows the mode it pastes with (Auto as
/// Fixed when there's no baseline to compare with), but a choice left alone stays as remembered.
struct GroupModePicker: View {
    let group: EditSettings.Group
    let edit: CopiedEdit
    @Binding var choices: PasteChoices

    var body: some View {
        Picker(group.title, selection: Binding(get: { edit.mode(group, in: choices) }, set: { choices[group] = $0 })) {
            Text("Off").tag(GroupMode.off)
            Text(group.takesAuto ? "Fixed" : "As Is").tag(GroupMode.fixed)
            if edit.offersAuto(group) { Text("Auto").tag(GroupMode.auto) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

/// Edit Preset: a submenu of every preset. A newer app's presets are listed but can't be edited.
struct EditPresetMenu: View {
    @ObservedObject var presets: PresetsModel

    var body: some View {
        Menu("Edit Preset", systemImage: "slider.horizontal.below.square.and.square.filled") {
            ForEach(presets.presets) { preset in
                Button(preset.displayName) { presets.edit(preset) }.disabled(preset.isReadOnly)
            }
        }
        .disabled(presets.presets.isEmpty)
    }
}

extension View {
    /// "Couldn't Do That", with `message`, while there is one; OK clears it.
    func failureAlert(_ message: Binding<String?>) -> some View {
        alert("Couldn't Do That", isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            Button("OK") { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }

    /// A preset's Delete, confirmed (`PresetsModel.confirmDelete`); `shown` false holds it back.
    func presetDeleteConfirmation(_ presets: PresetsModel, shown: Bool = true) -> some View {
        confirmationDialog("Delete “\(presets.confirmDelete?.displayName ?? "")”?",
                           isPresented: Binding(get: { shown && presets.confirmDelete != nil }, set: { if !$0 { presets.confirmDelete = nil } }),
                           titleVisibility: .visible, presenting: presets.confirmDelete) { preset in
            Button("Delete", role: .destructive) { presets.delete(preset) }
        } message: { _ in
            Text("It's deleted on every device. Photos it was applied to keep their edits.")
        }
    }
}
