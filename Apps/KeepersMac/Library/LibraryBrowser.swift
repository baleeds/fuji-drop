import AppKit
import FujiDropKit
import SwiftUI

/// What the sidebar picked: part of the library, or Import (the camera or card, and culling
/// one of its days). The library's own `Scope` stays about the library.
enum SidebarItem: Hashable {
    case library(MacLibraryModel.Scope)
    case importing
    case importDay(String)
}

/// The Library window (docs/DESKTOP-PLAN.md › Library): each day a collage in the sidebar, by month;
/// one tile per moment in rows by day; the viewer over it; the store's state in one footer line.
struct LibraryBrowser: View {
    @ObservedObject var model: MacLibraryModel
    @ObservedObject var session: LibrarySession
    @ObservedObject var exports: MacExportQueue
    @ObservedObject var culling: CullingModel
    /// Passed on to the editor, which watches it itself.
    let editor: MacEditorModel
    /// Copy and paste of edits; its own views watch it.
    let paste: MacPasteModel
    @State private var exporting: [ExportTarget]?
    @State private var confirmEject = false
    /// Import or one of its days, while one's picked; otherwise the library's own scope shows.
    @State private var importItem: SidebarItem?
    private var item: SidebarItem { importItem ?? .library(model.scope) }

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(model: model, culling: culling, item: item, select: select, eject: eject)
                .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 360)
        } detail: {
            VStack(spacing: 0) {
                switch item {
                case .importDay(let id) where culling.connection != .none && culling.selectedDayID == id:
                    CullView(model: culling)
                case .importing, .importDay:
                    // Also when the day's session ended (ejected, another camera).
                    ImportScreen(model: culling, camera: culling.camera, openDay: { select(.importDay($0)) })
                case .library:
                    if let open = model.open, let keeper = model.listing.keepers[open] {
                        // Viewing and editing alike: editing slides the editor's panel in.
                        // Every export from here writes the edit's latest change first.
                        KeeperViewer(model: model, editor: editor, paste: paste, keeper: keeper,
                                     export: { targets in Task { await editor.saveNow(); exporting = targets } },
                                     exportDisabled: exports.isRunning)
                    } else {
                        // A grid of its own for each scope, so each comes back scrolled where it was.
                        MomentGrid(model: model, paste: paste, open: { model.openKeeper($0) }, export: { exporting = $0 },
                                   exportDisabled: exports.isRunning)
                            .id(model.scope)
                    }
                }
                Divider()
                LibraryFooter(session: session, exports: exports, paste: paste, saves: culling.saves)
            }
            .background(Neutral.window)
            .navigationTitle(title)
            .navigationSubtitle(subtitle)
            // The grid's and Import's own buttons. The viewer and the editor set their own, the
            // same ones in the same places (Export…, then Edit or Done last).
            .toolbar {
                if case .library = item {
                    if model.open == nil {
                        ToolbarItem {
                            // The selection is read only when clicked: building it scans every moment.
                            Button("Export…", systemImage: "square.and.arrow.up") { exporting = model.mainTargets(model.selectedKeepers) }
                                .disabled(model.selection.isEmpty || exports.isRunning)
                                .keyboardShortcut("e", modifiers: .command)
                                .help("Export the selected keepers (⌘E)")
                        }
                        // Edit stands on its own, as Done does in the editor.
                        ToolbarSpacer(.fixed)
                        ToolbarItem {
                            let key = model.keeperToEdit
                            EditModeButton(editing: false,
                                           help: key.flatMap { model.listing.keepers[$0]?.editHelp } ?? "Select a photo to edit it (E)") {
                                if let key { model.edit(key) }
                            }
                            .disabled(key == nil)
                        }
                    }
                } else if culling.connection != .none {
                    ToolbarItem {
                        Button("Eject", systemImage: "eject") { eject() }
                            .help("End the import: frames you didn't keep are removed from this Mac, and a card is ejected.")
                    }
                }
            }
        }
        .pasteSheet(paste) { [model] refs in Set(refs.compactMap { model.listing.keepers[$0.key]?.camera?.model }) }
        .sheet(item: Binding(get: { exporting.map(ExportRequest.init) }, set: { if $0 == nil { exporting = nil } })) { request in
            ExportSheet(targets: request.targets, queue: exports, model: model)
        }
        .confirmationDialog("Eject while keeping?", isPresented: $confirmEject) {
            Button("Eject Anyway", role: .destructive) { ImportActions.eject(culling) }
        } message: {
            Text("Some frames you kept are still being copied into the library. Ejecting now stops them; they stay picked and finish next time this card is opened.")
        }
        .alert("Couldn't do that", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button("OK") { model.failure = nil }
        } message: {
            Text(model.failure ?? "")
        }
    }

    /// The sidebar's choice: a library scope, Import, or a day to cull (which opens it and
    /// starts copying it).
    private func select(_ new: SidebarItem) {
        guard new != item else { return }
        switch new {
        case .library(let scope): importItem = nil; model.choose(scope)
        case .importDay(let id): importItem = new; culling.select(dayID: id)
        case .importing: importItem = new
        }
    }

    /// The photo's name, editing or not.
    private var title: String {
        switch item {
        case .library: return model.open.flatMap { model.listing.keepers[$0]?.name } ?? model.scopeTitle
        case .importing: return "Import"
        case .importDay(let id): return culling.days.first { $0.id == id }?.title ?? "Import"
        }
    }

    /// "12 of 240", or "Editing · 12 of 240".
    private var subtitle: String {
        guard case .library = item, let open = model.open, let i = model.position(of: open) else { return "" }
        let place = "\(i + 1) of \(model.pageOrder.count)"
        return model.editing ? "Editing · \(place)" : place
    }

    /// Ejects, asking first while keeps are still being copied into the library.
    private func eject() {
        if culling.saves.progress?.phase == .saving { confirmEject = true } else { ImportActions.eject(culling) }
    }

}

