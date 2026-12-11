import AppKit
import Combine
import FujiDropKit
import Foundation

/// The Mac Library (docs/DESKTOP-PLAN.md › Library): the shared listing, what the sidebar picked,
/// the selection, and the keeper open in the viewer. Reloads whenever the library changes here
/// or a sync brings something in.
@MainActor
final class MacLibraryModel: ObservableObject {
    /// What the sidebar shows.
    enum Scope: Hashable, Codable {
        case all
        case day(String)
    }

    /// A month in the sidebar, newest first, with its days as collages.
    struct Month: Identifiable {
        let year: Int
        let month: Int
        var days: [LibraryListing.Day]
        var id: String { "\(year)-\(month)" }
        /// "March 2026".
        var title: String {
            DateComponents(calendar: .current, year: year, month: month).date?
                .formatted(.dateTime.month(.wide).year()) ?? "\(month) \(year)"
        }
    }

    @Published private(set) var listing = LibraryListing() { didSet { refreshShown() } }
    @Published private(set) var months: [Month] = []
    @Published private(set) var loaded = false
    /// What the sidebar picked; change it with `choose(_:)`.
    @Published private(set) var scope: Scope = .all { didSet { refreshShown() } }
    /// The days `scope` covers, newest first, and every keeper in them moment by moment: what
    /// the grid shows, the viewer pages through and its film strip holds. Kept here, not worked
    /// out on each redraw.
    private(set) var shownDays: [LibraryListing.Day] = []
    private(set) var pageOrder: [String] = []
    /// Each keeper's place in `pageOrder`, and the shown day it's in.
    private var pageIndex: [String: Int] = [:]
    private var dayOf: [String: String] = [:]
    /// Selected moments, by their first keeper's id.
    @Published var selection: Set<String> = []
    /// The keeper open in the viewer, and the variant shown.
    @Published var open: String? { didSet { if let open { memory[scope, default: ScopeMemory()].open = open } } }
    @Published var openVariant: UUID? {
        didSet {
            // Only a variant other than the main one is worth remembering.
            if let open { lastVariant[open] = openVariant == listing.keepers[open]?.mainVariant ? nil : openVariant }
        }
    }
    /// The keeper open is in the editor rather than the viewer.
    @Published var editing = false
    /// What each scope was left showing, put back when it's picked again.
    private struct ScopeMemory {
        /// The keeper last open, so coming back to a day while viewing picks up there.
        var open: String?
        var selection: Set<String> = []
        /// The grid's top row (its first moment's first keeper).
        var top: String?
    }
    private var memory: [Scope: ScopeMemory] = [:]
    /// The variant last shown of each keeper, when not its main one: shown again when paging
    /// back to it.
    private var lastVariant: [String: UUID] = [:]
    /// Where Keepers was when it last closed, until the first listing.
    private var restoring: Place?
    /// Something asked for that failed (rename, delete…), shown once.
    @Published var failure: String?

    let session: LibrarySession
    /// Culling, told which frames are kept anywhere.
    private let culling: CullingModel
    private var watch: AnyCancellable?
    /// Saves the place as Keepers goes to the back or quits, rather than on every page or scroll.
    private var saving: AnyCancellable?
    private var loading: Task<Void, Never>?

