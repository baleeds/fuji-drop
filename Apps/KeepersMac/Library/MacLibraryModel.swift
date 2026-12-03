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
        var id: String { "\(year)-\(month)" }
        var title: String {
            DateComponents(calendar: .current, year: year, month: month).date?
                .formatted(.dateTime.month(.wide)) ?? "\(month)"
        }
    }

    @Published private(set) var listing = LibraryListing()
    /// Each preview's width over height, by `previewVersion` (read from the file's header).
    @Published private(set) var aspects: [String: Double] = [:]
    @Published private(set) var years: [Year] = []
    @Published private(set) var loaded = false
    @Published var scope: Scope = .all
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
            listing = LibraryListing()
            years = []
            return
        }
        let known = aspects
        loading = Task {
            let listing = await LibraryListing.load(library)
            // Shapes of previews not measured yet, read off the main thread.
            let missing = listing.keepers.values.flatMap(\.variants).filter { known[$0.previewVersion] == nil }
                .map { ($0.previewVersion, $0.previewURL) }
            let measured = await Task.detached(priority: .userInitiated) {
                missing.reduce(into: [String: Double]()) { out, item in
                    if let a = LibraryListing.aspect(of: item.1) { out[item.0] = a }
                }
            }.value
            guard !Task.isCancelled, session.library === library else { return }
            if !measured.isEmpty { aspects.merge(measured) { $1 } }
            self.listing = listing
            years = Self.years(listing.days)
            loaded = true
            // Gone in a sync or deleted: let go of it.
            if let open, listing.keepers[open] == nil { self.open = nil }
            selection = selection.filter { listing.keepers[$0] != nil }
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

    /// The days the sidebar's choice covers, newest first.
    var shownDays: [LibraryListing.Day] {
        let calendar = Calendar.current
        return listing.days.filter { day in
            switch scope {
            case .all: return true
            case .day(let id): return day.id == id
            case .year(let y):
                return day.date.map { calendar.component(.year, from: $0) == y } ?? false
            case .month(let y, let m):
                return day.date.map { calendar.component(.year, from: $0) == y && calendar.component(.month, from: $0) == m } ?? false
            }
        }
    }

    var scopeTitle: String {
        switch scope {
        case .all: return "All Keepers"
        case .year(let y): return String(y)
        case .month(let y, let m):
            return years.first { $0.year == y }?.months.first { $0.month == m }.map { "\($0.title) \(y)" } ?? ""
        case .day(let id): return listing.days.first { $0.id == id }?.title ?? ""
        }
    }

    /// A keeper's main picture's width over height (3:2 until its preview is here).
    func aspect(of key: String) -> Double {
        listing.keepers[key]?.main.flatMap { aspects[$0.previewVersion] } ?? 1.5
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

    /// What the viewer pages through and its film strip shows: everything the sidebar's choice
    /// covers (All Keepers: every keeper), moment by moment, newest day first.
    var pageOrder: [String] { shownDays.flatMap(\.moments).flatMap { $0 } }

    /// The film strip's moments, and the first keeper of each day (a wider gap before it).
    var stripMoments: (moments: [[String]], dayStarts: Set<String>) {
        let days = shownDays
        return (days.flatMap(\.moments), Set(days.compactMap { $0.moments.first?.first }))
    }

    func openKeeper(_ key: String) {
        open = key
        openVariant = listing.keepers[key]?.mainVariant
    }

    /// The viewer's ← →: the previous or next keeper of the day.
    func page(_ step: Int) {
        let order = pageOrder
        guard let open, let i = order.firstIndex(of: open) else { return }
        let next = i + step
        guard order.indices.contains(next) else { return }
        openKeeper(order[next])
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
