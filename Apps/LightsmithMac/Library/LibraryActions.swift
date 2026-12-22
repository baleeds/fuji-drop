import AppKit
import LightsmithKit
import SwiftUI

/// Everything that can be done to photos in the Library, in one place, so the grid, the gallery
/// and the editor offer the same things in the same order, with the same icons, keys and rules
/// for when each is available. Every action works on keys from `MacLibraryModel.actionKeys`: the
/// selection, or what a menu was opened on. The editor adds its own items (`EditorMenuItems`) at
/// the end; nothing is taken away.
///
/// The menu (`PhotoActionsMenu`) is the toolbar's ⋯ and every right-click menu; `LibraryToolbar`
/// is the toolbar of all three; `libraryKeys` their keys; `libraryActionsHost` their sheets and
/// confirmations.
@MainActor
final class LibraryActions: ObservableObject {
    /// Export…'s sheet, for these.
    @Published var exporting: [ExportTarget]?
    @Published var renaming: NamedVariant?
    @Published var confirmDelete: LibraryDelete?

    let model: MacLibraryModel
    let paste: PasteModel
    let presets: PresetsModel
    let editor: MacEditorModel
    let exports: MacExportQueue

    init(model: MacLibraryModel, paste: PasteModel, presets: PresetsModel, editor: MacEditorModel, exports: MacExportQueue) {
        (self.model, self.paste, self.presets, self.editor, self.exports) = (model, paste, presets, editor, exports)
    }

    // MARK: What they work on

    /// The variants of `keys` (`MacLibraryModel.refs`); `variant` replaces the current photo's,
    /// for a menu opened on one of its variants in the strip.
    func refs(_ keys: [String], variant: UUID? = nil) -> [VariantRef] {
        model.refs(keys).map { ref in
            guard let variant, ref.key == model.current else { return ref }
            return VariantRef(key: ref.key, id: variant)
        }
    }

    /// The one photo Copy Edit and New Preset take: the current photo if it's among `keys`,
    /// else the first.
    func source(_ keys: [String], variant: UUID? = nil) -> VariantRef? {
        let key = keys.first { $0 == model.current } ?? keys.first
        return key.flatMap { refs([$0], variant: variant).first }
    }

    /// The photo and variant of `keys` when it's one photo (Rename, Make Main, Find Original,
    /// Delete Variant need one).
    func single(_ keys: [String], variant: UUID? = nil) -> (libraryPhoto: LibraryListing.LibraryPhoto, variant: LibraryListing.VariantEntry)? {
        guard keys.count == 1, let ref = refs(keys, variant: variant).first, let libraryPhoto = model.listing.libraryPhotos[ref.key],
              let entry = libraryPhoto.variants.first(where: { $0.id == ref.id }) else { return nil }
        return (libraryPhoto, entry)
    }

    /// What the menu needs to know of `keys` to title and grey its items (`PhotoAction.State`).
    func state(_ keys: [String], variant: UUID? = nil) -> PhotoAction.State {
        let one = single(keys, variant: variant)
        var s = PhotoAction.State(count: keys.count, one: one.map {
            .init(variantName: $0.variant.name, variants: $0.libraryPhoto.variants.count, isMain: $0.variant.isMain,
                  originalMissing: $0.libraryPhoto.originalStatus == .missing)
        })
        s.editing = model.editing
        s.exporting = exports.isRunning
        s.take(paste, presets)
        return s
    }

    /// Does `action` to `keys` (Apply Preset is `apply(_:to:)`, with its preset).
    func perform(_ action: PhotoAction, _ keys: [String], variant: UUID? = nil) {
        if presets.perform(action, onto: refs(keys, variant: variant), source: source(keys, variant: variant)) { return }
        switch action {
        case .edit: toggleEditing(keys)
        case .export: export(keys, variant: variant)
        case .rename:
            guard let one = single(keys, variant: variant) else { return }
            renaming = NamedVariant(ref: VariantRef(key: one.libraryPhoto.id, id: one.variant.id), name: one.variant.name)
        case .makeMain:
            guard let one = single(keys, variant: variant) else { return }
            model.makeMain(one.variant.id, of: one.libraryPhoto.id)
        case .findOriginal:
            if let one = single(keys) { model.findOriginal(of: one.libraryPhoto.id) }
        case .deleteVariant:
            guard let one = single(keys, variant: variant), one.libraryPhoto.variants.count > 1 else { return }
            confirmDelete = .variant(NamedVariant(ref: VariantRef(key: one.libraryPhoto.id, id: one.variant.id), name: one.variant.name))
        case .deletePhotos: delete(keys)
        case .copyEdit, .choosePaste, .pasteEdit, .applyAuto, .applyPreset, .newPreset: break
        }
    }

