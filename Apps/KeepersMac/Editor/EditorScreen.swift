import FujiDropKit
import SwiftUI

/// Editing one photo after another (docs/DESKTOP-PLAN.md › Editing): the photo, the panel on
/// the right, the open day's keepers in the film strip below. ← → move through the day (every
/// change saves itself), Esc goes back to the viewer.
///
/// Keys: ← → next photo, `\` before/after, ⌘Z / ⇧⌘Z undo and redo, ⌘D duplicate as variant,
/// A Auto, Esc back.
struct EditorScreen: View {
    @ObservedObject var library: MacLibraryModel
    @ObservedObject var editor: MacEditorModel
    let keeper: LibraryListing.Keeper
    @FocusState private var focused: Bool

    private var shown: LibraryListing.VariantEntry? {
        keeper.variants.first { $0.id == library.openVariant } ?? keeper.main
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ZStack {
                    EditorCanvas(model: editor, placeholder: shown)
                    if let conflict = editor.conflict { ConflictBar(model: editor, conflict: conflict) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                EditorPanel(model: editor)
                    .frame(width: 320)
            }
            Divider()
            FilmStrip(days: library.day(of: keeper.id).map { [$0] } ?? [], keepers: library.listing.keepers,
                      current: keeper.id, currentVariant: editor.photo?.id ?? shown?.id,
                      selectKeeper: { library.openKeeper($0) }, selectVariant: { library.openVariant = $0 },
                      menu: { _ in EmptyView() })
            hints
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            focused = true
            library.session.editorOpened()
            let library = self.library, editor = self.editor
            editor.neighbours = { [weak library, weak editor] in
                guard let library, let key = editor?.photo?.key ?? library.open else { return [] }
                let keys = library.dayKeepers(of: key)
                guard let i = keys.firstIndex(of: key) else { return [] }
                return [i + 1, i - 1, i + 2].compactMap { keys.indices.contains($0) ? keys[$0] : nil }
            }
            editor.open(keeper.id, variant: library.openVariant)
        }
        .onDisappear {
            editor.close()
            library.session.editorClosed()
        }
        .onChange(of: keeper.id) { editor.open(keeper.id, variant: library.openVariant) }
        .onChange(of: library.openVariant) { editor.open(keeper.id, variant: library.openVariant) }
        // A duplicate made here: the viewer follows to it.
        .onChange(of: editor.photo) { if let p = editor.photo, p.key == keeper.id, library.openVariant != p.id { library.openVariant = p.id } }
        .onKeyPress(.leftArrow) { library.editorPage(-1); return .handled }
        .onKeyPress(.rightArrow) { library.editorPage(1); return .handled }
        .onKeyPress(.escape) {
            if editor.cropping {
                editor.cropping = false
            } else if editor.pickingNeutral {
                editor.pickingNeutral = false
            } else {
                library.editing = false
            }
            return .handled
        }
        .onKeyPress(.return) {
            guard editor.cropping else { return .ignored }
            editor.cropping = false
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "\\aAcC"), phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            switch press.characters.lowercased() {
            case "\\": editor.showingOriginal.toggle()
            case "c": if editor.phase == .ready { editor.cropping.toggle() }
            default: editor.auto()
            }
            return .handled
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.backward") { library.editing = false }
                    .help("Back to the viewer (Esc)")
            }
            ToolbarItemGroup {
                Button("Previous", systemImage: "chevron.left") { library.editorPage(-1) }
                    .disabled(position.index == 0)
                    .help("Previous photo of the day (←)")
                Button("Next", systemImage: "chevron.right") { library.editorPage(1) }
                    .disabled(position.index >= position.count - 1)
                    .help("Next photo of the day (→); this one is saved")
            }
            ToolbarItemGroup {
                Button("Undo", systemImage: "arrow.uturn.backward") { editor.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!editor.canUndo)
                    .help("Undo (⌘Z)")
                Button("Redo", systemImage: "arrow.uturn.forward") { editor.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!editor.canRedo)
                    .help("Redo (⇧⌘Z)")
                Toggle(isOn: $editor.cropping) { Label("Crop", systemImage: "crop.rotate") }
                    .disabled(editor.phase != .ready)
                    .help("Crop: the whole picture with the crop frame (C; ↵ when done)")
                Toggle(isOn: $editor.showingOriginal) { Label("Before", systemImage: "square.split.2x1") }
                    .help("Before and after (\\)")
                Menu {
                    Button("Duplicate as Variant") { editor.duplicateAsVariant() }
                        .keyboardShortcut("d", modifiers: .command)
                    Button("Reset to Original") { editor.resetAll() }
                    Divider()
                    Toggle("Scopes", isOn: $editor.showScopes)
                } label: {
                    Label("Edit", systemImage: "ellipsis.circle")
                }
                .disabled(editor.phase != .ready || editor.readOnly)
            }
        }
        .navigationTitle(title)
    }

    private var position: (index: Int, count: Int) {
        let keys = library.dayKeepers(of: keeper.id)
        return (keys.firstIndex(of: keeper.id) ?? 0, keys.count)
    }

    /// "Edit · Sat 29 Nov · 6 of 14".
    private var title: String {
        let day = library.day(of: keeper.id)?.title ?? ""
        let p = position
        return "Edit · \(day) · \(p.index + 1) of \(p.count)"
    }

    private var hints: some View {
        HStack(spacing: 14) {
            Text(editor.variantName.map { "\(editor.name) · \($0)" } ?? editor.name)
            Spacer()
            Text("← → next photo (saves)   A Auto   C crop   \\ before   ⌘Z undo   ⌘D new variant   click to zoom")
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

/// The variant changed or was deleted on another device: what to do with this edit.
private struct ConflictBar: View {
    @ObservedObject var model: MacEditorModel
    let conflict: MacEditorModel.Conflict

    var body: some View {
        VStack {
            HStack(spacing: 10) {
                switch conflict {
                case .changed(let device, _, _):
                    Text("Changed on \(device) while open here.")
                    Button("Use Theirs") { model.loadTheirs() }
                    Button("Keep Mine") { model.keepMine() }
                case .deleted:
                    Text("Deleted on another device.")
                    Button("Keep as New Variant") { model.keepAsNewVariant() }
                }
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .padding(.top, 48)
            Spacer()
        }
    }
}
