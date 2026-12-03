import AppKit
import FujiDropKit
import SwiftUI

/// The Library window (docs/DESKTOP-PLAN.md › Library): years, months and days in the sidebar;
/// one tile per moment in rows by day; the viewer over it; the store's state in one footer line.
struct LibraryBrowser: View {
    @ObservedObject var model: MacLibraryModel
    @ObservedObject var session: LibrarySession
    @ObservedObject var exports: MacExportQueue
    @State private var exporting: [ExportTarget]?

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(model: model)
                .navigationSplitViewColumnWidth(min: 180, ideal: 210)
        } detail: {
            VStack(spacing: 0) {
                if let open = model.open, let keeper = model.listing.keepers[open] {
                    KeeperViewer(model: model, keeper: keeper, export: { exporting = $0 })
                } else {
                    MomentGrid(model: model, open: { model.openKeeper($0) })
                }
                Divider()
                LibraryFooter(session: session, exports: exports)
            }
            .navigationTitle(model.open.flatMap { model.listing.keepers[$0]?.name } ?? model.scopeTitle)
            .toolbar {
                ToolbarItem {
                    Button("Export…", systemImage: "square.and.arrow.up") { exporting = currentTargets }
                        .disabled(currentTargets.isEmpty || exports.isRunning)
                        .keyboardShortcut("e", modifiers: .command)
                        .help("Export the selected keepers (⌘E)")
                }
            }
        }
        .sheet(item: Binding(get: { exporting.map(ExportRequest.init) }, set: { if $0 == nil { exporting = nil } })) { request in
            ExportSheet(targets: request.targets, queue: exports, model: model)
        }
        .alert("Couldn't do that", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button("OK") { model.failure = nil }
        } message: {
            Text(model.failure ?? "")
        }
    }

    /// What Export… exports: the variant on screen in the viewer, else the selected moments'
    /// keepers (each one's main variant).
    private var currentTargets: [ExportTarget] {
        if let open = model.open, let keeper = model.listing.keepers[open] {
            let id = model.openVariant ?? keeper.mainVariant
            return [ExportTarget(key: open, variant: id)]
        }
        return model.selectedKeepers.compactMap { key in
            model.listing.keepers[key].map { ExportTarget(key: key, variant: $0.mainVariant) }
        }
    }
}

private struct ExportRequest: Identifiable {
    let targets: [ExportTarget]
    var id: String { targets.map { "\($0.key)/\($0.variant)" }.joined(separator: ",") }
}

// MARK: - Sidebar

private struct LibrarySidebar: View {
    @ObservedObject var model: MacLibraryModel
    /// Months showing their days.
    @State private var expanded: Set<String> = []

