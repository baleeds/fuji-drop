import AppKit
import FujiDropKit
import SwiftUI

/// One keeper, large (docs/DESKTOP-PLAN.md › Library), and editing it, in one screen: E (or
/// Edit, last in the toolbar) slides the editor's panel in beside the photo and turns Edit into
/// Done; E, Esc or Done slides it out again. Nothing else moves: ← → page through everything the
/// sidebar shows (All Keepers: every keeper) either way (in the editor every change saves
/// itself first), the line under the photo and the film strip stay, and Back goes to the grid.
/// Only the editor's own tools (undo, crop, before) join the toolbar while it's in.
///
/// Below the photo: a line with the date, the camera's settings and the original's status,
/// then the film strip (moments, and the shown keeper's variants). A photo whose original isn't
/// here can be looked at but not edited: the editor keeps it in view with why, and Find
/// Original… (`ViewOnlyBar`).
///
/// Keys: ← → page, E edit or done, Esc done or back, ⌘E export, ⌘⌫ delete (viewing). Editing:
/// `\` before, Y before and after side by side, ⌘Z / ⇧⌘Z undo and redo, ⌘D duplicate as variant, A Auto, C crop, R mark the
/// scopes' area.
struct KeeperViewer: View {
    @ObservedObject var model: MacLibraryModel
    /// Not watched here (each change while editing would redraw the whole screen): the editor's
    /// own views watch it.
    let editor: MacEditorModel
    /// Copy and paste: ⌘C and ⌘V on the photo shown (or open in the editor).
    let paste: MacPasteModel
    let keeper: LibraryListing.Keeper
    /// Writes the edit's latest change first, while editing.
    let export: ([ExportTarget]) -> Void
    /// An export is running: another waits for it.
    let exportDisabled: Bool
    @FocusState private var focused: Bool
    @State private var renaming: LibraryListing.VariantEntry?
    @State private var newName = ""
    @State private var confirmDelete: DeleteRequest?
    /// The panel's width, dragged at its edge (`PanelResizeHandle`), kept between launches.
    @AppStorage("editorPanelWidth") private var panelWidth = PanelResizeHandle.defaultWidth

    private enum DeleteRequest: Identifiable {
        case variant(LibraryListing.VariantEntry), keeper
        var id: String {
            switch self {
            case .variant(let v): return v.id.uuidString
            case .keeper: return "keeper"
            }
        }
    }

    private var shown: LibraryListing.VariantEntry? {
        keeper.variants.first { $0.id == model.openVariant } ?? keeper.main
    }

