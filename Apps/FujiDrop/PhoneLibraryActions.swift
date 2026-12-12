import FujiDropKit
import SwiftUI

/// Everything that can be done to photos in the iPhone's Library, in one place, as the Mac's
/// `LibraryActions`: the day grid, the gallery and the editor offer the same things in the same
/// order (`PhotoAction`, the kit's), with the same icons and rules. Each action works on keys:
/// the selection, or what a menu was opened on, or the photo shown. The sheets and dialogs they
/// open are hosted once, over the Library (`phoneLibraryActions`), and again inside the editor
/// while it's open (it covers the Library).
@MainActor
final class PhoneLibraryActions: ObservableObject {
    @Published var exporting: ExportRequest?
    /// The editor, full screen.
    @Published var editing: EditorLaunch?
    /// The keeper whose Info is open, and the variant shown of it.
    @Published var info: (keeper: LibraryModel.Keeper, variant: UUID?)?
    @Published var renaming: NamedVariant?
    @Published var confirmDelete: LibraryDelete?
    /// Remove from Keepers (a keeper still read from Photos).
    @Published var confirmRemove: String?
    /// Find original: the keeper whose original is being picked in Files.
    @Published var findingOriginal: String?
    /// Edit with no original here: why, and Find original….
    @Published var cantEdit: String?

    let library: LibraryModel
    let paste: PasteModel
    let presets: PresetsModel

    init(library: LibraryModel) {
        self.library = library
        paste = PasteModel(session: .shared, choicesKey: "phone.paste.choices")
        presets = PresetsModel(session: .shared, paste: paste)
    }

    // MARK: What they work on

    /// What a menu or bar works on: the selection while selecting (if `clicked` is in it, or
    /// nothing was clicked), else `clicked` alone.
    func keys(clicked: String?) -> [String] {
        let picked = library.selection.picked
        if library.selection.selecting, !picked.selected.isEmpty, clicked.map(picked.selected.contains) ?? true {
            return picked.selectedInOrder
        }
        return clicked.map { [$0] } ?? []
    }

    /// Each keeper's variant an action works on: `shown`'s for its keeper, every other keeper's
    /// main one. Keepers still in Photos have none.
    func refs(_ keys: [String], shown: VariantRef? = nil) -> [VariantRef] {
        keys.compactMap { key in
            if let shown, shown.key == key { return shown }
            return library.keepers[key]?.variants.first(where: \.isMain).map { VariantRef(key: key, id: $0.id) }
        }
    }

    /// The keeper and variant of `keys` when it's one photo.
    func single(_ keys: [String], shown: VariantRef? = nil) -> (keeper: LibraryModel.Keeper, variant: LibraryModel.VariantInfo?)? {
        guard keys.count == 1, let keeper = library.keepers[keys[0]] else { return nil }
        let id = refs(keys, shown: shown).first?.id
        return (keeper, keeper.variants.first { $0.id == id })
    }

    /// What the menu needs to know of `keys` (`PhotoAction.State`).
    func state(_ keys: [String], shown: VariantRef? = nil, editing: Bool = false) -> PhotoAction.State {
        let one = single(keys, shown: shown)
        var s = PhotoAction.State(count: keys.count, one: one.flatMap { one in
            one.variant.map {
                .init(variantName: $0.name, variants: one.keeper.variants.count, isMain: $0.isMain,
                      originalMissing: one.keeper.originalStatus == .missing)
            }
        })
        s.editing = editing
        s.inLibrary = keys.allSatisfy { library.keepers[$0]?.isInLibrary == true }
        s.take(paste, presets)
        return s
    }

    // MARK: The actions

