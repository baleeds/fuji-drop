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

    var body: some View {
        // Written only when the choice really changes: writing the same value back (the list
        // does when focus moves) rebuilt the grid, which moved focus again, without end.
        List(selection: Binding(get: { model.scope }, set: { new in
            guard let new, new != model.scope else { return }
            model.scope = new
            if model.open != nil { model.open = nil }
        })) {
            Section("Library") {
                row("All Keepers", count: model.listing.keepers.count, symbol: "photo.on.rectangle")
                    .tag(MacLibraryModel.Scope.all)
            }
            ForEach(model.years) { year in
                Section(String(year.year)) {
                    ForEach(year.months) { month in
                        DisclosureGroup {
                            ForEach(month.days) { day in
                                row(shortTitle(day), count: day.count, symbol: nil)
                                    .tag(MacLibraryModel.Scope.day(day.id))
                            }
                        } label: {
                            row(month.title, count: month.count, symbol: nil)
                        }
                        .tag(MacLibraryModel.Scope.month(year: month.year, month: month.month))
                    }
                }
            }
        }
        .listStyle(.sidebar)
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

/// One tile per moment, in rows by day. Click selects (⌘ adds, ⇧ extends), double-click or ↵
/// opens the viewer.
private struct MomentGrid: View {
    @ObservedObject var model: MacLibraryModel
    let open: (String) -> Void
    @FocusState private var focused: Bool
    @State private var anchor: String?

    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 12)]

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
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14, pinnedViews: .sectionHeaders) {
                        ForEach(days) { day in
                            Section {
                                ForEach(day.moments, id: \.self) { moment in
                                    MomentTile(model: model, moment: moment,
                                               selected: model.selection.contains(moment.first ?? ""))
                                        .onTapGesture(count: 2) { open(moment[0]) }
                                        .onTapGesture { click(moment[0], in: days) }
                                }
                            } header: {
                                DayHeader(day: day)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.001).onTapGesture { model.selection = [] })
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

    private func click(_ id: String, in days: [LibraryListing.Day]) {
        focused = true
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) { toggle(id) } else if flags.contains(.shift) { extend(to: id, in: days) } else { select(id) }
    }

    private func select(_ id: String) {
        model.selection = [id]
        anchor = id
    }

    private func toggle(_ id: String) {
        if model.selection.contains(id) { model.selection.remove(id) } else { model.selection.insert(id) }
        anchor = id
    }

    private func extend(to id: String, in days: [LibraryListing.Day]) {
        let order = days.flatMap(\.moments).compactMap(\.first)
        guard let anchor, let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: id) else { select(id); return }
        model.selection = Set(order[min(a, b)...max(a, b)])
    }
}

private struct DayHeader: View {
    let day: LibraryListing.Day

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(day.title).font(.title3.weight(.semibold))
            Spacer()
            let moments = day.moments.count
            Text("\(day.count) \(day.count == 1 ? "keeper" : "keepers") · \(moments) \(moments == 1 ? "moment" : "moments")")
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
        .background(.bar)
    }
}

/// A moment: its first keeper's main variant, with a stack count when it kept more than one,
/// and status only when it means something (✓ exported, ● changed since export, ⚠ missing).
private struct MomentTile: View {
    @ObservedObject var model: MacLibraryModel
    let moment: [String]
    let selected: Bool

    var body: some View {
        let keepers = moment.compactMap { model.listing.keepers[$0] }
        let first = keepers.first
        VStack(alignment: .leading, spacing: 4) {
            PreviewImage(entry: first?.main, pixels: 520)
                .aspectRatio(3 / 2, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topTrailing) {
                    if keepers.count > 1 {
                        // An image and a text side by side: a symbol inside a Text here made the
                        // grid rebuild this tile without end (and overflow the stack).
                        HStack(spacing: 3) {
                            Image(systemName: "square.stack")
                            Text("\(keepers.count)")
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) { status(keepers) }
                .overlay(alignment: .center) {
                    if keepers.contains(where: { $0.originalStatus == .missing }) {
                        Label("Original missing", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .padding(6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3)
                        .padding(-3)
                }
            Text(caption(keepers)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
    }

    private func badge(_ text: Text) -> some View {
        text.font(.caption.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(6)
    }

    @ViewBuilder private func status(_ keepers: [LibraryListing.Keeper]) -> some View {
        let states = keepers.compactMap(\.main?.state)
        if states.contains(.changedSinceExport) {
            badge(Text("●")).foregroundStyle(.orange).help("Changed since export")
        } else if !states.isEmpty, states.allSatisfy({ $0 == .exported }) {
            badge(Text("✓")).help("Exported")
        }
    }

    private func caption(_ keepers: [LibraryListing.Keeper]) -> String {
        let time = keepers.first?.date?.formatted(date: .omitted, time: .shortened) ?? keepers.first?.name ?? ""
        let variants = keepers.first?.variants.count ?? 0
        return variants > 1 ? "\(time) · \(variants) variants" : time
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