    private var editing: Bool { model.editing }
    @AppStorage(PhotoSurround.backdropKey) private var backdrop = PhotoSurround.Backdrop.dark
    @AppStorage(PhotoSurround.marginKey) private var margin = PhotoSurround.defaultMargin

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // A neutral grey (Settings › General), kept out of the safe area: black that
                // filled it ran under the translucent sidebar. The same margin as the editor's
                // picture, so the photo doesn't jump between them.
                Group {
                    if editing {
                        EditorStage(library: model, editor: editor, keeper: keeper, placeholder: shown)
                    } else {
                        PreviewImage(entry: shown, pixels: Self.pixels, contentMode: .fit)
                            .padding(margin)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(backdrop.color, ignoresSafeAreaEdges: [])
                // Anywhere on the photo or round it, in the viewer and the editor alike.
                .contentShape(Rectangle())
                .contextMenu {
                    if !editing, let shown { menu(shown); Divider() }
                    SurroundMenu()
                }
                if editing {
                    HStack(spacing: 0) {
                        PanelResizeHandle(width: $panelWidth)
                        EditorPanel(model: editor)
                            // A width kept from when the panel could be narrower comes up to the least.
                            .frame(width: min(max(panelWidth, PanelResizeHandle.range.lowerBound),
                                              PanelResizeHandle.range.upperBound))
                    }
                    .transition(.move(edge: .trailing))
                }
            }
            .clipped()
            // Only while viewing: the editor loads its own neighbours ahead.
            .task(id: PreloadKey(key: keeper.id, editing: editing)) {
                if !editing { await preloadNeighbours() }
            }
            // The photo's details right under it, then the strip.
            infoLine
            Divider()
            FilmStrip(days: model.shownDays, keepers: model.listing.keepers,
                      current: keeper.id, currentVariant: shown?.id,
                      selectKeeper: { model.openKeeper($0) }, selectVariant: { model.openVariant = $0 }, menu: menu)
        }
        .animation(.snappy(duration: 0.3), value: editing)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        // Another day picked in the sidebar: the viewer stays, and ← → page it, not the sidebar.
        .onChange(of: model.scope) { focused = true }
        .onKeyPress(.leftArrow) { model.page(-1); return .handled }
        .onKeyPress(.rightArrow) { model.page(1); return .handled }
        .onKeyPress(.escape) {
            if !editing {
                model.closeViewer()
            } else if !editor.cancelMode() {
                model.editing = false
            }
            return .handled
        }
        .onKeyPress(.return) {
            guard editing else { return .ignored }
            if editor.isSelectingObject {
                // As its Done: not while Vision's working on a click.
                if !editor.selecting { editor.doneSelecting() }
                return .handled
            }
            if editor.isRemoving {
                // As its Remove.
                editor.removeMarked()
                return .handled
            }
            guard editor.cropping else { return .ignored }
            editor.cropping = false
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "eE"), phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            toggleEditing()
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "\\aAcCrRyY"), phases: .down) { press in
            guard editing, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            switch press.characters.lowercased() {
            case "\\": if editor.phase == .ready { editor.showingOriginal.toggle() }
            case "c": if editor.phase == .ready { editor.cropping.toggle() }
            case "r": if editor.phase == .ready, !editor.cropping { editor.selectingScopeRegion.toggle() }
            case "y": if editor.phase == .ready { editor.comparing.toggle() }
            default: editor.auto()
            }
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "[]{}"), phases: [.down, .repeat]) { press in
            guard editing, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            let c = press.characters
            return editor.stepBrush(larger: c == "]" || c == "}", feather: c == "{" || c == "}") ? .handled : .ignored
        }
        // In the editor ⌘Z is the editor's: a paste there is one of its steps.
        .pasteKeys(paste, source: { pasteRef }, targets: { pasteTargets }, undo: !editing)
        .onKeyPress(.delete, phases: .down) { press in
            guard !editing, press.modifiers == .command else { return .ignored }
            confirmDelete = .keeper
            return .handled
        }
        .toolbar {
            // Back and ‹ › on the left, More, Export… and Edit or Done on the right, whether
            // editing or not; the editor's own tools come in between while it's in.
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.backward") { model.closeViewer() }
                    .help("Back to the Library (Esc when not editing)")
            }
            ToolbarItem(placement: .navigation) {
                PagingButtons(index: model.position(of: keeper.id) ?? 0, count: model.pageOrder.count) { model.page($0) }
            }
            if editing {
                ToolbarItemGroup {
                    EditorToolbarButton(kind: .undo, editor: editor)
                    EditorToolbarButton(kind: .redo, editor: editor)
                }
                ToolbarItemGroup {
                    EditorToolbarButton(kind: .crop, editor: editor)
                    EditorToolbarButton(kind: .before, editor: editor)
                    EditorToolbarButton(kind: .split, editor: editor)
                }
            }
            ToolbarItem {
                Menu {
                    if editing {
                        EditorMenuItems(editor: editor)
                        Divider()
                    }
                    PasteMenuItems(paste: paste, source: pasteRef, count: pasteTargets.count) { pasteTargets }
                    Divider()
                    if let shown { moreMenu(shown) }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .help(editing ? "Duplicate as a variant, reset the edit, rename, make main"
                              : "Rename, make main, find the original, delete")
            }
            ToolbarItem {
                Button("Export…", systemImage: "square.and.arrow.up") {
                    if let shown { export([ExportTarget(key: keeper.id, variant: shown.id)]) }
                }
                    .disabled(shown == nil || exportDisabled)
                    .keyboardShortcut("e", modifiers: .command)
                    .help(editing ? "Export this photo as edited (⌘E)" : "Export the photo shown (⌘E)")
            }
            // Edit, like Done, stands on its own rather than in Export…'s glass.
            ToolbarSpacer(.fixed)
            ToolbarItem {
                EditModeButton(editing: editing, help: keeper.editHelp) { toggleEditing() }
            }
        }
        .alert("Rename Variant", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let renaming { model.renameVariant(renaming.id, of: keeper.id, to: newName) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            presenting: confirmDelete) { request in
            Button("Delete", role: .destructive) {
                switch request {
                case .variant(let v): model.deleteVariant(v.id, of: keeper.id)
                case .keeper: model.deleteKeeper(keeper.id)
                }
            }
        } message: { request in
            switch request {
            case .variant: Text("It's deleted on every device. Files you exported stay where you put them.")
            case .keeper: Text("Its original and every variant are deleted on every device. Files you exported stay where you put them.")
            }
        }
    }

    private static let pixels = 1920

    private struct PreloadKey: Equatable {
        let key: String
        let editing: Bool
    }

    /// The keepers either side, decoded while this one is looked at, so ← → don't flash.
    /// Moving on cancels what hasn't started.
    private func preloadNeighbours() async {
        func main(_ step: Int) -> LibraryListing.VariantEntry? {
            model.neighbour(of: keeper.id, step: step).flatMap { model.listing.keepers[$0]?.main }
        }
        async let next: Void = PreviewImage.preload(main(1), pixels: Self.pixels)
        async let previous: Void = PreviewImage.preload(main(-1), pixels: Self.pixels)
        _ = await (next, previous)
    }

    private var deleteTitle: String {
        switch confirmDelete {
        case .variant(let v)?: return "Delete “\(v.name)”?"
        default: return "Delete \(keeper.name)?"
        }
    }

    /// The editor's panel in or out, on the variant shown. A photo without its original opens
    /// there too: the picture stays, with the reason and Find Original… over it. Going out
    /// saves (`EditorStage` closes the editor).
    private func toggleEditing() {
        // The variant shown, named: `openVariant` can still name one another device deleted
        // (the viewer then shows the main one).
        if editing { model.editing = false } else { model.edit(keeper.id, variant: shown?.id) }
    }

    /// Right-click on the photo or a variant: Edit and Export… first, then the toolbar's ⋯.
    @ViewBuilder private func menu(_ variant: LibraryListing.VariantEntry) -> some View {
        if !editing {
            Button("Edit") { model.edit(keeper.id, variant: variant.id) }
        }
        Button("Export…") { export([ExportTarget(key: keeper.id, variant: variant.id)]) }.disabled(exportDisabled)
        Divider()
        let ref = VariantRef(key: keeper.id, id: variant.id)
        PasteMenuItems(paste: paste, source: ref, count: 1) { [ref] }
        Divider()
        moreMenu(variant)
    }

    /// The variant ⌘C and ⌘V work on: the one open in the editor, else the one shown.
    private var pasteRef: VariantRef? {
        if editing { return editor.photo }
        return shown.map { VariantRef(key: keeper.id, id: $0.id) }
    }

    private var pasteTargets: [VariantRef] { pasteRef.map { [$0] } ?? [] }

    /// The toolbar's ⋯: what else can be done to the variant shown and its keeper. Deleting
    /// waits until the editor is out (it holds the variant open).
    @ViewBuilder private func moreMenu(_ variant: LibraryListing.VariantEntry) -> some View {
        Button(keeper.variants.count > 1 ? "Rename “\(variant.name)”…" : "Rename…") { newName = variant.name; renaming = variant }
        Button("Make Main") { model.makeMain(variant.id, of: keeper.id) }.disabled(variant.isMain)
        if keeper.originalStatus == .missing {
            Divider()
            Button("Find Original…") { model.findOriginal(of: keeper.id) }
        }
        if !editing {
            Divider()
            if keeper.variants.count > 1 {
                Button("Delete “\(variant.name)”…", role: .destructive) { confirmDelete = .variant(variant) }
            }
            Button("Delete Keeper…", role: .destructive) { confirmDelete = .keeper }
                .keyboardShortcut(.delete, modifiers: .command)
        }
    }

    private var infoLine: some View {
        HStack(spacing: 14) {
            if let date = keeper.date { Text(date.formatted(date: .abbreviated, time: .shortened)) }
            if keeper.variants.count == 1, let shown {
                HStack(spacing: 3) {
                    Text(shown.name)
                    ExportMark(state: shown.state)
                }
                .contextMenu { menu(shown) }
            }
            if let camera = keeper.camera.map(Self.cameraLine), !camera.isEmpty { Text(camera) }
            Spacer()
            originalStatus
            if editing {
                Image(systemName: "keyboard")
                    .help("← → next photo (saves)   A Auto   C crop   R scopes area   \\ before   Y split   ⌘Z undo   ⌘D new variant   click to zoom   E done")
                    .transition(.opacity)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var originalStatus: some View {
        switch keeper.originalStatus {
        case .onDevice: EmptyView()
        case .inCloud: Label("Original in the cloud", systemImage: "icloud").help("Editing and exporting full size download it first")
        case .waitingToUpload: Label("Original uploading", systemImage: "arrow.up.circle")
        case .missing:
            HStack(spacing: 6) {
                Label("Original missing", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                // While editing, the bar over the photo has it.
                if !editing { Button("Find Original…") { model.findOriginal(of: keeper.id) } }
            }
            .help("Editing and full-size export need the original RAW")
        case .notArrivedYet: Label("Original on its way", systemImage: "clock").help("Editing waits for it")
        }
    }

    /// "X-T1 · 35 mm · f/2 · 1/250 s · ISO 400", "Nikon D7200 · …".
    static func cameraLine(_ c: CameraInfo) -> String {
        var parts: [String] = []
        if c.model != nil { parts.append(Cameras.profile(make: c.make, model: c.model).displayName) }
        if let f = c.focalLength { parts.append("\(Int(f.rounded())) mm") }
        if let a = c.aperture { parts.append("f/" + a.formatted(.number.precision(.fractionLength(0...1)))) }
        if let t = c.exposureTime {
            parts.append(t >= 1 ? "\(t.formatted(.number.precision(.fractionLength(0...1)))) s" : "1/\(Int((1 / t).rounded())) s")
        }
        if let iso = c.iso { parts.append("ISO \(iso)") }
        return parts.joined(separator: " · ")
    }
}

/// The keepers the viewer pages through, in one strip moment by moment (a small gap between
/// moments, a wider one between days), kept centred on the one shown, like the iPhone's day
/// strip. The keeper shown opens into its variants when it has several: click one to show it,
/// right-click to rename, make main or delete. Other keepers with variants carry a stack count.
struct FilmStrip<Menu: View>: View {
    let days: [LibraryListing.Day]
    let keepers: [String: LibraryListing.Keeper]
    let current: String
    let currentVariant: UUID?
    let selectKeeper: (String) -> Void
    let selectVariant: (UUID) -> Void
    @ViewBuilder let menu: (LibraryListing.VariantEntry) -> Menu

    private static var cell: CGFloat { 64 }
    /// One height whether or not the keeper shown opens into its variants (thumbnail, name),
    /// so the photo above doesn't resize while paging.
    private static var height: CGFloat { 104 }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(alignment: .center, spacing: 0) {
                    ForEach(days) { day in
                        ForEach(Array(day.moments.enumerated()), id: \.element.first) { index, moment in
                            HStack(alignment: .center, spacing: 3) {
                                ForEach(moment, id: \.self) { id in
                                    let variants = keepers[id]?.variants ?? []
                                    Group {
                                        if id == current, variants.count > 1 { variantGroup(variants) } else { frame(id) }
                                    }
                                    .id(id)
                                }
                            }
                            // A small gap between moments, a wider one before each day.
                            .padding(.leading, index == 0 ? 28 : 12)
                        }
                    }
                }
                .padding(.trailing, 12)
            }
            .scrollIndicators(.never)
            .frame(height: Self.height)
            .onAppear { proxy.scrollTo(current, anchor: .center) }
            .onChange(of: current) { withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(current, anchor: .center) } }
        }
    }

    /// A square thumbnail, outlined when it's the one shown.
    private func thumb(_ entry: LibraryListing.VariantEntry?, highlighted: Bool) -> some View {
        PreviewImage(entry: entry, pixels: 256)
            .frame(width: Self.cell, height: Self.cell)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                if highlighted { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.keepers, lineWidth: 2.5) }
            }
    }

    private func frame(_ id: String) -> some View {
        let keeper = keepers[id]
        let variants = keeper?.variants.count ?? 0
        return thumb(keeper?.main, highlighted: id == current)
            .overlay(alignment: .bottomTrailing) {
                if variants > 1 {
                    StackCount(count: variants, compact: true)
                } else if let state = keeper?.main?.state, state != .never {
                    ExportMark(state: state).modifier(Badge(compact: true))
                }
            }
            .overlay(alignment: .bottomLeading) {
                if keeper?.originalStatus == .missing {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(.yellow)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .padding(3)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selectKeeper(id) }
            .help([keeper?.name, keeper?.date?.formatted(date: .omitted, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
    }

    private func variantGroup(_ variants: [LibraryListing.VariantEntry]) -> some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(variants) { v in
                VStack(spacing: 3) {
                    thumb(v, highlighted: v.id == currentVariant)
                    HStack(spacing: 2) {
                        if v.isMain { Image(systemName: "star.fill").font(.system(size: 7)) }
                        Text(v.name).lineLimit(1)
                        ExportMark(state: v.state)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(v.id == currentVariant ? .primary : .secondary)
                    .frame(maxWidth: Self.cell)
                }
                .contentShape(Rectangle())
                .onTapGesture { selectVariant(v.id) }
                .contextMenu { menu(v) }
            }
        }
        .padding(4)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}