    init(session: LibrarySession, culling: CullingModel) {
        self.session = session
        self.culling = culling
        restoring = UserDefaults.standard.data(forKey: Self.placeKey).flatMap { try? JSONDecoder().decode(Place.self, from: $0) }
        watch = session.$revision.removeDuplicates().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        saving = NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification))
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.savePlace() } }
    }

    func reload() {
        loading?.cancel()
        guard let library = session.library else {
            // Closed (signed out, another store): nothing of the last one stays.
            listing = LibraryListing()
            months = []
            loaded = false
            closeKeeper()
            selection = []
            // Nothing of the last library's places carries over to the next one.
            scope = .all
            memory = [:]
            lastVariant = [:]
            return
        }
        loading = Task {
            // Moments split as on the iPhone: Settings › Moments' burst gap, kept on this device.
            let burstGap = UserDefaultsCullingStore().grouper.burstGap
            let listing = await LibraryListing.load(library, burstGap: burstGap)
            guard !Task.isCancelled, session.library === library else { return }
            // Where the photo open sat, to land on a neighbour if a sync takes it away.
            let before = pageOrder, at = open.flatMap { pageIndex[$0] }
            self.listing = listing
            months = Self.months(listing.days)
            // Culling shows these as kept, wherever they were kept ("kept anywhere counts").
            let keys = Set(listing.keepers.keys)
            if culling.keptElsewhere != keys { culling.keptElsewhere = keys }
            loaded = true
            // Back where it was at the last quit, on the first listing only: a library that
            // fills later (a first sync) doesn't move the owner somewhere they didn't choose.
            if let place = restoring {
                restoring = nil
                if !listing.keepers.isEmpty { restore(place) }
            }
            // Gone in a sync or deleted: the nearest keeper still here, after it first, as
            // deleting one here does; the grid if none is.
            if let open, listing.keepers[open] == nil {
                if let at, let next = Self.nearest(to: at, in: before, where: { self.pageIndex[$0] != nil }) {
                    openKeeper(next)
                } else {
                    closeKeeper()
                }
            }
            // A selected moment is known by its first keeper, which a sync can change (an earlier
            // frame kept elsewhere): follow each selected keeper to its moment's first one now.
            let head = Dictionary(listing.days.flatMap(\.moments).flatMap { m in m.map { ($0, m[0]) } },
                                  uniquingKeysWith: { a, _ in a })
            selection = Set(selection.compactMap { head[$0] })
        }
    }

    private static func months(_ days: [LibraryListing.Day]) -> [Month] {
        var months: [Month] = []
        let calendar = Calendar.current
        for day in days {
            guard let date = day.date else { continue }
            let y = calendar.component(.year, from: date), m = calendar.component(.month, from: date)
            if months.last?.year != y || months.last?.month != m { months.append(Month(year: y, month: m, days: [])) }
            months[months.count - 1].days.append(day)
        }
        return months
    }

    /// The sidebar's choice. The same choice again changes nothing (writing it back would
    /// redraw everything). A new one clears the selection, which may hold moments the new scope
    /// doesn't show (Export… is enabled by the selection alone), and keeps the screen as it was:
    /// the grid stays the grid; the viewer, and the editor, stay in, on the photo shown if the
    /// new scope has it, else the one last open there, else its first.
    func choose(_ new: Scope) {
        guard new != scope else { return }
        restoring = nil
        let shown = open
        memory[scope, default: ScopeMemory()].selection = selection
        scope = new
        // The new scope's own selection, as far as it still shows those moments.
        let kept = (memory[new]?.selection ?? []).filter { pageIndex[$0] != nil }
        if selection != kept { selection = kept }
        guard let shown else { return }
        if let next = [shown, memory[new]?.open, pageOrder.first].compactMap({ $0 }).first(where: { pageIndex[$0] != nil }) {
            if next != shown { openKeeper(next) }
        } else {
            closeKeeper()
        }
    }

    // MARK: Where it was

    /// The sidebar's scope and the photo open (viewing or editing), kept between launches.
    private struct Place: Codable {
        var scope: Scope
        var open: String?
        var variant: UUID?
        var editing: Bool
        /// The moment at the top of the grid.
        var top: String?
    }
    private static let placeKey = "library.mac.place"

    /// Written as Keepers goes to the back or quits, once the library has loaded (and anything
    /// saved from the last launch has been put back): a library closed (signed out) leaves the
    /// last place as it was.
    private func savePlace() {
        guard loaded, restoring == nil else { return }
        let place = Place(scope: scope, open: open, variant: openVariant, editing: editing, top: gridTop)
        UserDefaults.standard.set(try? JSONEncoder().encode(place), forKey: Self.placeKey)
    }

    /// Puts back the saved place, as far as the library still has it: a day that's gone shows
    /// All Keepers, a keeper that's gone the grid, a variant that's gone the keeper's main.
    private func restore(_ place: Place) {
        if case .day(let id) = place.scope, !listing.days.contains(where: { $0.id == id }) {
            scope = .all
        } else {
            scope = place.scope
        }
        if let top = place.top { gridTop = top }
        guard let key = place.open, pageIndex[key] != nil else { return }
        if let variant = place.variant { lastVariant[key] = variant }
        openKeeper(key)
        editing = place.editing
    }

    private func refreshShown() {
        shownDays = listing.days.filter { day in
            switch scope {
            case .all: return true
            case .day(let id): return day.id == id
            }
        }
        pageOrder = shownDays.flatMap(\.moments).flatMap { $0 }
        pageIndex = Dictionary(uniqueKeysWithValues: pageOrder.enumerated().map { ($1, $0) })
        dayOf = Dictionary(shownDays.flatMap { day in day.moments.flatMap { $0 }.map { ($0, day.id) } }, uniquingKeysWith: { a, _ in a })
    }

    var scopeTitle: String {
        switch scope {
        case .all: return "All Keepers"
        case .day(let id): return listing.days.first { $0.id == id }?.title ?? ""
        }
    }

    // MARK: The grid's place

    /// The moment at the top of the grid in the scope shown: the grid scrolls there as it
    /// appears and keeps it up to date as it scrolls. Not published: nothing redraws for it.
    var gridTop: String? {
        get { memory[scope]?.top }
        set { memory[scope, default: ScopeMemory()].top = newValue }
    }

    /// The item of `order` nearest `index` (after it first) that passes `test`.
    private static func nearest(to index: Int, in order: [String], where test: (String) -> Bool) -> String? {
        for distance in 1..<max(order.count, 1) {
            for i in [index + distance, index - distance] where order.indices.contains(i) && test(order[i]) { return order[i] }
        }
        return nil
    }

    // MARK: Moments and paging

    /// The moment a keeper belongs to.
    func moment(of key: String) -> [String] {
        for day in listing.days { if let m = day.moments.first(where: { $0.contains(key) }) { return m } }
        return []
    }

    /// The keepers of the selected moments, in time order.
    var selectedKeepers: [String] {
        shownDays.flatMap(\.moments).filter { selection.contains($0.first ?? "") }.flatMap { $0 }
    }

    /// A keeper's place in `pageOrder`.
    func position(of key: String) -> Int? { pageIndex[key] }

    /// The id of the shown day a keeper is in.
    func day(of key: String) -> String? { dayOf[key] }

    /// Shows `key` on the variant last shown of it, if it still has it, else its main one.
    func openKeeper(_ key: String) {
        open = key
        let keeper = listing.keepers[key]
        if let last = lastVariant[key], keeper?.variants.contains(where: { $0.id == last }) == true {
            openVariant = last
        } else {
            openVariant = keeper?.mainVariant
        }
    }

    /// The viewer's ← →: the previous or next keeper of everything the sidebar shows.
    func page(_ step: Int) {
        if let open, let next = neighbour(of: open, step: step) { openKeeper(next) }
    }

    /// The keeper `step` places from `key` in `pageOrder`, if there is one.
    func neighbour(of key: String, step: Int) -> String? {
        guard let i = pageIndex[key], pageOrder.indices.contains(i + step) else { return nil }
        return pageOrder[i + step]
    }

    /// Back to the grid, with the photo just viewed selected and at its top.
    func closeViewer() {
        if let open {
            let head = moment(of: open).first ?? open
            selection = [head]
            gridTop = head
        }
        closeKeeper()
    }

    /// No photo open: the grid.
    private func closeKeeper() {
        open = nil
        openVariant = nil
        editing = false
    }

    // MARK: Editing

    /// Opens `key` in the editor: the viewer with the editor's panel in, paging (← →) and the
    /// film strip as they were.
    /// `variant`: that one rather than the one shown (the keeper's main, if it wasn't open).
    func edit(_ key: String, variant: UUID? = nil) {
        if open != key { openKeeper(key) }
        if let variant { openVariant = variant }
        editing = true
    }

    /// What the grid's Edit opens: the first selected keeper.
    var keeperToEdit: String? { selectedKeepers.first }

    /// Each keeper's main variant, as the grid exports and pastes onto keepers.
    func mainVariants(_ keys: [String]) -> [VariantRef] {
        keys.compactMap { key in listing.keepers[key].map { VariantRef(key: key, id: $0.mainVariant) } }
    }

    /// Each keeper's main variant, as Export… exports keepers from the grid.
    func mainTargets(_ keys: [String]) -> [ExportTarget] {
        mainVariants(keys).map { ExportTarget(key: $0.key, variant: $0.id) }
    }

    // MARK: Variants

    func renameVariant(_ id: UUID, of key: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        change("Couldn't rename it") { try await $0.updateVariant(id, of: key, name: name) }
    }

    func makeMain(_ id: UUID, of key: String) {
        change("Couldn't make it the main variant") { try await $0.setMainVariant(id, of: key) }
    }

    func deleteVariant(_ id: UUID, of key: String) {
        if openVariant == id { openVariant = listing.keepers[key]?.variants.first { $0.id != id }?.id }
        change("Couldn't delete the variant") { try await $0.deleteVariant(id, of: key) }
    }

    func deleteKeeper(_ key: String) {
        if open == key {
            if let at = pageIndex[key], let next = Self.nearest(to: at, in: pageOrder, where: { $0 != key }) { openKeeper(next) } else { closeKeeper() }
        }
        change("Couldn't delete the keeper", originals: true) { try await $0.deleteKeeper(key) }
    }

    private func change(_ title: String, originals: Bool = false, _ work: @escaping (KeepersLibrary) async throws -> Void) {
        guard let library = session.library else { return }
        Task {
            do {
                try await work(library)
                session.changed(originals: originals)
            } catch {
                failure = "\(title): \(error.localizedDescription)"
            }
        }
    }

    /// Find Original…: asks for the keeper's original, then relinks it. The viewer, its menu and
    /// the editor's bar all ask from here.
    func findOriginal(of key: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Find the original of \(listing.keepers[key]?.name ?? key)."
        panel.prompt = "Use This File"
        if panel.runModal() == .OK, let url = panel.url { relink(key, to: url) }
    }

    /// Find Original…: `file` is the keeper's original.
    func relink(_ key: String, to file: URL) {
        Task {
            do { try await session.relinkOriginal(of: key, from: file) } catch {
                failure = "Couldn't use that file: \(error.localizedDescription)"
            }
        }
    }
}