private struct ExportRequest: Identifiable {
    let targets: [ExportTarget]
    var id: String { targets.map { "\($0.key)/\($0.variant)" }.joined(separator: ",") }
}

// MARK: - Sidebar

private struct LibrarySidebar: View {
    @ObservedObject var model: MacLibraryModel
    @ObservedObject var culling: CullingModel
    let item: SidebarItem
    let select: (SidebarItem) -> Void
    let eject: () -> Void

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: Binding(get: { item }, set: { if let new = $0 { select(new) } })) {
                Section("Library") {
                    HStack {
                        Label("All Keepers", systemImage: "photo.on.rectangle")
                        Spacer()
                        Text("\(model.listing.keepers.count)").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .tag(SidebarItem.library(.all))
                }
                Section("Import") { importRows }
                ForEach(model.months) { month in
                    Section(month.title) {
                        ForEach(month.days) { day in
                            collageRow(.library(.day(day.id))) {
                                DayCollage(title: day.title, subtitle: day.count == 1 ? "1 kept" : "\(day.count) kept", samples: day.sampleIDs,
                                           selected: item == .library(.day(day.id))) { id in
                                    PreviewImage(entry: id.flatMap { model.listing.keepers[$0]?.main }, pixels: 400)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(Neutral.raised)
            // The day put back at launch, in view: it can be far down the list. Only then, so a
            // day clicked doesn't move under the pointer.
            .onChange(of: model.loaded) {
                if model.loaded, case .day = model.scope { proxy.scrollTo(SidebarItem.library(model.scope), anchor: .center) }
            }
        }
    }

    /// A day's collage: outlined when chosen, rather than the list's selection bar behind it.
    private func collageRow(_ tag: SidebarItem, @ViewBuilder _ collage: () -> some View) -> some View {
        collage()
            .id(tag)
            .padding(.vertical, 3)
            .selectionDisabled()
            .onTapGesture { select(tag) }
    }

    /// The camera or card, then its days (kept of shot), or a row to start importing.
    @ViewBuilder private var importRows: some View {
        if culling.connection == .none {
            Label(culling.fileStatus != nil ? "Reading the card…" : "Camera or Card", systemImage: "camera")
                .tag(SidebarItem.importing)
        } else {
            HStack {
                Label(culling.sourceTitle, systemImage: culling.source == .camera ? "camera" : "sdcard")
                if culling.connection == .reconnecting { Text("unplugged").font(.caption).foregroundStyle(.orange) }
                Spacer()
                Button { eject() } label: { Image(systemName: "eject").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .help("Eject")
            }
            .tag(SidebarItem.importing)
            ForEach(culling.days) { day in
                collageRow(.importDay(day.id)) {
                    DayCollage(title: day.title, subtitle: subtitle(day), samples: day.sampleIDs,
                               selected: item == .importDay(day.id)) { id in
                        ShotThumbnail(thumbnail: id.flatMap { culling.shots[$0]?.thumbnail })
                    }
                }
            }
        }
    }

    /// "240 shots · 12 kept".
    private func subtitle(_ day: CullingModel.Day) -> String {
        let kept = culling.keptCount(in: day.shotIDs)
        return [CullingModel.shotsLabel(day), kept > 0 ? "\(kept) kept" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Grid

/// One tile per moment, in justified rows by day (as Photos does): each picture keeps its own
/// shape, and each full row fills the width. Click selects, ⌘-click adds, ⇧-click extends,
/// ⌘A selects all; double-click or ↵ opens the viewer.
private struct MomentGrid: View {
    @ObservedObject var model: MacLibraryModel
    let paste: MacPasteModel
    let open: (String) -> Void
    let export: ([ExportTarget]) -> Void
    /// An export is running: another waits for it.
    let exportDisabled: Bool
    @FocusState private var focused: Bool
    @State private var anchor: String?

    /// How tall a row aims to be before it's stretched to fill the width.
    private let rowHeight: CGFloat = 230
    private let gap: CGFloat = 4
    /// Each side's margin. Together they leave room for a scroll bar, so one coming or going
    /// never changes the rows (the width is fixed from outside the scroll view).
    private let margin: CGFloat = 20

    var body: some View {
        let days = model.shownDays
        Group {
            if !model.loaded && model.session.library != nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if days.isEmpty {
                ContentUnavailableView(model.session.firstSyncPending ? "Getting your library…" : "No Keepers",
                                       systemImage: "photo.on.rectangle",
                                       description: Text(model.session.firstSyncPending
                                                         ? "Keepers from your other devices are on their way."
                                                         : "Keepers you keep on your iPhone or Mac show here."))
            } else {
                // The width is read outside the scroll view, so nothing inside it can change it.
                GeometryReader { geo in
                    let width = max(geo.size.width - 2 * margin, 200)
                    ScrollView {
                        // Headers scroll with their day: pinned, the bar behind them was a grey
                        // slab over the photos scrolling under it.
                        LazyVStack(alignment: .leading, spacing: gap) {
                            ForEach(days) { day in
                                Section {
                                    ForEach(rows(day, width: width)) { row in
                                        HStack(spacing: gap) {
                                            ForEach(row.tiles, id: \.id) { tile in
                                                MomentTile(keepers: tile.moment.compactMap { model.listing.keepers[$0] },
                                                           selected: model.selection.contains(tile.id),
                                                           pixels: max(tile.width, row.height) > 300 ? 1024 : 512)
                                                    .equatable()
                                                    .frame(width: tile.width, height: row.height)
                                                    .onTapGesture { click(tile.id, in: days) }
                                                    .contextMenu { tileMenu(tile) }
                                            }
                                        }
                                    }
                                } header: {
                                    DayHeader(day: day).frame(width: width)
                                }
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.horizontal, margin)
                        .padding(.bottom, margin)
                    }
                    // Opens where this scope was last scrolled to (or on the photo just
                    // viewed, after Back), and keeps that up to date as it scrolls. The row
                    // holding it is looked up, as rows regroup with the width.
                    .scrollPosition(id: Binding(get: { model.gridTop.flatMap { row(holding: $0, in: days, width: width) } },
                                                set: { if let row = $0 { model.gridTop = row } }),
                                    anchor: .top)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.001).onTapGesture { model.selection = [] })
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.return) {
            guard let first = model.selectedKeepers.first else { return .ignored }
            open(first)
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "e"), phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]),
                  let first = model.selectedKeepers.first else { return .ignored }
            model.edit(first)
            return .handled
        }
        .onKeyPress(characters: .init(charactersIn: "a"), phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            model.selection = Set(days.flatMap(\.moments).compactMap(\.first))
            return .handled
        }
        // ⌘C copies the one selected keeper's edit; ⌘V pastes onto every selected one.
        .pasteKeys(paste, source: { copySource }, targets: { model.mainVariants(model.selectedKeepers) }, undo: true)
    }

    /// Right-click on a moment: the same actions, in the same order, as the toolbar and the
    /// viewer (Open, Edit, Export…). On a selected moment, Export… takes the whole selection.
    @ViewBuilder private func tileMenu(_ tile: Tile) -> some View {
        Button("Open") { open(tile.id) }
        Button("Edit") { model.edit(tile.id) }
        Divider()
        let inSelection = model.selection.contains(tile.id) && model.selection.count > 1
        Button(inSelection ? "Export Selected…" : "Export…") {
            export(model.mainTargets(inSelection ? model.selectedKeepers : tile.moment))
        }
        .disabled(exportDisabled)
        Divider()
        // As Export: a paste lands on every keeper of the moments; a copy is of the moment's
        // first keeper, the one its tile shows.
        PasteMenuItems(paste: paste, source: inSelection ? nil : model.mainVariants([tile.id]).first,
                       count: inSelection ? model.selection.count : tile.moment.count, selected: inSelection) { [model] in
            model.mainVariants(inSelection ? model.selectedKeepers : tile.moment)
        }
    }

    /// What ⌘C copies: the main variant of the one moment selected's first keeper (several
    /// moments: nothing).
    private var copySource: VariantRef? {
        guard model.selection.count == 1, let first = model.selection.first else { return nil }
        return model.mainVariants([first]).first
    }

    struct Tile {
        let moment: [String]
        let width: CGFloat
        var id: String { moment[0] }
    }
    struct Row: Identifiable { let id: String; let tiles: [Tile]; let height: CGFloat }

    /// The day's moments in rows `width` wide: tiles are added at `rowHeight` until the row is
    /// full, then the row is scaled to fill the width exactly. The last row keeps `rowHeight`.
    private func rows(_ day: LibraryListing.Day, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var pending: [(moment: [String], aspect: CGFloat)] = []
        func flush(fill: Bool) {
            guard !pending.isEmpty else { return }
            let gaps = gap * CGFloat(pending.count - 1)
            let aspects = pending.reduce(0) { $0 + $1.aspect }
            let height = fill ? (width - gaps) / aspects : rowHeight
            let tiles = pending.map { Tile(moment: $0.moment, width: ($0.aspect * height).rounded(.down)) }
            rows.append(Row(id: tiles[0].id, tiles: tiles, height: height.rounded(.down)))
            pending = []
            used = 0
        }
        var used: CGFloat = 0
        for moment in day.moments where !moment.isEmpty {
            // 3:2 until the preview is here; very tall or wide pictures are kept in bounds.
            let aspect = CGFloat(min(max(model.listing.keepers[moment[0]]?.main?.aspect ?? 1.5, 0.4), 3))
            used += (pending.isEmpty ? 0 : gap) + aspect * rowHeight
            pending.append((moment, aspect))
            if used >= width { flush(fill: true) }
        }
        flush(fill: false)
        return rows
    }

    /// The id of the row showing the moment `id` heads.
    private func row(holding id: String, in days: [LibraryListing.Day], width: CGFloat) -> String? {
        guard let dayID = model.day(of: id), let day = days.first(where: { $0.id == dayID }) else { return nil }
        return rows(day, width: width).first { $0.tiles.contains { $0.id == id } }?.id
    }

    /// Reads the click itself, so a single click selects at once (no wait to see whether a
    /// second one follows) and ⇧ and ⌘ are seen as pressed.
    private func click(_ id: String, in days: [LibraryListing.Day]) {
        focused = true
        let event = NSApp.currentEvent
        if (event?.clickCount ?? 1) >= 2 { open(id); return }
        let flags = event?.modifierFlags ?? []
        if flags.contains(.command) {
            if model.selection.contains(id) { model.selection.remove(id) } else { model.selection.insert(id) }
            anchor = id
        } else if flags.contains(.shift), let anchor {
            let order = days.flatMap(\.moments).compactMap(\.first)
            guard let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: id) else { return }
            model.selection = Set(order[min(a, b)...max(a, b)])
        } else {
            model.selection = [id]
            anchor = id
        }
    }
}

private struct DayHeader: View {
    let day: LibraryListing.Day

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(day.title).font(.headline)
            Spacer()
            let moments = day.moments.count
            Text("\(day.count) \(day.count == 1 ? "keeper" : "keepers") · \(moments) \(moments == 1 ? "moment" : "moments")")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 18)
        .padding(.bottom, 6)
    }
}

/// A moment: its first keeper's main variant at its own shape, a stack count when it kept more
/// than one, and status only when it means something (✓ exported, ● changed since export,
/// ⚠ missing). Plain values, compared as they are (`.equatable()`), so a click redraws only the
/// tiles whose selection changed.
private struct MomentTile: View, Equatable {
    let keepers: [LibraryListing.Keeper]
    let selected: Bool
    /// The decode size, from the tile's size (the grid knows it).
    let pixels: Int

    var body: some View {
        PreviewImage(entry: keepers.first?.main, pixels: pixels)
            .overlay(alignment: .topTrailing) {
                if keepers.count > 1 { StackCount(count: keepers.count) }
            }
            .overlay(alignment: .bottomTrailing) {
                if let state = exportState { ExportMark(state: state).modifier(Badge()) }
            }
            .overlay {
                if keepers.contains(where: { $0.originalStatus == .missing }) {
                    Label("Original missing", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .padding(6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            }
            .overlay {
                if selected {
                    Rectangle().strokeBorder(Color.keepers, lineWidth: 3)
                    Rectangle().fill(Color.keepers.opacity(0.12))
                }
            }
            .contentShape(Rectangle())
            .help(caption)
    }

    /// ● if any keeper changed since its export, ✓ if all are exported, else none.
    private var exportState: ExportState? {
        let states = keepers.compactMap(\.main?.state)
        if states.contains(.changedSinceExport) { return .changedSinceExport }
        return !states.isEmpty && states.allSatisfy { $0 == .exported } ? .exported : nil
    }

    /// "DSCF3617 · 6:52 PM · 3 variants".
    private var caption: String {
        let first = keepers.first
        let variants = first?.variants.count ?? 0
        return [first?.name, first?.date?.formatted(date: .omitted, time: .shortened),
                variants > 1 ? "\(variants) variants" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Footer

/// The store's state in one line, the export queue's progress, and the dots' legend.
struct LibraryFooter: View {
    @ObservedObject var session: LibrarySession
    @ObservedObject var exports: MacExportQueue
    let paste: MacPasteModel
    /// Keeps from culling on their way into the library.
    @ObservedObject var saves: KeepQueue

    var body: some View {
        HStack(spacing: 12) {
            Text(storeLine).lineLimit(1)
            if let keeping = saves.progress {
                Divider().frame(height: 12)
                keepLine(keeping)
            }
            if let progress = exports.progress {
                Divider().frame(height: 12)
                ExportProgressLine(queue: exports, progress: progress)
            }
            PasteFooterItem(paste: paste)
            Spacer()
            Text("● changed since export   ✓ exported").foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder private func keepLine(_ p: KeepQueue.Progress) -> some View {
        switch p.phase {
        case .saving:
            ProgressView(value: Double(p.done), total: Double(max(p.total, 1))).frame(width: 60)
            Text("Keeping \(p.position) of \(p.total)")
        case .done:
            Text("Kept \(p.savedCount)")
            Button("Close") { saves.dismiss() }.buttonStyle(.link)
        case .partial, .stopped, .blocked:
            Text("Kept \(p.savedCount) of \(p.total)")
            if !p.failures.isEmpty {
                Text("· \(p.failures.count) failed").foregroundStyle(.orange)
                    .help(p.failures.map { "\($0.id): \($0.reason)" }.joined(separator: "\n"))
                Button("Retry") { saves.retryFailed() }.buttonStyle(.link)
            }
            Button("Close") { saves.dismiss() }.buttonStyle(.link)
        }
    }

    private var storeLine: String {
        let place = session.storeKind == .drive ? "Google Drive" : "Folder"
        if let problem = session.storeProblem {
            switch problem {
            case .signedOut: return "\(place) · signed out (Settings to sign in)"
            case .full: return "\(place) · full: originals wait on this Mac"
            case .unavailable(let reason): return "\(place) · can't reach it: \(reason)"
            }
        }
        if session.firstSyncPending { return "\(place) · getting your library…" }
        if session.originalsWaiting > 0 {
            return "\(place) · \(session.originalsWaiting) \(session.originalsWaiting == 1 ? "original" : "originals") uploading"
        }
        return "\(place) · up to date"
    }
}
