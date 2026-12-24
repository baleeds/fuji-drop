import LightsmithKit
import SwiftUI

/// The editor's side of the photo screen (`LibraryPhotoViewer`, docs/DESKTOP-PLAN.md › Editing): the
/// picture as the editor renders it, in the viewer's place, while the panel is in. Opens the
/// editor when it appears and closes it (saving) when the panel goes out; follows the viewer to
/// each photo and variant it shows. A photo whose original isn't here stays in view, with why
/// and Find Original… over it, and opens for editing once its original is found or arrives.
struct EditorStage: View {
    @ObservedObject var library: MacLibraryModel
    @ObservedObject var editor: MacEditorModel
    let libraryPhoto: LibraryListing.LibraryPhoto
    /// The Library's preview of the variant, shown until the editor's first picture.
    let placeholder: LibraryListing.VariantEntry?
    @Environment(\.claudeConnection) private var claude

    var body: some View {
        ZStack {
            EditorCanvas(model: editor, picture: editor.picture, placeholder: placeholder)
            if let conflict = editor.conflict { ConflictBar(model: editor, conflict: conflict) }
            if case .failed(let reason) = editor.phase {
                ViewOnlyBar(libraryPhoto: libraryPhoto, reason: reason,
                            findOriginal: { library.findOriginal(of: libraryPhoto.id) }, retry: { editor.retry(libraryPhoto.id) })
            }
        }
        // An overlay, not a layer of the ZStack: it takes the stage's size and never sets it. As a
        // layer, the question's wrapped text, measured at a sliver of width, made the stage (and
        // with it the panel's row) far taller than the window, pushing the sliders out of view.
        .overlay {
            ClaudeProposalMark(model: editor)
            if let claude { ClaudeEditorOverlay(connection: claude, access: claude.access, photoKey: libraryPhoto.id) }
        }
        .autoMissSheet($editor.autoMissRequest) { editor.writeAutoMiss($0, counted: $1, note: $2) }
        .onAppear {
            library.session.editorOpened()
            let library = self.library, editor = self.editor
            // Loaded ahead: the photos ← → go to next, as the viewer pages.
            editor.neighbours = { [weak library, weak editor] in
                guard let library, let key = editor?.photo?.key ?? library.current else { return [] }
                return [1, -1, 2].compactMap { library.neighbour(of: key, step: $0) }
            }
            editor.open(libraryPhoto.id, variant: library.currentVariant)
        }
        .onDisappear {
            editor.close()
            library.session.editorClosed()
            // At once if no preview is being stored; otherwise once it is.
            library.session.catchUpPreviews()
        }
        .onChange(of: VariantChoice(key: libraryPhoto.id, variant: library.currentVariant)) { editor.open(libraryPhoto.id, variant: library.currentVariant) }
        // Its original found (Find Original…) or arrived from another device: open it for editing.
        .onChange(of: libraryPhoto.originalStatus) { if libraryPhoto.originalStatus.isAvailable { editor.retry(libraryPhoto.id) } }
        // A duplicate made here: the viewer follows to it.
        .onChange(of: editor.photo) { if let p = editor.photo, p.key == libraryPhoto.id, library.currentVariant != p.id { library.currentVariant = p.id } }
    }

    /// The photo and variant asked for: a change to either opens it in the editor.
    private struct VariantChoice: Equatable {
        let key: String
        let variant: UUID?
    }
}

/// The editor's own toolbar buttons, which join the photo screen's while the panel is in. Each
/// watches the editor itself, so the screen around them doesn't redraw on every change.
struct EditorToolbarButton: View {
    enum Kind { case undo, redo, frame(MacEditorModel.FrameTool), before, split }
    let kind: Kind
    @ObservedObject var editor: MacEditorModel

    private static let undo = KeyboardShortcut("z", modifiers: .command)
    private static let redo = KeyboardShortcut("z", modifiers: [.command, .shift])

    var body: some View {
        switch kind {
        case .undo:
            // ⌘Z while a name is typed: the field's undo, not the edit's.
            Button("Undo", systemImage: "arrow.uturn.backward") { if !TextKeys.handled(Self.undo) { editor.undo() } }
                .keyboardShortcut(Self.undo)
                .disabled(!editor.canUndo)
                .help("Undo (⌘Z)")
        case .redo:
            Button("Redo", systemImage: "arrow.uturn.forward") { if !TextKeys.handled(Self.redo) { editor.redo() } }
                .keyboardShortcut(Self.redo)
                .disabled(!editor.canRedo)
                .help("Redo (⇧⌘Z)")
        case .frame(let tool):
            // Gold while its tool is on; pressed again, its Done.
            Toggle(isOn: Binding(get: { editor.frameTool == tool }, set: { _ in editor.startTool(tool) })) {
                Label(tool.tool.rawValue, systemImage: tool.tool.systemImage)
            }
            .tint(Color.lightsmith)
            .disabled(editor.phase != .ready || editor.proposal != nil || (tool == .remove && editor.readOnly))
            .help(tool == .crop ? "Crop, rotate and straighten (C; ↵ or C again when done)"
                  : "Remove things from the picture (R; R again when done)")
        case .before:
            Toggle(isOn: shiftable(\.showingOriginal)) { Label("Before", systemImage: "circle.lefthalf.filled") }
                .disabled(editor.phase != .ready)
                // Verbatim: as Markdown, "\\)" is an escaped ")" and the key vanished.
                .help(Text(verbatim: "Before: the page shown as its Reset would leave it (\\, or hold Space); ⇧ for the whole photo before this edit"))
        case .split:
            Toggle(isOn: shiftable(\.comparing)) { Label("Split", systemImage: "square.split.2x1") }
                .disabled(editor.phase != .ready)
                .help("Before and after side by side, Before for the page shown: drag the line between them (Y); ⇧ for the whole photo")
        }
    }

    /// Before's or Split's button: a click toggles it for the page shown, a ⇧-click for the whole
    /// photo (`MacEditorModel.toggle`).
    private func shiftable(_ shown: ReferenceWritableKeyPath<MacEditorModel, Bool>) -> Binding<Bool> {
        Binding(get: { editor[keyPath: shown] },
                set: { _ in editor.toggle(shown, whole: NSEvent.modifierFlags.contains(.shift)) })
    }
}

/// The editor's part of the toolbar's ⋯ while the panel is in.
struct EditorMenuItems: View {
    @ObservedObject var editor: MacEditorModel

    var body: some View {
        Button("Duplicate as Variant") { editor.duplicateAsVariant() }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(!editable)
        Button("Undo Changes") { editor.undoChanges() }
            .disabled(!editable || editor.refinery != nil || !editor.canUndoChanges)
            .help("Back to the edit as the photo opened (one step: it can be undone)")
        Button("Reset to Original") { editor.resetAll() }
            .disabled(!editable)
        Divider()
        Button("Mark Auto Miss…") { editor.askAutoMiss() }
            .disabled(!editor.canMarkAutoMiss)
            .help("Auto missed this one: mark your fix so far, for Auto's report")
        Button(editor.regeneratingMasks ? "Regenerating Masks…" : "Regenerate All Masks") { editor.regenerateMasks() }
            .disabled(!editor.canRegenerateMasks)
            .help("Find this photo's masks again, for every variant")
    }

    private var editable: Bool { editor.phase == .ready && !editor.readOnly }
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
    static let defaultWidth = 340.0
    /// Narrower, the scope names and the tool tabs wrap.
    static let range = 320.0...640.0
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
