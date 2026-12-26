import AppKit
import LightsmithKit
import SwiftUI

/// What the sidebar picked: part of the library, or Import (the camera or card, and culling
/// one of its days). The library's own `Scope` stays about the library.
enum SidebarItem: Hashable {
    case library(MacLibraryModel.Scope)
    case importing
    case importDay(String)
}

/// The Library window (docs/DESKTOP-PLAN.md › Library): each day a collage in the sidebar, by
/// month; the photos as a grid (a tile per photo, in rows by day) or a gallery (one photo large,
/// over the film strip), with the editor's panel sliding in over the gallery; the store's state
/// in one footer line. The grid and the gallery are two ways of looking at the same photos: one
/// selection (`MacLibraryModel`), one set of actions, one toolbar and one set of keys
/// (`LibraryActions`).
struct LibraryBrowser: View {
    @ObservedObject var model: MacLibraryModel
    @ObservedObject var session: LibrarySession
    @ObservedObject var exports: MacExportQueue
    @ObservedObject var culling: CullingModel
    /// Every action on photos, and its sheets; its own views watch it.
    let actions: LibraryActions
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
                    if model.layout == .gallery, let key = model.current, let libraryPhoto = model.listing.libraryPhotos[key] {
                        // Viewing and editing alike: editing slides the editor's panel in.
                        LibraryPhotoViewer(model: model, actions: actions, libraryPhoto: libraryPhoto)
                    } else {
                        // A grid of its own for each scope, so each comes back scrolled where it was.
                        LibraryPhotoGrid(model: model, actions: actions)
                            .id(model.scope)
                    }
                }
                Divider()
                LibraryFooter(session: session, exports: exports, paste: actions.paste, saves: culling.saves)
            }
            .background(Neutral.window)
            .navigationTitle(title)
            .navigationSubtitle(subtitle)
            .toolbar {
                if case .library = item {
                    LibraryToolbar(actions: actions, model: model)
                } else if culling.connection != .none {
                    ToolbarItem {
                        Button("Eject", systemImage: "eject") { eject() }
                            .help("End the import: frames you didn't keep are removed from this Mac, and a card is ejected.")
                    }
                }
            }
        }
        .libraryActionsHost(actions)
        .sheet(isPresented: $model.showingShuffle) {
            MacShuffleCard(model: model, actions: actions)
        }
        // Done editing a photo opened from Shuffle: the card again, with the day done.
        .onChange(of: model.editing) { _, editing in
            guard !editing, model.editingFromShuffle else { return }
            model.editingFromShuffle = false
            model.showingShuffle = true
        }
        .confirmationDialog("Eject while keeping?", isPresented: $confirmEject) {
            Button("Eject Anyway", role: .destructive) { ImportActions.eject(culling) }
        } message: {
            Text("Some frames you kept are still being copied into the library. Ejecting now stops them; they stay picked and finish next time this card is opened.")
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

    /// The photo's name in the gallery, the scope's in the grid.
    private var title: String {
        switch item {
        case .library:
            guard model.layout == .gallery else { return model.scopeTitle }
            return model.current.flatMap { model.listing.libraryPhotos[$0]?.name } ?? model.scopeTitle
        case .importing: return "Import"
        case .importDay(let id): return culling.days.first { $0.id == id }?.title ?? "Import"
        }
    }

    /// "12 of 240" or "Editing · 12 of 240" in the gallery; "3 selected" in the grid.
    private var subtitle: String {
        guard case .library = item else { return "" }
        let selected = model.selection.count > 1 ? " · \(model.selection.count) selected" : ""
        guard model.layout == .gallery, let current = model.current, let i = model.position(of: current) else {
            return model.selection.isEmpty ? "" : "\(model.selection.count) selected"
        }
        let place = "\(i + 1) of \(model.pageOrder.count)" + selected
        return model.editing ? "Editing · \(place)" : place
    }

    /// Ejects, asking first while keeps are still being copied into the library.
    private func eject() {
        if culling.saves.progress?.phase == .saving { confirmEject = true } else { ImportActions.eject(culling) }
    }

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
                        Label("All Photos", systemImage: "photo.on.rectangle")
                        Spacer()
                        Text("\(model.listing.libraryPhotos.count)").foregroundStyle(.secondary).monospacedDigit()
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
                                    PreviewImage(entry: id.flatMap { model.listing.libraryPhotos[$0]?.main }, pixels: 400)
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
            .onChange(of: model.placeRestored) {
                if model.placeRestored, case .day = model.scope { proxy.scrollTo(SidebarItem.library(model.scope), anchor: .center) }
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

/// The grid: one tile per photo, in time order, in justified rows by day (as Photos does): each
/// picture keeps its own shape, and each full row fills the width. Selecting, the menu and the keys are the
/// gallery's too (`MacLibraryModel.select`, `PhotoActionsMenu`, `libraryKeys`); double-click
/// shows the gallery on the photo.
private struct LibraryPhotoGrid: View {
    @ObservedObject var model: MacLibraryModel
    let actions: LibraryActions
    @FocusState private var focused: Bool
    /// The days along the scrubber, laid out again only when they or the width change.
    @State private var timeline = LibraryTimeline()

    private struct TimelineLayout: Equatable { let width: CGFloat; let version: Int }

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
            } else if days.isEmpty, !model.filter.isEmpty {
                ContentUnavailableView {
                    Label("No Matches", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    if let name = model.similarName, !model.similarIndexed {
                        Text("More Like This needs \(name) indexed, and it isn't yet. The footer shows how far indexing has got.")
                    } else {
                        Text("No photos match the filters.")
                    }
                } actions: {
                    Button("Clear Filters") { model.filter = LibraryFilter() }
                }
            } else if days.isEmpty {
                ContentUnavailableView(model.session.firstSyncPending ? "Getting your library…" : "No Photos",
                                       systemImage: "photo.on.rectangle",
                                       description: Text(model.session.firstSyncPending
                                                         ? "Photos from your other devices are on their way."
                                                         : "Photos you keep on your iPhone or Mac show here."))
            } else {
                // The width is read outside the scroll view, so nothing inside it can change it.
                GeometryReader { geo in
                    let width = max(geo.size.width - 2 * margin, 200)
                    // Nothing holds the scroll: a binding (`scrollPosition`) was applied again
                    // on every redraw, and a click redraws, so the grid moved under the click.
                    ScrollViewReader { proxy in
                        ScrollView {
                            // Headers scroll with their day: pinned, the bar behind them was a grey
                            // slab over the photos scrolling under it.
                            LazyVStack(alignment: .leading, spacing: gap) {
                                ForEach(days) { day in
                                    Section {
                                        ForEach(rows(day, width: width)) { row in
                                            HStack(spacing: gap) {
                                                ForEach(row.tiles, id: \.id) { tile in
                                                    LibraryPhotoTile(libraryPhoto: model.listing.libraryPhotos[tile.id],
                                                               selected: model.isSelected(tile.id),
                                                               pixels: max(tile.width, row.height) > 300 ? 1024 : 512)
                                                        .equatable()
                                                        .frame(width: tile.width, height: row.height)
                                                        .onTapGesture { click(tile.id) }
                                                        .contextMenu { PhotoActionsMenu(actions: actions, clicked: tile.id) }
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
                        .pausesIndexingWhileScrolling(model.session)
                        // Opens where this scope was last scrolled to (or on the photo just
                        // viewed, after Back), and keeps that up to date as it scrolls. The row
                        // holding it is looked up, as rows regroup with the width.
                        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { rows in
                            // The topmost row showing: rows are named by their first photo.
                            if let top = rows.min(by: { (model.position(of: $0) ?? .max) < (model.position(of: $1) ?? .max) }) {
                                model.gridTop = top
                            }
                        }
                        .onAppear { place(days, width: width, proxy) }
                        .onChange(of: model.gridPlaced) { place(days, width: width, proxy) }
                        .onChange(of: width) { place(days, width: width, proxy) }
                        // In place of the scroll bar; a day's first row is its first photo's id.
                        .libraryScrubber(timeline, persistent: true) { id in
                            if let first = days.first(where: { $0.id == id })?.libraryPhotos.first {
                                proxy.scrollTo(first, anchor: .top)
                            }
                        }
                    }
                    .onChange(of: TimelineLayout(width: width, version: model.shownVersion), initial: true) {
                        timeline = layoutTimeline(days, width: width)
                    }
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.001).onTapGesture { model.clearSelection() })
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .libraryKeys(actions)
    }

    /// Scrolls to the row holding `model.gridTop`.
    private func place(_ days: [LibraryListing.Day], width: CGFloat, _ proxy: ScrollViewProxy) {
        if let row = model.gridTop.flatMap({ row(holding: $0, in: days, width: width) }) {
            proxy.scrollTo(row, anchor: .top)
        }
    }

    struct Tile {
        let id: String
        let width: CGFloat
    }
    struct Row: Identifiable { let id: String; let tiles: [Tile]; let height: CGFloat }

    /// The day's photos in rows `width` wide: tiles are added at `rowHeight` until the row is
    /// full, then the row is scaled to fill the width exactly. The last row keeps `rowHeight`.
    private func rows(_ day: LibraryListing.Day, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var pending: [(id: String, aspect: CGFloat)] = []
        func flush(fill: Bool) {
            guard !pending.isEmpty else { return }
            let gaps = gap * CGFloat(pending.count - 1)
            let aspects = pending.reduce(0) { $0 + $1.aspect }
            let height = fill ? (width - gaps) / aspects : rowHeight
            let tiles = pending.map { Tile(id: $0.id, width: ($0.aspect * height).rounded(.down)) }
            rows.append(Row(id: tiles[0].id, tiles: tiles, height: height.rounded(.down)))
            pending = []
            used = 0
        }
        var used: CGFloat = 0
        for id in day.libraryPhotos {
            // 3:2 until the preview is here; very tall or wide pictures are kept in bounds.
            let aspect = CGFloat(min(max(model.listing.libraryPhotos[id]?.main?.aspect ?? 1.5, 0.4), 3))
            used += (pending.isEmpty ? 0 : gap) + aspect * rowHeight
            pending.append((id, aspect))
            if used >= width { flush(fill: true) }
        }
        flush(fill: false)
        return rows
    }

    /// The days along the scrubber, each as tall as its header and rows (`LibraryTimeline`).
    private func layoutTimeline(_ days: [LibraryListing.Day], width: CGFloat) -> LibraryTimeline {
        LibraryTimeline(days.map { day in
            let rows = rows(day, width: width)
            return (day.id, day.date, Double(DayHeader.height + rows.reduce(0) { $0 + $1.height } + gap * CGFloat(rows.count + 1)))
        })
    }

    /// The id of the row showing the photo `id`.
    private func row(holding id: String, in days: [LibraryListing.Day], width: CGFloat) -> String? {
        guard let dayID = model.day(of: id), let day = days.first(where: { $0.id == dayID }) else { return nil }
        return rows(day, width: width).first { $0.tiles.contains { $0.id == id } }?.id
    }

    /// Reads the click itself, so a single click selects at once (no wait to see whether a
    /// second one follows) and ⇧ and ⌘ are seen as pressed.
    private func click(_ id: String) {
        focused = true
        let event = NSApp.currentEvent
        if (event?.clickCount ?? 1) >= 2 { model.showGallery(id); return }
        model.select(id, LibraryClick.extend(event))
    }
}

private struct DayHeader: View {
    let day: LibraryListing.Day

    /// As laid out: its padding and a line of headline text (the scrubber's days are this
    /// and their rows).
    static let height: CGFloat = 18 + 6 + 20

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(day.title).font(.headline)
            Spacer()
            Text("\(day.count) \(day.count == 1 ? "photo" : "photos")")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 18)
        .padding(.bottom, 6)
    }
}

/// A photo: its main variant at its own shape, and status only when it means something (✓ exported, ● changed since export,
/// ⚠ missing). Plain values, compared as they are (`.equatable()`), so a click redraws only the
/// tiles whose selection changed.
private struct LibraryPhotoTile: View, Equatable {
    let libraryPhoto: LibraryListing.LibraryPhoto?
    let selected: Bool
    /// The decode size, from the tile's size (the grid knows it).
    let pixels: Int

    var body: some View {
        PreviewImage(entry: libraryPhoto?.main, pixels: pixels)
            .overlay(alignment: .bottomTrailing) {
                if let state = libraryPhoto?.main?.state, state != .never { ExportMark(state: state).modifier(Badge()) }
            }
            .overlay {
                if libraryPhoto?.originalStatus == .missing {
                    Label("Original missing", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .padding(6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            }
            .overlay {
                if selected {
                    Rectangle().strokeBorder(Color.lightsmith, lineWidth: 3)
                    Rectangle().fill(Color.lightsmith.opacity(0.12))
                }
            }
            .contentShape(Rectangle())
            .help(caption)
    }

    /// "DSCF3617 · 6:52 PM · 3 variants".
    private var caption: String {
        let variants = libraryPhoto?.variants.count ?? 0
        return [libraryPhoto?.name, libraryPhoto?.date?.formatted(date: .omitted, time: .shortened),
                variants > 1 ? "\(variants) variants" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Footer

/// "Indexing 3,200 of 10,000" while the index is catching up.
private struct IndexFooterItem: View {
    @ObservedObject var indexer: LibraryIndexer

    var body: some View {
        if indexer.done < indexer.total {
            Divider().frame(height: 12)
            HStack(spacing: 8) {
                ProgressView(value: Double(indexer.done), total: Double(max(indexer.total, 1))).frame(width: 60)
                Text("\(indexer.running ? "Indexing" : "Indexed") \(indexer.done.formatted()) of \(indexer.total.formatted())")
                if !indexer.running, !indexer.passedOver.isEmpty {
                    Text("· \(left) left for later")
                        .foregroundStyle(.secondary)
                }
            }
            .help(help)
        }
    }

    private var left: String {
        indexer.passedOver.values.reduce(0, +).formatted()
    }

    private var help: String {
        var lines = ["Lightsmith reads what's in each photo for the filters and More Like This. It waits while you edit or scroll."]
        if !indexer.passedOver.isEmpty {
            lines.append("Left for later, tried again in a couple of minutes: "
                         + indexer.passedOver.sorted { $0.value > $1.value }.map { $0.key.describe($0.value) }.joined(separator: ", ") + ".")
        }
        return lines.joined(separator: "\n")
    }
}

/// A job (`Activity`) in the footer, after a divider: progress, its line, what failed (the
/// tooltip says which), and its buttons as links. It stays until closed.
struct ActivityFooterItem: View {
    let activity: Activity

    var body: some View {
        Divider().frame(height: 12)
        HStack(spacing: 8) {
            if activity.outcome == .running {
                if let p = activity.progress {
                    ProgressView(value: Double(p.done), total: Double(max(p.total, 1))).frame(width: 60)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            Text(activity.title + (activity.detail.map { " · \($0)" } ?? "")).lineLimit(1)
                .help(activity.hint ?? "")
            if let summary = activity.failureSummary {
                Text("· \(summary)").foregroundStyle(.orange).help(activity.failures.joined(separator: "\n"))
            }
            ForEach(Array(activity.actions.enumerated()), id: \.offset) { _, action in
                Button(action.title, action: action.perform).buttonStyle(.link)
            }
        }
    }
}

/// The store's state in one line, the export queue's progress, and the dots' legend.
struct LibraryFooter: View {
    @ObservedObject var session: LibrarySession
    @ObservedObject var exports: MacExportQueue
    let paste: PasteModel
    /// Keeps from culling on their way into the library.
    @ObservedObject var saves: KeepQueue

    var body: some View {
        HStack(spacing: 12) {
            Text(storeLine).lineLimit(1)
            if let keeping = saves.progress { ActivityFooterItem(activity: keeping.activity(saves)) }
            if let progress = exports.progress { ExportFooterItem(queue: exports, progress: progress) }
            IndexFooterItem(indexer: session.indexer)
            PasteFooterItem(paste: paste)
            Spacer()
            Text("● changed since export   ✓ exported").foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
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