    func perform(_ action: PhotoAction, _ keys: [String], shown: VariantRef? = nil) {
        let refs = refs(keys, shown: shown)
        // Copy and New Preset take the photo shown, if it's among them, else the first.
        if presets.perform(action, onto: refs, source: refs.first { $0 == shown } ?? refs.first) { return }
        switch action {
        case .edit: if let key = keys.first { edit(key, variant: shown?.key == key ? shown?.id : nil) }
        case .export: if !keys.isEmpty { exporting = ExportRequest(keys: keys, variant: keys.count == 1 ? shown?.id : nil) }
        case .rename:
            guard let one = single(keys, shown: shown), let v = one.variant else { return }
            renaming = NamedVariant(ref: VariantRef(key: one.keeper.id, id: v.id), name: v.name)
        case .makeMain:
            guard let ref = refs.first else { return }
            variantChange { try await $0.setMainVariant(ref.id, of: ref.key) }
        case .findOriginal: findingOriginal = keys.first
        case .deleteVariant:
            guard let one = single(keys, shown: shown), let v = one.variant, one.keeper.variants.count > 1 else { return }
            confirmDelete = .variant(NamedVariant(ref: VariantRef(key: one.keeper.id, id: v.id), name: v.name))
        case .deleteKeepers: delete(keys)
        case .copyEdit, .choosePaste, .pasteEdit, .applyAuto, .applyPreset, .newPreset: break
        }
    }

    func apply(_ preset: Preset, to keys: [String], shown: VariantRef? = nil) {
        paste.apply(preset, onto: refs(keys, shown: shown))
    }

    /// Edit: a keeper still in Photos opens its asset; a library keeper its variant (`variant`,
    /// else its main one), once its original can be had.
    func edit(_ key: String, variant: UUID? = nil) {
        guard let keeper = library.keepers[key] else { return }
        if let asset = keeper.asset {
            editing = EditorLaunch(target: .photos(assetID: asset.localIdentifier), name: keeper.name)
        } else if keeper.originalStatus?.isAvailable == false {
            cantEdit = key
        } else {
            editing = EditorLaunch(target: .library(key: key, variant: variant), name: keeper.name)
        }
    }

    /// Delete: library keepers are confirmed here; a keeper still in Photos goes at once (Photos
    /// asks).
    func delete(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        if keys.allSatisfy({ library.keepers[$0]?.isInLibrary == false }) {
            confirmed(.keepers(keys))
        } else {
            confirmDelete = .keepers(keys)
        }
    }

    func confirmed(_ request: LibraryDelete) {
        switch request {
        case .keepers(let keys):
            library.selection.stop()
            Task { for key in keys { await library.delete(key) } }
        case .variant(let v):
            variantChange { try await $0.deleteVariant(v.ref.id, of: v.ref.key) }
        }
    }

    func rename(_ v: NamedVariant, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != v.name else { return }
        variantChange { try await $0.updateVariant(v.ref.id, of: v.ref.key, name: name) }
    }

    /// Runs a change to the library's variants, then refreshes.
    private func variantChange(_ change: @escaping (KeepersLibrary) async throws -> Void) {
        Task {
            guard let lib = AppLibrary.shared.library else { return }
            do {
                try await change(lib)
            } catch {
                library.report("Couldn't Change the Variant", error)
            }
            AppLibrary.shared.changed()
        }
    }
}

// MARK: - The menu

/// The one menu of actions, the iPhone's: ⋯, a long press on a tile, a frame or a variant, and the
/// selection bar's ⋯, in the day grid and the gallery alike. Then (`extras`) Info and, for a
/// keeper still in Photos, Remove from Keepers.
struct PhoneActionsMenu: View {
    @ObservedObject var actions: PhoneLibraryActions
    @ObservedObject private var paste: PasteModel
    @ObservedObject private var presets: PresetsModel
    /// What it works on: these, else (nil) `actions.keys(clicked:)`, worked out only when the
    /// menu is built.
    private let keys: [String]?
    private let clicked: String?
    /// The variant shown of the photo shown, for what works on it.
    private let shown: VariantRef?
    private let sections: [[PhotoAction]]
    private let extras: Bool

    /// The menu of what a long press was on: it, or the selection while it's picked.
    init(actions: PhoneLibraryActions, clicked: String) {
        self.init(actions, keys: nil, clicked: clicked, shown: nil, sections: PhotoAction.menu, extras: true)
    }