    // MARK: The actions

    /// Edit (E), or Done while editing.
    func toggleEditing(_ keys: [String]) {
        if model.editing { model.editing = false } else { model.edit(keys.first { $0 == model.current } ?? keys.first) }
    }

    /// Export… (⌘E): the edit's latest change written first.
    func export(_ keys: [String], variant: UUID? = nil) {
        let targets = refs(keys, variant: variant).map { ExportTarget(key: $0.key, variant: $0.id) }
        guard !targets.isEmpty else { return }
        Task {
            if model.editing { await editor.saveNow() }
            exporting = targets
        }
    }

    func apply(_ preset: Preset, to keys: [String], variant: UUID? = nil) { paste.apply(preset, onto: refs(keys, variant: variant)) }

    func delete(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        confirmDelete = .libraryPhotos(keys)
    }

    /// Delete confirmed. The editor goes out first: it holds the photo open.
    func confirmed(_ request: LibraryDelete) {
        if model.editing { model.editing = false }
        switch request {
        case .libraryPhotos(let keys): model.deletePhotos(keys)
        case .variant(let v): model.deleteVariant(v.ref.id, of: v.ref.key)
        }
    }
}

// MARK: - The menu

/// The one menu of actions: the toolbar's ⋯ and the right-click menu of a tile, a frame in the
/// strip and the photo, in the grid, the gallery and the editor alike. `clicked`: what it was
/// opened on (nil for the toolbar). Items that don't apply stay, greyed, so nothing moves.
struct PhotoActionsMenu: View {
    let actions: LibraryActions
    @ObservedObject var model: MacLibraryModel
    @ObservedObject private var paste: PasteModel
    @ObservedObject private var presets: PresetsModel
    @ObservedObject private var exports: MacExportQueue
    var clicked: String?
    /// A variant of the current photo, for a menu opened on it in the strip.
    var variant: UUID?
    /// The photo's backdrop and margin, at the end (a right-click on the photo).
    var surround = false
    var sections = PhotoAction.menu
    /// The editor's items after (while it's in): false for a part of the menu.
    var extras = true

    init(actions: LibraryActions, clicked: String? = nil, variant: UUID? = nil, surround: Bool = false,
         sections: [[PhotoAction]] = PhotoAction.menu, extras: Bool = true) {
        self.actions = actions
        model = actions.model
        paste = actions.paste
        presets = actions.presets
        exports = actions.exports
        (self.clicked, self.variant, self.surround, self.sections, self.extras) = (clicked, variant, surround, sections, extras)
    }

    var body: some View {
        let keys = model.actionKeys(clicked: clicked)
        PhotoActionItems(sections: sections, state: actions.state(keys, variant: variant), presets: presets.presets,
                         perform: { actions.perform($0, keys, variant: variant) },
                         apply: { actions.apply($0, to: keys, variant: variant) })
        if extras, model.editing {
            Divider()
            EditorMenuItems(editor: actions.editor)
        }
        if surround {
            Divider()
            Menu("Background", systemImage: "circle.lefthalf.filled") { SurroundMenu() }
        }
    }
}

/// The toolbar's Presets menu, for the selection: Apply Auto, Apply Preset ▸ and New Preset from
/// This Photo… (the menu's own section), then Edit Preset ▸.
struct PresetActions: View {
    let actions: LibraryActions

    var body: some View {
        PhotoActionsMenu(actions: actions, sections: [PhotoAction.presets], extras: false)
        Divider()
        EditPresetMenu(presets: actions.presets)
    }
}

// MARK: - The toolbar

/// The toolbar of the grid, the gallery and the editor: the layout (not while editing) and ‹ ›
/// on the left; the editor's own tools while it's in; then Presets, Export… and ⋯ (always the
/// last icon), and Edit or Done on its own.
struct LibraryToolbar: ToolbarContent {
    let actions: LibraryActions
    @ObservedObject var model: MacLibraryModel

