import AppKit
import FujiDropKit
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
    struct Rename: Identifiable {
        let ref: VariantRef
        let name: String
        var id: String { "\(ref.key)/\(ref.id)" }
    }

    enum Delete: Identifiable {
        case keepers([String])
        case variant(VariantRef, name: String)

        var id: String {
            switch self {
            case .keepers(let keys): return keys.joined(separator: ",")
            case .variant(let ref, _): return ref.id.uuidString
            }
        }
    }

    /// Export…'s sheet, for these.
    @Published var exporting: [ExportTarget]?
    @Published var renaming: Rename?
    @Published var confirmDelete: Delete?

    let model: MacLibraryModel
    let paste: MacPasteModel
    let presets: MacPresetsModel
    let editor: MacEditorModel
    let exports: MacExportQueue

    init(model: MacLibraryModel, paste: MacPasteModel, presets: MacPresetsModel, editor: MacEditorModel, exports: MacExportQueue) {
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

    /// The keeper and variant of `keys` when it's one photo (Rename, Make Main, Find Original,
    /// Delete Variant need one).
    func single(_ keys: [String], variant: UUID? = nil) -> (keeper: LibraryListing.Keeper, variant: LibraryListing.VariantEntry)? {
        guard keys.count == 1, let ref = refs(keys, variant: variant).first, let keeper = model.listing.keepers[ref.key],
              let entry = keeper.variants.first(where: { $0.id == ref.id }) else { return nil }
        return (keeper, entry)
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

    func copy(_ keys: [String], variant: UUID? = nil) {
        if let ref = source(keys, variant: variant) { paste.copy(ref) }
    }

    func choosePaste(_ keys: [String], variant: UUID? = nil) { paste.askAndPaste(onto: refs(keys, variant: variant)) }
    func pasteNow(_ keys: [String], variant: UUID? = nil) { paste.paste(onto: refs(keys, variant: variant)) }
    func applyAuto(_ keys: [String], variant: UUID? = nil) { paste.applyAuto(onto: refs(keys, variant: variant)) }
    func apply(_ preset: Preset, to keys: [String], variant: UUID? = nil) { presets.apply(preset, onto: refs(keys, variant: variant)) }

    func newPreset(_ keys: [String], variant: UUID? = nil) {
        if let ref = source(keys, variant: variant) { presets.new(from: ref) }
    }

    func rename(_ keys: [String], variant: UUID? = nil) {
        guard let one = single(keys, variant: variant) else { return }
        renaming = Rename(ref: VariantRef(key: one.keeper.id, id: one.variant.id), name: one.variant.name)
    }

    func makeMain(_ keys: [String], variant: UUID? = nil) {
        guard let one = single(keys, variant: variant) else { return }
        model.makeMain(one.variant.id, of: one.keeper.id)
    }

    func findOriginal(_ keys: [String]) {
        if let one = single(keys) { model.findOriginal(of: one.keeper.id) }
    }

    func deleteVariant(_ keys: [String], variant: UUID? = nil) {
        guard let one = single(keys, variant: variant), one.keeper.variants.count > 1 else { return }
        confirmDelete = .variant(VariantRef(key: one.keeper.id, id: one.variant.id), name: one.variant.name)
    }

    func delete(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        confirmDelete = .keepers(keys)
    }

    /// Delete confirmed. The editor goes out first: it holds the photo open.
    func confirmed(_ request: Delete) {
        if model.editing { model.editing = false }
        switch request {
        case .keepers(let keys): model.deleteKeepers(keys)
        case .variant(let ref, _): model.deleteVariant(ref.id, of: ref.key)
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
    @ObservedObject private var paste: MacPasteModel
    @ObservedObject private var presets: MacPresetsModel
    @ObservedObject private var exports: MacExportQueue
    var clicked: String?
    /// A variant of the current photo, for a menu opened on it in the strip.
    var variant: UUID?
    /// The photo's backdrop and margin, at the end (a right-click on the photo).
    var surround = false

    init(actions: LibraryActions, clicked: String? = nil, variant: UUID? = nil, surround: Bool = false) {
        self.actions = actions
        model = actions.model
        paste = actions.paste
        presets = actions.presets
        exports = actions.exports
        (self.clicked, self.variant, self.surround) = (clicked, variant, surround)
    }

    var body: some View {
        let keys = model.actionKeys(clicked: clicked)
        let one = actions.single(keys, variant: variant)
        let none = keys.isEmpty
        let busy = paste.isRunning

        Button(model.editing ? "Done" : "Edit", systemImage: model.editing ? "checkmark" : "slider.horizontal.3") {
            actions.toggleEditing(keys)
        }
        .disabled(none && !model.editing)
        Button("Export…", systemImage: "square.and.arrow.up") { actions.export(keys, variant: variant) }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(none || exports.isRunning)

        Divider()
        Button("Copy Edit", systemImage: "doc.on.doc") { actions.copy(keys, variant: variant) }
            .keyboardShortcut("c", modifiers: .command)
            .disabled(none)
        let canPaste = paste.clip != nil && !paste.copying && !busy && !none
        Button("Choose What to Paste…", systemImage: "doc.on.clipboard") { actions.choosePaste(keys, variant: variant) }
            .keyboardShortcut("v", modifiers: .command)
            .disabled(!canPaste)
            .help(paste.clip.map { "Choose what to paste from \($0.name) first" } ?? "Copy an edit first (⌘C)")
        Button(menuLabel("Paste Edit", count: keys.count), systemImage: "clipboard") {
            actions.pasteNow(keys, variant: variant)
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
        .disabled(!canPaste)
        .help("Paste at once, with the last choices")

        Divider()
        PresetActions(actions: actions, keys: keys, variant: variant)

        Divider()
        Button("Rename…", systemImage: "character.cursor.ibeam") { actions.rename(keys, variant: variant) }
            .disabled(one == nil)
        Button("Make Main", systemImage: "star") { actions.makeMain(keys, variant: variant) }
            .disabled(one.map { $0.variant.isMain } ?? true)
        Button("Find Original…", systemImage: "magnifyingglass") { actions.findOriginal(keys) }
            .disabled(one?.keeper.originalStatus != .missing)

        Divider()
        Button(one.map { $0.keeper.variants.count > 1 ? "Delete Variant “\($0.variant.name)”…" : "Delete Variant…" } ?? "Delete Variant…",
               systemImage: "square.slash") { actions.deleteVariant(keys, variant: variant) }
            .disabled((one?.keeper.variants.count ?? 0) < 2)
        Button(keys.count > 1 ? "Delete \(keys.count) Keepers…" : "Delete Keeper…", systemImage: "trash", role: .destructive) {
            actions.delete(keys)
        }
        .keyboardShortcut(.delete, modifiers: .command)
        .disabled(none)

        if model.editing {
            Divider()
            EditorMenuItems(editor: actions.editor)
        }
        if surround {
            Divider()
            Menu("Background", systemImage: "circle.lefthalf.filled") { SurroundMenu() }
        }
    }
}

/// Apply Auto, Apply Preset ▸ and New Preset from This Photo…: in the menu, and in the toolbar's
/// Presets menu.
struct PresetActions: View {
    let actions: LibraryActions
    @ObservedObject private var paste: MacPasteModel
    @ObservedObject private var presets: MacPresetsModel
    let keys: [String]
    var variant: UUID?

    init(actions: LibraryActions, keys: [String], variant: UUID? = nil) {
        self.actions = actions
        paste = actions.paste
        presets = actions.presets
        (self.keys, self.variant) = (keys, variant)
    }

    var body: some View {
        let none = keys.isEmpty
        Button(menuLabel("Apply Auto", count: keys.count), systemImage: "wand.and.stars") {
            actions.applyAuto(keys, variant: variant)
        }
        .disabled(none || paste.isRunning)
        .help("Set each photo to its own Auto, as the editor's Auto button does. ⌘Z undoes it.")
        Menu(menuLabel("Apply Preset", count: keys.count), systemImage: "square.stack") {
            ForEach(presets.presets) { preset in
                Button(preset.displayName) { actions.apply(preset, to: keys, variant: variant) }
            }
        }
        .disabled(none || presets.presets.isEmpty || paste.isRunning)
        Button("New Preset from This Photo…", systemImage: "plus.square.on.square") { actions.newPreset(keys, variant: variant) }
            .disabled(none || presets.reading)
    }
}

// MARK: - The toolbar

/// The toolbar of the grid, the gallery and the editor: the layout and ‹ › on the left; the
/// editor's own tools while it's in; then Presets, Export… and ⋯ (always the last icon), and Edit
/// or Done on its own.
struct LibraryToolbar: ToolbarContent {
    let actions: LibraryActions
    @ObservedObject var model: MacLibraryModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Picker("View", selection: Binding(get: { model.layout }, set: { $0 == .grid ? model.showGrid() : model.showGallery() })) {
                Label("Grid", systemImage: "square.grid.2x2").tag(MacLibraryModel.Layout.grid)
                Label("Gallery", systemImage: "rectangle.split.1x2").tag(MacLibraryModel.Layout.gallery)
            }
            .pickerStyle(.segmented)
            .help("Grid: a tile for each moment. Gallery: one photo large, over the film strip (↵ and Esc switch).")
        }
        ToolbarItem(placement: .navigation) {
            PagingButtons(canPrevious: model.canPage(-1), canNext: model.canPage(1)) { model.page($0) }
        }
        if model.editing {
            ToolbarItemGroup {
                EditorToolbarButton(kind: .undo, editor: actions.editor)
                EditorToolbarButton(kind: .redo, editor: actions.editor)
            }
            ToolbarItemGroup {
                EditorToolbarButton(kind: .crop, editor: actions.editor)
                EditorToolbarButton(kind: .before, editor: actions.editor)
                EditorToolbarButton(kind: .split, editor: actions.editor)
            }
        }
        ToolbarItem {
            Menu {
                PresetActions(actions: actions, keys: model.actionKeys())
                Divider()
                EditPresetMenu(presets: actions.presets)
            } label: {
                Label("Presets", systemImage: "square.stack")
            }
            .menuIndicator(.hidden)
            .help("Apply Auto or a preset to the selected photos, or make a preset from one")
        }
        ToolbarItem {
            ExportButton(actions: actions)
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
            let keeper = (keys.first { $0 == model.current } ?? keys.first).flatMap { model.listing.keepers[$0] }
            EditModeButton(editing: model.editing, help: keeper?.editHelp ?? "Select a photo to edit it (E)") {
                actions.toggleEditing(keys)
            }
            .disabled(!model.editing && keys.isEmpty)
        }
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
    /// own), ⌘⌫ delete. ⌘E is Export…'s own. A text field takes its own keys first.
    func libraryKeys(_ actions: LibraryActions) -> some View {
        modifier(LibraryKeys(actions: actions))
    }
}

private struct LibraryKeys: ViewModifier {
    let actions: LibraryActions

    func body(content: Content) -> some View {
        let model = actions.model
        content
            .onKeyPress(.leftArrow) { model.page(-1); return .handled }
            .onKeyPress(.rightArrow) { model.page(1); return .handled }
            .onKeyPress(.return) {
                guard model.layout == .grid, !model.selection.isEmpty || model.current != nil else { return .ignored }
                model.showGallery()
                return .handled
            }
            .onKeyPress(.escape) {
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
                guard press.modifiers == .command else { return .ignored }
                actions.delete(model.actionKeys())
                return .handled
            }
            .onKeyPress(characters: .init(charactersIn: "eEaAcCvVzZ"), phases: .down) { press in
                let command = press.modifiers.contains(.command), shift = press.modifiers.contains(.shift)
                guard press.modifiers.isDisjoint(with: [.control, .option]) else { return .ignored }
                let keys = model.actionKeys()
                switch (press.characters.lowercased(), command) {
                case ("e", false):
                    actions.toggleEditing(keys)
                case ("a", true):
                    model.selectAll()
                case ("c", true) where !shift:
                    actions.copy(keys)
                case ("v", true):
                    guard actions.paste.canPaste(onto: actions.refs(keys)) else { return .ignored }
                    if shift { actions.pasteNow(keys) } else { actions.choosePaste(keys) }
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
            .pasteSheet(actions.paste) { refs in Set(refs.compactMap { model.listing.keepers[$0.key]?.camera?.model }) }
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
                case .keepers(let keys):
                    Text("\(keys.count == 1 ? "Its original and every variant are" : "Their originals and every variant are") deleted on every device. Files you exported stay where you put them.")
                }
            }
            .failureAlert(Binding(get: { model.failure }, set: { model.failure = $0 }))
    }

    private var deleteTitle: String {
        switch actions.confirmDelete {
        case .variant(_, let name)?: return "Delete “\(name)”?"
        case .keepers(let keys)?:
            return keys.count == 1 ? "Delete \(actions.model.listing.keepers[keys[0]]?.name ?? "this keeper")?" : "Delete \(keys.count) keepers?"
        case nil: return ""
        }
    }
}

private struct ExportRequest: Identifiable {
    let targets: [ExportTarget]
    var id: String { targets.map { "\($0.key)/\($0.variant)" }.joined(separator: ",") }
}