    init(actions: PhoneLibraryActions, keys: [String], shown: VariantRef? = nil,
         sections: [[PhotoAction]] = PhotoAction.menu, extras: Bool = true) {
        self.init(actions, keys: keys, clicked: nil, shown: shown, sections: sections, extras: extras)
    }

    private init(_ actions: PhoneLibraryActions, keys: [String]?, clicked: String?, shown: VariantRef?,
                 sections: [[PhotoAction]], extras: Bool) {
        self.actions = actions
        paste = actions.paste
        presets = actions.presets
        (self.keys, self.clicked, self.shown, self.sections, self.extras) = (keys, clicked, shown, sections, extras)
    }

    var body: some View {
        let keys = keys ?? actions.keys(clicked: clicked)
        PhotoActionItems(sections: sections, state: actions.state(keys, shown: shown), presets: presets.presets,
                         perform: { actions.perform($0, keys, shown: shown) },
                         apply: { actions.apply($0, to: keys, shown: shown) })
        if extras, keys.count == 1, let keeper = actions.library.keepers[keys[0]] {
            Divider()
            Button("Info", systemImage: "info.circle") { actions.info = (keeper, shown?.key == keeper.id ? shown?.id : nil) }
            if !keeper.isInLibrary {
                Button("Remove from Keepers", systemImage: "minus.circle") { actions.confirmRemove = keeper.id }
            }
        }
    }
}

/// Select mode's bar, in place of the actions: how many are picked, Export, Presets and the menu,
/// all on what's picked (Cancel is at the top, as in Photos).
struct SelectionBar: View {
    let actions: PhoneLibraryActions
    @ObservedObject private var mode: LibrarySelectMode

    init(actions: PhoneLibraryActions) {
        self.actions = actions
        mode = actions.library.selection
    }

    var body: some View {
        let keys = mode.picked.selectedInOrder
        PhotoActionBar {
            Text(keys.isEmpty ? "None Selected" : "\(keys.count) Selected")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
            PhotoBarButton(title: "Export", symbol: "square.and.arrow.up") { actions.perform(.export, keys) }
                .disabled(keys.isEmpty)
                .opacity(keys.isEmpty ? 0.4 : 1)
            Menu {
                PhoneActionsMenu(actions: actions, keys: keys, sections: [PhotoAction.presets], extras: false)
                Divider()
                EditPresetMenu(presets: actions.presets)
            } label: {
                PhotoBarLabel(title: "Presets", symbol: "square.stack")
            }
            .disabled(keys.isEmpty)
            .opacity(keys.isEmpty ? 0.4 : 1)
            Menu {
                PhoneActionsMenu(actions: actions, keys: keys)
            } label: {
                PhotoBarLabel(title: "More", symbol: "ellipsis.circle")
            }
            .disabled(keys.isEmpty)
            .opacity(keys.isEmpty ? 0.4 : 1)
        }
    }
}

// MARK: - The host

extension View {
    /// The actions' sheets and dialogs, the paste's banner, and (over the Library) the editor.
    /// `inEditor`: the editor's own host; the Library's stands aside while the editor covers it.
    func phoneLibraryActions(_ actions: PhoneLibraryActions, inEditor: Bool = false) -> some View {
        modifier(PhoneActionsHost(actions: actions, paste: actions.paste, presets: actions.presets, inEditor: inEditor))
    }
}

