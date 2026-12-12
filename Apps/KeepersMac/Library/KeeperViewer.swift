import AppKit
import FujiDropKit
import SwiftUI

/// The gallery (docs/DESKTOP-PLAN.md › Library): the current photo large, over the film strip,
/// and editing it in the same screen: E (or Edit, last in the toolbar) slides the editor's panel
/// in beside the photo and turns Edit into Done; E, Esc or Done slides it out again. The grid's
/// other layout: the same selection, toolbar, menus and keys (`LibraryActions`); the strip selects
/// as the grid does. The editor adds its own tools and keys.
///
/// Below the photo: a line with the date, the camera's settings and the original's status,
/// then the film strip (moments, and the current keeper's variants). A photo whose original
/// isn't here can be looked at but not edited: the editor keeps it in view with why, and Find
/// Original… (`ViewOnlyBar`).
///
/// The editor's keys: `\` before (or hold Space), Y before and after side by side, ⌘Z / ⇧⌘Z undo and redo, ⌘D
/// duplicate as variant, A Auto, C crop, R mark the scopes' area.
struct KeeperViewer: View {
    @ObservedObject var model: MacLibraryModel
    /// Every action, the toolbar's and the menus' (`LibraryActions`).
    let actions: LibraryActions
    let keeper: LibraryListing.Keeper
    @FocusState private var focused: Bool
    /// Space held in the editor: the before shows, and what showed when it went down comes back
    /// when it's let go.
    @State private var beforeUnderSpace: Bool?
    /// The panel's width, dragged at its edge (`PanelResizeHandle`), kept between launches.
    @AppStorage("editorPanelWidth") private var panelWidth = PanelResizeHandle.defaultWidth

    /// Not watched here (each change while editing would redraw the whole screen): the editor's
    /// own views watch it.
    private var editor: MacEditorModel { actions.editor }

    private var shown: LibraryListing.VariantEntry? {
        keeper.variants.first { $0.id == model.currentVariant } ?? keeper.main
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
                // Anywhere on the photo or round it, in the gallery and the editor alike.
                .contentShape(Rectangle())
                .contextMenu { PhotoActionsMenu(actions: actions, clicked: keeper.id, surround: true) }
                if editing {
                    HStack(spacing: 0) {
                        PanelResizeHandle(width: $panelWidth)
                        EditorPanel(model: editor, presets: actions.presets)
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
            FilmStrip(model: model, actions: actions, current: keeper.id, currentVariant: shown?.id)
        }
        .animation(.snappy(duration: 0.3), value: editing)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        // Another day picked in the sidebar: the gallery stays, and ← → page it, not the sidebar.
        .onChange(of: model.scope) { focused = true }
        // The editor's own keys first; then the grid's and the gallery's (`libraryKeys`).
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
        // Hold Space: the photo without this edit, until it's let go.
        .onKeyPress(.space, phases: .all) { press in
            guard editing, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            switch press.phase {
            case .down where beforeUnderSpace == nil && editor.phase == .ready:
                beforeUnderSpace = editor.showingOriginal
                editor.showingOriginal = true
            case .up:
                if let was = beforeUnderSpace { editor.showingOriginal = was }
                beforeUnderSpace = nil
            default:
                break
            }
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "[]{}"), phases: [.down, .repeat]) { press in
            guard editing, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            let c = press.characters
            return editor.stepBrush(larger: c == "]" || c == "}", feather: c == "{" || c == "}") ? .handled : .ignored
        }
        .libraryKeys(actions)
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

    private var infoLine: some View {
        HStack(spacing: 14) {
            if let date = keeper.date { Text(date.formatted(date: .abbreviated, time: .shortened)) }
            if keeper.variants.count == 1, let shown {
                HStack(spacing: 3) {
                    Text(shown.name)
                    ExportMark(state: shown.state)
                }
                .contextMenu { PhotoActionsMenu(actions: actions, clicked: keeper.id) }
            }
            if let camera = keeper.camera.map(Self.cameraLine), !camera.isEmpty { Text(camera) }
            Spacer()
            originalStatus
            if editing {
                Image(systemName: "keyboard")
                    .help(Text(verbatim: "← → next photo (saves)   A Auto   C crop   R scopes area   \\ before (or hold Space)   Y split   ⌘Z undo   ⌘D new variant   click to zoom   E done"))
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

/// Every keeper the sidebar shows, in one strip moment by moment (a small gap between moments, a
/// wider one between days), kept centred on the current one, like the iPhone's day strip. It
/// selects as the grid does (`MacLibraryModel.select`: click, ⌘-click, ⇧-click), a keeper at a
/// time; selected frames are tinted, the current one outlined. The current keeper opens into its
/// variants when it has several: click one to show it. Right-click is the Library's menu.
struct FilmStrip: View {
    @ObservedObject var model: MacLibraryModel
    let actions: LibraryActions
    let current: String
    let currentVariant: UUID?

    private var days: [LibraryListing.Day] { model.shownDays }
    private var keepers: [String: LibraryListing.Keeper] { model.listing.keepers }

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

    /// A square thumbnail: outlined when it's the one shown, tinted when it's selected (as a
    /// grid tile is).
    private func thumb(_ entry: LibraryListing.VariantEntry?, highlighted: Bool, selected: Bool = false) -> some View {
        PreviewImage(entry: entry, pixels: 256)
            .frame(width: Self.cell, height: Self.cell)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 6).fill(Color.keepers.opacity(0.22)) }
                if highlighted || selected {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.keepers, lineWidth: highlighted ? 2.5 : 1.5)
                }
            }
    }

    private func frame(_ id: String) -> some View {
        let keeper = keepers[id]
        let variants = keeper?.variants.count ?? 0
        return thumb(keeper?.main, highlighted: id == current, selected: model.selection.contains(id))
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
            .onTapGesture { model.select(id, LibraryClick.extend(NSApp.currentEvent)) }
            .contextMenu { PhotoActionsMenu(actions: actions, clicked: id) }
            .help([keeper?.name, keeper?.date?.formatted(date: .omitted, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
    }

    private func variantGroup(_ variants: [LibraryListing.VariantEntry]) -> some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(variants) { v in
                VStack(spacing: 3) {
                    thumb(v, highlighted: v.id == currentVariant, selected: model.selection.contains(current))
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
                .onTapGesture { model.currentVariant = v.id }
                .contextMenu { PhotoActionsMenu(actions: actions, clicked: current, variant: v.id) }
            }
        }
        .padding(4)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}