    var body: some ToolbarContent {
        // Hidden while editing: switching layout would close the editor.
        if !model.editing {
            ToolbarItem(placement: .navigation) {
                Picker("View", selection: Binding(get: { model.layout }, set: { $0 == .grid ? model.showGrid() : model.showGallery() })) {
                    Label("Grid", systemImage: "square.grid.2x2").tag(MacLibraryModel.Layout.grid)
                    Label("Gallery", systemImage: "rectangle.split.1x2").tag(MacLibraryModel.Layout.gallery)
                }
                .pickerStyle(.segmented)
                .help("Grid: every photo. Gallery: one photo large, over the film strip (↵ and Esc switch).")
            }
            ToolbarSpacer(.fixed, placement: .navigation)
        }
        ToolbarItem(placement: .navigation) {
            PagingButtons(canPrevious: model.canPage(-1), canNext: model.canPage(1)) { model.page($0) }
                .modifier(OffWhileTabsCovered(editor: actions.editor))
        }
        if model.editing {
            ToolbarItemGroup {
                EditorToolbarButton(kind: .undo, editor: actions.editor)
                EditorToolbarButton(kind: .redo, editor: actions.editor)
            }
            ToolbarItemGroup {
                EditorToolbarButton(kind: .frame(.crop), editor: actions.editor)
                EditorToolbarButton(kind: .frame(.remove), editor: actions.editor)
                EditorToolbarButton(kind: .before, editor: actions.editor)
                EditorToolbarButton(kind: .split, editor: actions.editor)
            }
        }
        ToolbarItem {
            Menu {
                PresetActions(actions: actions)
            } label: {
                Label("Presets", systemImage: "square.stack")
            }
            .menuIndicator(.hidden)
            .help("Apply Auto or a preset to the selected photos, or make a preset from one")
        }
        ToolbarItem {
            ExportButton(actions: actions)
                .modifier(OffWhileTabsCovered(editor: actions.editor))
        }
        ToolbarItem {
            Menu {
                PhotoActionsMenu(actions: actions)
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .help("Everything that can be done to the selected photos")
        }
        ToolbarSpacer(.fixed)
        ToolbarItem {
            let keys = model.actionKeys()
            let libraryPhoto = (keys.first { $0 == model.current } ?? keys.first).flatMap { model.listing.libraryPhotos[$0] }
            EditModeButton(editing: model.editing, help: libraryPhoto?.editHelp ?? "Select a photo to edit it (E)") {
                actions.toggleEditing(keys)
            }
            .disabled(!model.editing && keys.isEmpty)
            .modifier(OffWhileTabsCovered(editor: actions.editor))
        }
    }
}

/// Off while Crop, Remove or Claude's proposal is over the editor's tabs: it ends with its own
/// Done or Cancel (Apply or Dismiss) first.
private struct OffWhileTabsCovered: ViewModifier {
    @ObservedObject var editor: MacEditorModel

    func body(content: Content) -> some View {
        content.disabled(editor.coversTabs)
    }
}

private struct ExportButton: View {
    let actions: LibraryActions
    @ObservedObject var exports: MacExportQueue
    @ObservedObject var model: MacLibraryModel

    init(actions: LibraryActions) {
        self.actions = actions
        exports = actions.exports
        model = actions.model
    }

    var body: some View {
        Button("Export…", systemImage: "square.and.arrow.up") { actions.export(model.actionKeys()) }
            .disabled(model.actionKeys().isEmpty || exports.isRunning)
            .help("Export the selected photos (⌘E)")
    }
}

// MARK: - Clicks and keys

/// How a click on a tile or a frame changes the selection, the same in the grid and the strip:
/// alone, ⌘ adds or takes away, ⇧ extends from the current photo.
enum LibraryClick {
    static func extend(_ event: NSEvent?) -> LibrarySelection.Extend {
        let flags = event?.modifierFlags ?? []
        if flags.contains(.command) { return .toggle }
        if flags.contains(.shift) { return .range }
        return .none
    }
}

extension View {
    /// The keys the grid and the gallery share (the editor too, where its own don't take them):
    /// ← → page, ↵ the gallery, Esc the grid (or out of the editor), E Edit or Done, ⌘A select
    /// all, ⌘C copy, ⌘V and ⇧⌘V paste, ⌘Z undo the last paste (not in the editor: it has its
    /// own), ⌘⌫ delete. ⌘E is Export…'s own. None while a text field is typed in (`isTyping`).
    func libraryKeys(_ actions: LibraryActions) -> some View {
        modifier(LibraryKeys(actions: actions))
    }
}

extension NSApplication {
    /// A text field (the Refinery's stock name, a mask's name…) is being typed in: the keys are
    /// its own, not the Library's or the editor's shortcuts. SwiftUI hands a key to an
    /// ancestor's `onKeyPress` even while a text field inside it has focus, so each handler
    /// over one asks this first.
    var isTyping: Bool { keyWindow?.firstResponder is NSText }
}

private struct LibraryKeys: ViewModifier {
    let actions: LibraryActions