private struct PhoneActionsHost: ViewModifier {
    @ObservedObject var actions: PhoneLibraryActions
    @ObservedObject var paste: PasteModel
    @ObservedObject var presets: PresetsModel
    let inEditor: Bool
    /// The Rename alert's field.
    @State private var newName = ""
    private var active: Bool { inEditor || actions.editing == nil }

    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: inEditor ? .constant(nil) : $actions.editing) { launch in
                EditorView(target: launch.target, name: launch.name, actions: actions) { actions.library.model.camera.record($0) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if active { PasteBanner(paste: paste) }
            }
            .sheet(item: shown(\.exporting)) { request in
                ExportSheet(keys: request.keys, variant: request.variant) { actions.library.selection.stop() }
                    .presentationDetents([.medium, .large])
            }
            .sheet(item: shown(\.sheet, of: paste)) { request in
                PhonePasteSheet(request: request, cameras: cameras(request.targets)) { paste.paste(request, choices: $0) }
            }
            .sheet(item: shown(\.sheet, of: presets)) { request in
                PhonePresetSheet(request: request, presets: presets)
            }
            .sheet(isPresented: flag(actions.info != nil) { actions.info = nil }) {
                if let info = actions.info {
                    KeeperInfoSheet(keeper: info.keeper, variant: info.variant).presentationDetents([.medium, .large])
                }
            }
            .alert("Rename Variant", isPresented: flag(actions.renaming != nil) { actions.renaming = nil }, presenting: actions.renaming) { v in
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { actions.rename(v, to: newName) }
            }
            .onChange(of: actions.renaming?.id) { newName = actions.renaming?.name ?? "" }
            .confirmationDialog(deleteTitle, isPresented: flag(actions.confirmDelete != nil) { actions.confirmDelete = nil },
                                titleVisibility: .hidden, presenting: actions.confirmDelete) { request in
                Button(deleteButton(request), role: .destructive) { actions.confirmed(request) }
            } message: { request in
                switch request {
                case .keepers: Text("The original and all its variants leave the Keepers Library on every device. Photos you exported stay where they are.")
                case .variant: Text("This variant is deleted on every device. Photos you exported stay where they are.")
                }
            }
            .confirmationDialog("Remove from Keepers?", isPresented: flag(actions.confirmRemove != nil) { actions.confirmRemove = nil },
                                titleVisibility: .hidden, presenting: actions.confirmRemove) { id in
                Button("Remove from Keepers", role: .destructive) { actions.library.remove(id) }
            } message: { _ in
                Text("It stays in Photos. Next time its card is plugged in, it shows as not saved.")
            }
            .presetDeleteConfirmation(presets, shown: active)
            .modifier(FindOriginal(library: actions.library, findingOriginal: active ? $actions.findingOriginal : .constant(nil),
                                   cantEdit: active ? $actions.cantEdit : .constant(nil)))
            .failureAlert(active ? $paste.failure : .constant(nil))
            .failureAlert(active ? $presets.failure : .constant(nil))
            .alert(actions.library.failure?.title ?? "", isPresented: flag(actions.library.failure != nil) { actions.library.failure = nil },
                   presenting: actions.library.failure) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0.message) }
    }

    /// An item binding that shows only while this host is active.
    private func shown<T>(_ path: ReferenceWritableKeyPath<PhoneLibraryActions, T?>) -> Binding<T?> {
        shown(path, of: actions)
    }

    private func shown<Model: AnyObject, T>(_ path: ReferenceWritableKeyPath<Model, T?>, of model: Model) -> Binding<T?> {
        Binding(get: { active ? model[keyPath: path] : nil }, set: { model[keyPath: path] = $0 })
    }

    /// A flag that's up while `up` (and this host is active); `clear` when it's dismissed.
    private func flag(_ up: Bool, clear: @escaping () -> Void) -> Binding<Bool> {
        Binding(get: { active && up }, set: { if !$0 { clear() } })
    }

    private var deleteTitle: String {
        if case .variant = actions.confirmDelete { return "Delete Variant?" }
        return "Delete Keeper?"
    }

    private func deleteButton(_ request: LibraryDelete) -> String {
        switch request {
        case .keepers(let keys): return keys.count > 1 ? "Delete \(keys.count) Keepers" : "Delete"
        case .variant(let v): return "Delete “\(v.name)”"
        }
    }

    /// The cameras `targets` were taken with, for the mixed-camera warning.
    private func cameras(_ targets: [VariantRef]) -> Set<String> {
        Set(targets.compactMap { actions.library.keepers[$0.key]?.camera })
    }
}