    var body: some View {
        // Written only when the choice really changes: writing the same value back (the list
        // does when focus moves) rebuilds everything for nothing.
        List(selection: Binding(get: { model.scope }, set: { new in
            guard let new, new != model.scope else { return }
            model.scope = new
            if case .month(let y, let m) = new { expanded.insert("\(y)-\(m)") }
            if model.open != nil { model.open = nil }
        })) {
            Section("Library") {
                row("All Keepers", count: model.listing.keepers.count, symbol: "photo.on.rectangle")
                    .tag(MacLibraryModel.Scope.all)
            }
            ForEach(model.years) { year in
                Section(String(year.year)) {
                    ForEach(year.months) { month in
                        monthRow(month)
                            .tag(MacLibraryModel.Scope.month(year: month.year, month: month.month))
                        if expanded.contains(month.id) {
                            ForEach(month.days) { day in
                                row(shortTitle(day), count: day.count, symbol: nil)
                                    .padding(.leading, 18)
                                    .tag(MacLibraryModel.Scope.day(day.id))
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    /// A month with its own chevron (a disclosure group inside a selectable row drew its
    /// chevron in the sidebar's vibrancy, white on some rows).
    private func monthRow(_ month: MacLibraryModel.Month) -> some View {
        HStack(spacing: 4) {
            Button {
                if expanded.contains(month.id) { expanded.remove(month.id) } else { expanded.insert(month.id) }
            } label: {
                Image(systemName: expanded.contains(month.id) ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text(month.title)
            Spacer()
            Text("\(month.count)").foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func row(_ title: String, count: Int, symbol: String?) -> some View {
        HStack {
            if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
            Spacer()
            Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func shortTitle(_ day: LibraryListing.Day) -> String {
        day.date?.formatted(.dateTime.weekday(.abbreviated).day()) ?? day.title
    }
}

// MARK: - Grid

/// One tile per moment, in justified rows by day (as Photos does): each picture keeps its own
/// shape, and each full row fills the width. Click selects, ⌘-click adds, ⇧-click extends,
/// ⌘A selects all; double-click or ↵ opens the viewer.
private struct MomentGrid: View {
    @ObservedObject var model: MacLibraryModel
    let open: (String) -> Void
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
                                                           selected: model.selection.contains(tile.id))
                                                    .frame(width: tile.width, height: row.height)
                                                    .onTapGesture { click(tile.id, in: days) }
                                            }
                                        }
                                    }
                                } header: {
                                    DayHeader(day: day).frame(width: width)
                                }
                            }
                        }
                        .padding(.horizontal, margin)
                        .padding(.bottom, margin)
                    }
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
        .onKeyPress(characters: .init(charactersIn: "a"), phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            model.selection = Set(days.flatMap(\.moments).compactMap(\.first))
            return .handled
        }
    }

    struct Tile { let id: String; let moment: [String]; let width: CGFloat }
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
            let tiles = pending.map { Tile(id: $0.moment[0], moment: $0.moment, width: ($0.aspect * height).rounded(.down)) }
            rows.append(Row(id: tiles[0].id, tiles: tiles, height: height.rounded(.down)))
            pending = []
        }
        for moment in day.moments where !moment.isEmpty {
            let aspect = CGFloat(min(max(model.aspect(of: moment[0]), 0.4), 3))
            pending.append((moment, aspect))
            let used = pending.reduce(0) { $0 + $1.aspect * rowHeight } + gap * CGFloat(pending.count - 1)
            if used >= width { flush(fill: true) }
        }
        flush(fill: false)
        return rows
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
/// ⚠ missing). Takes plain values, so a selection change redraws only the tiles it touches.
private struct MomentTile: View, Equatable {
    let keepers: [LibraryListing.Keeper]
    let selected: Bool

    static func == (a: MomentTile, b: MomentTile) -> Bool {
        a.selected == b.selected && a.keepers.map(\.id) == b.keepers.map(\.id)
            && a.keepers.flatMap(\.variants).map(\.previewVersion) == b.keepers.flatMap(\.variants).map(\.previewVersion)
            && a.keepers.map(\.originalStatus) == b.keepers.map(\.originalStatus)
    }

    var body: some View {
        GeometryReader { geo in
            PreviewImage(entry: keepers.first?.main, pixels: geo.size.width > 300 || geo.size.height > 300 ? 1024 : 512)
        }
        .overlay(alignment: .topTrailing) {
            if keepers.count > 1 {
                // An image and a text side by side: a symbol inside a Text here made the grid
                // rebuild this tile without end (and overflow the stack).
                HStack(spacing: 3) {
                    Image(systemName: "square.stack")
                    Text("\(keepers.count)")
                }
                .modifier(Badge())
            }
        }
        .overlay(alignment: .bottomTrailing) { status }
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
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 3)
                Rectangle().fill(Color.accentColor.opacity(0.12))
            }
        }
        .contentShape(Rectangle())
        .help(caption)
    }

    @ViewBuilder private var status: some View {
        let states = keepers.compactMap(\.main?.state)
        if states.contains(.changedSinceExport) {
            Text("●").foregroundStyle(.orange).modifier(Badge()).help("Changed since export")
        } else if !states.isEmpty, states.allSatisfy({ $0 == .exported }) {
            Text("✓").modifier(Badge()).help("Exported")
        }
    }

    private var caption: String {
        let first = keepers.first
        let time = first?.date?.formatted(date: .omitted, time: .shortened) ?? first?.name ?? ""
        let variants = first?.variants.count ?? 0
        return [first?.name, time, variants > 1 ? "\(variants) variants" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct Badge: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(5)
    }
}

// MARK: - Footer

/// The store's state in one line, the export queue's progress, and the dots' legend.
struct LibraryFooter: View {
    @ObservedObject var session: LibrarySession
    @ObservedObject var exports: MacExportQueue

    var body: some View {
        HStack(spacing: 12) {
            Text(storeLine).lineLimit(1)
            if let progress = exports.progress {
                Divider().frame(height: 12)
                ExportProgressLine(queue: exports, progress: progress)
            }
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
