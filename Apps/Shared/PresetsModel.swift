import Combine
import LightsmithKit
import SwiftUI

/// Presets, on both apps (docs/PRESETS-PLAN.md, B6, B7). A preset is made from a photo: its name
/// and Off · Fixed · Auto per group are chosen then, and applying it does exactly that, with no
/// sheet. Applying is a paste (`PasteModel.apply`): the same progress and one Undo for every
/// photo. Presets sync (B5): made, changed or deleted here, they are on every device.
@MainActor
final class PresetsModel: ObservableObject {
    /// The sheet: a new preset from a photo's edit, or one to edit.
    enum SheetRequest: Identifiable {
        case new(PasteModel.Clip)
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

        /// What the sheet opens with: the preset's name and choices, or none and the defaults.
        var startName: String { preset?.name ?? "" }
        var startChoices: PasteChoices { preset?.choices ?? .defaults }

        /// When the preset being edited was made, and what editing it changes.
        var madeNote: String? {
            preset.map { "Made \($0.created.formatted(date: .abbreviated, time: .omitted)). Its values stay; change its name and what it applies." }
        }

        /// Why Auto isn't offered, when it isn't.
        var autoOffNote: String? {
            edit.hasAuto ? nil : "Auto is off: \(preset == nil ? "this photo" : "the photo it was made from") had no Auto to compare with, so those groups apply Fixed."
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
    let paste: PasteModel
    private var watching: AnyCancellable?

    init(session: LibrarySession, paste: PasteModel) {
        self.session = session
        self.paste = paste
        // When the library opens, and after a sync brings presets changed elsewhere; changes
        // made here reload themselves.
        // (The revision's first value comes with the library's: one read, not two.)
        watching = session.$library.map { _ in () }.merge(with: session.$presetsRevision.dropFirst().map { _ in () })
            .sink { [weak self] in Task { await self?.reload() } }
    }

    private func reload() async {
        let new = await session.library?.presets() ?? []
        if new != presets { presets = new }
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

    private func create(name: String, choices: PasteChoices, edit: CopiedEdit) {
        change("make the preset") { try await $0.createPreset(name: name, choices: choices, edit: edit) }
    }

    private func update(_ preset: Preset, name: String, choices: PasteChoices) {
        change("save the preset") { try await $0.updatePreset(preset.id, name: name, choices: choices) }
    }

    /// The sheet's Create or Save.
    func save(_ request: SheetRequest, name: String, choices: PasteChoices) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let preset = request.preset {
            update(preset, name: name, choices: choices)
        } else {
            create(name: name, choices: choices, edit: request.edit)
        }
    }

    func delete(_ preset: Preset) {
        change("delete the preset") { try await $0.deletePreset(preset.id) }
    }

    private func change<T>(_ what: String, _ body: @escaping (LightsmithLibrary) async throws -> T) {
        guard let library = session.library else { return }
        Task {
            do { _ = try await body(library) } catch { failure = "Couldn't \(what): \(error.localizedDescription)" }
            await reload()
        }
    }

    /// After whatever asked for it (a popover or a sheet) has closed: a sheet or a dialog
    /// opened while another is still going doesn't show.
    func afterClosing(_ action: @escaping @MainActor (PresetsModel) -> Void) {
        DispatchQueue.main.async { action(self) }
    }
}
