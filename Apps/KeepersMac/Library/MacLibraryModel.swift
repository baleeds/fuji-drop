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
    enum Scope: Hashable {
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

    @Published private(set) var listing = LibraryListing() { didSet { refreshShown(); indexDays() } }
    @Published private(set) var months: [Month] = []
    @Published private(set) var loaded = false
    /// What the sidebar picked; change it with `choose(_:)`.
    @Published private(set) var scope: Scope = .all { didSet { refreshShown() } }
    /// The days `scope` covers, newest first, and every keeper in them moment by moment: what
    /// the grid shows, the viewer pages through and its film strip holds. Kept here, not worked
    /// out on each redraw.
    private(set) var shownDays: [LibraryListing.Day] = []
    private(set) var pageOrder: [String] = []
    /// Each keeper's place in `pageOrder`.
    private var pageIndex: [String: Int] = [:]
    /// Selected moments, by their first keeper's id.
    @Published var selection: Set<String> = []
    /// The keeper open in the viewer, and the variant shown.
    @Published var open: String?
    @Published var openVariant: UUID?
    /// The keeper open is in the editor rather than the viewer.
    @Published var editing = false
    /// Something asked for that failed (rename, delete…), shown once.
    @Published var failure: String?

    let session: LibrarySession
    /// Culling, told which frames are kept anywhere.
    private let culling: CullingModel
    private var watch: AnyCancellable?
    private var loading: Task<Void, Never>?

    init(session: LibrarySession, culling: CullingModel) {
        self.session = session
        self.culling = culling
        watch = session.$revision.removeDuplicates().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func reload() {
        loading?.cancel()
        guard let library = session.library else {
            // Closed (signed out, another store): nothing of the last one stays.
            listing = LibraryListing()
            months = []
            loaded = false
            open = nil
            openVariant = nil
            selection = []
            return
        }
        loading = Task {
            // Moments split as on the iPhone: Settings › Moments' burst gap, kept on this device.
            let burstGap = UserDefaultsCullingStore().grouper.burstGap
            let listing = await LibraryListing.load(library, burstGap: burstGap)
            guard !Task.isCancelled, session.library === library else { return }
            self.listing = listing
            months = Self.months(listing.days)
            // Culling shows these as kept, wherever they were kept ("kept anywhere counts").
            let keys = Set(listing.keepers.keys)
            if culling.keptElsewhere != keys { culling.keptElsewhere = keys }
            loaded = true
            // Gone in a sync or deleted: let go of it.
            if let open, listing.keepers[open] == nil { self.open = nil; editing = false }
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
    /// redraw everything); a new one closes the viewer.
    func choose(_ new: Scope) {
        guard new != scope else { return }
        scope = new
        if open != nil { open = nil }
        editing = false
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
    }

    var scopeTitle: String {
        switch scope {
        case .all: return "All Keepers"
        case .day(let id): return listing.days.first { $0.id == id }?.title ?? ""
        }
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

    func openKeeper(_ key: String) {
        open = key
        openVariant = listing.keepers[key]?.mainVariant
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

    func closeViewer() {
        if let open { selection = [moment(of: open).first ?? open] }
        open = nil
        openVariant = nil
        editing = false
    }

    // MARK: Editing

    /// Opens `key` in the editor.
    func edit(_ key: String) {
        if open != key { openKeeper(key) }
        editing = true
    }

    /// What Edit opens from the grid: the first selected keeper.
    var keeperToEdit: String? { open ?? selectedKeepers.first }

    /// Each day's keepers in order (what the editor pages through), and each keeper's place:
    /// its day (an index in `listing.days`) and its place in that day. Made when the listing
    /// changes, not looked up on each redraw.
    private var dayKeepers: [[String]] = []
    private var dayPlace: [String: (day: Int, index: Int)] = [:]

    private func indexDays() {
        dayKeepers = listing.days.map { $0.moments.flatMap { $0 } }
        dayPlace = [:]
        for (d, keys) in dayKeepers.enumerated() {
            for (i, key) in keys.enumerated() { dayPlace[key] = (d, i) }
        }
    }

    /// The day a keeper belongs to.
    func day(of key: String) -> LibraryListing.Day? { dayPlace[key].map { listing.days[$0.day] } }

    /// A keeper's place in its day, and how many keepers the day has.
    func dayPosition(of key: String) -> (index: Int, count: Int)? {
        dayPlace[key].map { ($0.index, dayKeepers[$0.day].count) }
    }

    /// The keeper `step` places from `key` within its day, if there is one.
    func dayNeighbour(of key: String, step: Int) -> String? {
        guard let place = dayPlace[key] else { return nil }
        let keys = dayKeepers[place.day]
        return keys.indices.contains(place.index + step) ? keys[place.index + step] : nil
    }

    /// The editor's ← →: the previous or next keeper of the open day.
    func editorPage(_ step: Int) {
        if let open, let next = dayNeighbour(of: open, step: step) { openKeeper(next) }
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
        if open == key { page(1); if open == key { page(-1) }; if open == key { open = nil } }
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
