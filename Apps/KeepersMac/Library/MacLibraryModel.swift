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
        case year(Int)
        case month(year: Int, month: Int)
        case day(String)
        /// Import: the camera or card, and choosing a day.
        case importing
        /// Culling a day of the camera or card (`CullingModel.Day.id`).
        case importDay(String)

        var isImport: Bool {
            switch self {
            case .importing, .importDay: return true
            default: return false
            }
        }
    }

    /// A year in the sidebar, its months, and their days.
    struct Year: Identifiable {
        let year: Int
        var months: [Month]
        var count: Int { months.reduce(0) { $0 + $1.count } }
        var id: Int { year }
    }

    struct Month: Identifiable {
        let year: Int
        let month: Int
        var days: [LibraryListing.Day]
        var count: Int { days.reduce(0) { $0 + $1.count } }
        var id: String { Self.id(year: year, month: month) }
        static func id(year: Int, month: Int) -> String { "\(year)-\(month)" }
        var title: String {
            DateComponents(calendar: .current, year: year, month: month).date?
                .formatted(.dateTime.month(.wide)) ?? "\(month)"
        }
    }

    @Published private(set) var listing = LibraryListing() { didSet { refreshShown() } }
    @Published private(set) var years: [Year] = []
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
    /// Something asked for that failed (rename, delete…), shown once.
    @Published var failure: String?

    let session: LibrarySession
    private var watch: AnyCancellable?
    private var loading: Task<Void, Never>?

    init(session: LibrarySession) {
        self.session = session
        watch = session.$revision.removeDuplicates().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func reload() {
        loading?.cancel()
        guard let library = session.library else {
            // Closed (signed out, another store): nothing of the last one stays.
            listing = LibraryListing()
            years = []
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
            years = Self.years(listing.days)
            // Culling shows these as kept, wherever they were kept ("kept anywhere counts").
            let keys = Set(listing.keepers.keys)
            if CullingModel.mac.keptElsewhere != keys { CullingModel.mac.keptElsewhere = keys }
            loaded = true
            // Gone in a sync or deleted: let go of it.
            if let open, listing.keepers[open] == nil { self.open = nil }
            // A selected moment is known by its first keeper, which a sync can change (an earlier
            // frame kept elsewhere): follow each selected keeper to its moment's first one now.
            let head = Dictionary(listing.days.flatMap(\.moments).flatMap { m in m.map { ($0, m[0]) } },
                                  uniquingKeysWith: { a, _ in a })
            selection = Set(selection.compactMap { head[$0] })
        }
    }

    private static func years(_ days: [LibraryListing.Day]) -> [Year] {
        var years: [Year] = []
        let calendar = Calendar.current
        for day in days {
            guard let date = day.date else { continue }
            let y = calendar.component(.year, from: date), m = calendar.component(.month, from: date)
            if years.last?.year != y { years.append(Year(year: y, months: [])) }
            if years[years.count - 1].months.last?.month != m {
                years[years.count - 1].months.append(Month(year: y, month: m, days: []))
            }
            let last = years[years.count - 1].months.count - 1
            years[years.count - 1].months[last].days.append(day)
        }
        return years
    }

    /// The sidebar's choice. The same choice again changes nothing (writing it back would
    /// redraw everything); a new one closes the viewer.
    func choose(_ new: Scope) {
        guard new != scope else { return }
        scope = new
        if open != nil { open = nil }
    }

    private func refreshShown() {
        let calendar = Calendar.current
        shownDays = listing.days.filter { day in
            switch scope {
            case .all: return true
            case .importing, .importDay: return false
            case .day(let id): return day.id == id
            case .year(let y):
                return day.date.map { calendar.component(.year, from: $0) == y } ?? false
            case .month(let y, let m):
                return day.date.map { calendar.component(.year, from: $0) == y && calendar.component(.month, from: $0) == m } ?? false
            }
        }
        pageOrder = shownDays.flatMap(\.moments).flatMap { $0 }
        pageIndex = Dictionary(uniqueKeysWithValues: pageOrder.enumerated().map { ($1, $0) })
    }

    var scopeTitle: String {
        switch scope {
        case .all: return "All Keepers"
        case .year(let y): return String(y)
        case .month(let y, let m):
            return years.first { $0.year == y }?.months.first { $0.month == m }.map { "\($0.title) \(y)" } ?? ""
        case .day(let id): return listing.days.first { $0.id == id }?.title ?? ""
        case .importing: return "Import"
        case .importDay(let id): return CullingModel.mac.days.first { $0.id == id }?.title ?? "Import"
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
        guard let open, let i = pageIndex[open], pageOrder.indices.contains(i + step) else { return }
        openKeeper(pageOrder[i + step])
    }

    func closeViewer() {
        if let open { selection = [moment(of: open).first ?? open] }
        open = nil
        openVariant = nil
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

    /// Find Original…: `file` is the keeper's original.
    func relink(_ key: String, to file: URL) {
        Task {
            do { try await session.relinkOriginal(of: key, from: file) } catch {
                failure = "Couldn't use that file: \(error.localizedDescription)"
            }
        }
    }
}
