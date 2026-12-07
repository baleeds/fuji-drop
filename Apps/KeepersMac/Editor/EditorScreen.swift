import FujiDropKit
import SwiftUI

/// Editing one photo after another (docs/DESKTOP-PLAN.md › Editing): the photo, the panel on
/// the right, the open day's keepers in the film strip below. ← → move through the day (every
/// change saves itself); Done, last in the toolbar where the viewer has Edit, goes back to the
/// viewer. A photo whose original isn't here stays in view, with why and Find Original… over it,
/// and opens for editing once its original is found or arrives.
///
/// Keys: ← → next photo, `\` before/after, ⌘Z / ⇧⌘Z undo and redo, ⌘D duplicate as variant,
/// A Auto, C crop, E or Esc done.
struct EditorScreen: View {
    @ObservedObject var library: MacLibraryModel
    @ObservedObject var editor: MacEditorModel
    let keeper: LibraryListing.Keeper
    let export: ([ExportTarget]) -> Void
    /// An export is running: another waits for it.
    let exportDisabled: Bool
    @FocusState private var focused: Bool
    /// The panel's width, dragged at its edge (`PanelResizeHandle`), kept between launches.
    @AppStorage("editorPanelWidth") private var panelWidth = PanelResizeHandle.defaultWidth

    private var shown: LibraryListing.VariantEntry? {
        keeper.variants.first { $0.id == library.openVariant } ?? keeper.main
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ZStack {
                    EditorCanvas(model: editor, picture: editor.picture, placeholder: shown)
                    if let conflict = editor.conflict { ConflictBar(model: editor, conflict: conflict) }
                    if case .failed(let reason) = editor.phase {
                        ViewOnlyBar(keeper: keeper, reason: reason,
                                    findOriginal: { library.findOriginal(of: keeper.id) }, retry: { editor.retry() })
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                PanelResizeHandle(width: $panelWidth)
                EditorPanel(model: editor)
                    .frame(width: panelWidth)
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
                return [1, -1, 2].compactMap { library.dayNeighbour(of: key, step: $0) }
            }
            editor.open(keeper.id, variant: library.openVariant)
        }
        .onDisappear {
            editor.close()
            library.session.editorClosed()
            // At once if no preview is being stored; otherwise once it is.
            library.session.catchUpPreviews()
        }
        .onChange(of: VariantChoice(key: keeper.id, variant: library.openVariant)) { editor.open(keeper.id, variant: library.openVariant) }
        // Its original found (Find Original…) or arrived from another device: open it for editing.
        .onChange(of: keeper.originalStatus) { if keeper.originalStatus.isAvailable { editor.retry() } }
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
                done()
            }
            return .handled
        }
        .onKeyPress(.return) {
            guard editor.cropping else { return .ignored }
            editor.cropping = false
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "\\aAcCeE"), phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            switch press.characters.lowercased() {
            case "\\": editor.showingOriginal.toggle()
            case "c": if editor.phase == .ready { editor.cropping.toggle() }
            case "e": done()
            default: editor.auto()
            }
            return .handled
        }
        .toolbar {
            // As the viewer's: ‹ › first, then (after the editor's own tools) More, Export… and the
            // mode button, Done where the viewer has Edit.
            ToolbarItem(placement: .navigation) {
                PagingButtons(index: position.index, count: position.count, scope: "photo of the day") { library.editorPage($0) }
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
            }
            ToolbarItemGroup {
                Toggle(isOn: $editor.cropping) { Label("Crop", systemImage: "crop.rotate") }
                    .disabled(editor.phase != .ready)
                    .help("Crop: the whole picture with the crop frame (C; ↵ when done)")
                Toggle(isOn: $editor.showingOriginal) { Label("Before", systemImage: "square.split.2x1") }
                    .disabled(editor.phase != .ready)
                    .help("Before and after (\\)")
            }
            ToolbarItem {
                Menu {
                    Button("Duplicate as Variant") { editor.duplicateAsVariant() }
                        .keyboardShortcut("d", modifiers: .command)
                    Divider()
                    Button("Reset to Original") { editor.resetAll() }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .disabled(editor.phase != .ready || editor.readOnly)
                .help("Duplicate as a variant, or reset the edit")
            }
            ToolbarItem {
                Button("Export…", systemImage: "square.and.arrow.up") { exportShown() }
                    .disabled(exportTarget == nil || exportDisabled)
                    .keyboardShortcut("e", modifiers: .command)
                    .help("Export this photo as edited (⌘E)")
            }
            ToolbarItem {
                EditModeButton(editing: true) { done() }
            }
        }
    }

    /// Back to the viewer, on the photo and variant edited last. Leaving saves (`onDisappear`).
    private func done() {
        library.editing = false
    }

    /// The variant open, as Export… exports it.
    private var exportTarget: ExportTarget? {
        (editor.photo ?? shown.map { VariantRef(key: keeper.id, id: $0.id) }).map { ExportTarget(key: $0.key, variant: $0.id) }
    }

    /// Exports the variant open, its latest change written first.
    private func exportShown() {
        guard let target = exportTarget else { return }
        Task {
            await editor.saveNow()
            export([target])
        }
    }

    private var position: (index: Int, count: Int) { library.dayPosition(of: keeper.id) ?? (0, 1) }

    /// The keeper and variant asked for: a change to either opens it in the editor.
    private struct VariantChoice: Equatable {
        let key: String
        let variant: UUID?
    }

    private var hints: some View {
        HStack(spacing: 14) {
            Text(editor.variantName.map { "\(editor.name) · \($0)" } ?? editor.name)
            Spacer()
            Text("← → next photo (saves)   A Auto   C crop   \\ before   ⌘Z undo   ⌘D new variant   click to zoom   E done")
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

/// The line between the photo and the panel, dragged to widen or narrow the panel (a
/// double-click puts it back). Drawn as the divider it replaces, with a wider grip.
struct PanelResizeHandle: View {
    @Binding var width: Double
    static let defaultWidth = 320.0
    static let range = 280.0...640.0
    @State private var startWidth: Double?

    var body: some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { g in
                            let start = startWidth ?? width
                            if startWidth == nil { startWidth = start }
                            // The panel is on the right: dragging left widens it.
                            width = min(max(start - g.translation.width, Self.range.lowerBound), Self.range.upperBound)
                        }
                        .onEnded { _ in startWidth = nil })
                    .onTapGesture(count: 2) { width = Self.defaultWidth }
            }
            .zIndex(1)
    }
}