    func body(content: Content) -> some View {
        let model = actions.model
        content
            // Not while the editor's Crop or Remove is on (nor E, below): Done or Cancel first.
            .onKeyPress(.leftArrow) {
                guard !NSApp.isTyping else { return .ignored }
                if !actions.editor.coversTabs { model.page(-1) }
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard !NSApp.isTyping else { return .ignored }
                if !actions.editor.coversTabs { model.page(1) }
                return .handled
            }
            .onKeyPress(.return) {
                guard !NSApp.isTyping else { return .ignored }
                guard model.layout == .grid, !model.selection.isEmpty || model.current != nil else { return .ignored }
                model.showGallery()
                return .handled
            }
            .onKeyPress(.escape) {
                guard !NSApp.isTyping else { return .ignored }
                if model.editing {
                    if !actions.editor.cancelMode() { model.editing = false }
                } else if model.layout == .gallery {
                    model.showGrid()
                } else {
                    return .ignored
                }
                return .handled
            }
            .onKeyPress(.delete, phases: .down) { press in
                guard press.modifiers == .command, !NSApp.isTyping else { return .ignored }
                actions.delete(model.actionKeys())
                return .handled
            }
            .onKeyPress(characters: .init(charactersIn: "eEaAcCvVzZ"), phases: .down) { press in
                let command = press.modifiers.contains(.command), shift = press.modifiers.contains(.shift)
                guard press.modifiers.isDisjoint(with: [.control, .option]), !NSApp.isTyping else { return .ignored }
                let keys = model.actionKeys()
                switch (press.characters.lowercased(), command) {
                case ("e", false):
                    if !actions.editor.coversTabs { actions.toggleEditing(keys) }
                case ("a", true):
                    model.selectAll()
                case ("c", true) where !shift:
                    actions.perform(.copyEdit, keys)
                case ("v", true):
                    guard actions.paste.canPaste(onto: actions.refs(keys)) else { return .ignored }
                    actions.perform(shift ? .pasteEdit : .choosePaste, keys)
                case ("z", true) where !shift && !model.editing:
                    guard actions.paste.canUndo else { return .ignored }
                    actions.paste.undo()
                default:
                    return .ignored
                }
                return .handled
            }
    }
}

// MARK: - Sheets and confirmations

extension View {
    /// Export…, Rename…, Delete's confirmation, the paste sheet and the preset sheet, over the
    /// Library.
    func libraryActionsHost(_ actions: LibraryActions) -> some View {
        modifier(LibraryActionsHost(actions: actions))
    }
}

private struct LibraryActionsHost: ViewModifier {
    @ObservedObject var actions: LibraryActions
    @State private var newName = ""

    func body(content: Content) -> some View {
        let model = actions.model
        content
            .pasteSheet(actions.paste) { refs in Set(refs.compactMap { model.listing.libraryPhotos[$0.key]?.camera?.model }) }
            .presetSheet(actions.presets)
            .sheet(item: Binding(get: { actions.exporting.map(ExportRequest.init) }, set: { if $0 == nil { actions.exporting = nil } })) { request in
                ExportSheet(targets: request.targets, queue: actions.exports, model: model)
            }
            .alert("Rename Variant", isPresented: Binding(get: { actions.renaming != nil }, set: { if !$0 { actions.renaming = nil } }),
                   presenting: actions.renaming) { rename in
                TextField("Name", text: $newName)
                Button("Rename") { model.renameVariant(rename.ref.id, of: rename.ref.key, to: newName) }
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: actions.renaming?.id) { newName = actions.renaming?.name ?? "" }
            .confirmationDialog(deleteTitle, isPresented: Binding(get: { actions.confirmDelete != nil }, set: { if !$0 { actions.confirmDelete = nil } }),
                                presenting: actions.confirmDelete) { request in
                Button("Delete", role: .destructive) { actions.confirmed(request) }
            } message: { request in
                switch request {
                case .variant: Text("It's deleted on every device. Files you exported stay where you put them.")
                case .libraryPhotos(let keys):
                    Text("\(keys.count == 1 ? "Its original and every variant are" : "Their originals and every variant are") deleted on every device. Files you exported stay where you put them.")
                }
            }
            .failureAlert(Binding(get: { model.failure }, set: { model.failure = $0 }))
    }

    private var deleteTitle: String {
        switch actions.confirmDelete {
        case .variant(let v)?: return "Delete “\(v.name)”?"
        case .libraryPhotos(let keys)?:
            return keys.count == 1 ? "Delete \(actions.model.listing.libraryPhotos[keys[0]]?.name ?? "this photo")?" : "Delete \(keys.count) photos?"
        case nil: return ""
        }
    }
}

private struct ExportRequest: Identifiable {
    let targets: [ExportTarget]
    var id: String { targets.map { "\($0.key)/\($0.variant)" }.joined(separator: ",") }
}
