import Foundation

/// What a Library screen shows: a scope (everything, a month, a day) and a search, applied to the
/// listing (`LibraryListing.days(matching:filtered:)`). Codable, so a screen can save where it was.
/// The filters are the feed's (`LibraryFeed.filter`): the same in every scope.
public struct LibraryQuery: Hashable, Codable, Sendable {
    public enum Scope: Hashable, Codable, Sendable {
        case all
        /// `LibraryListing.Day.id`.
        case day(String)
        case month(year: Int, month: Int)
    }

    public var scope: Scope
    /// Only photos whose name holds it (case and accents aside). Empty shows all.
    public var search: String

    public init(scope: Scope = .all, search: String = "") {
        self.scope = scope
        self.search = search
    }

    /// The search as matched: surrounding spaces don't count.
    public var searchText: String { search.trimmingCharacters(in: .whitespaces) }
}

extension LibraryListing {
    /// A month of days, newest first: the Mac's sidebar.
    public struct Month: Identifiable, Sendable {
        public let year: Int
        public let month: Int
        public var days: [Day]
        public var id: String { "\(year)-\(month)" }
        /// "March 2026".
        public var title: String {
            DateComponents(calendar: .current, year: year, month: month).date?
                .formatted(.dateTime.month(.wide).year()) ?? "\(month) \(year)"
        }
    }

    /// `days` (newest first) by month; undated days aren't in any.
    public static func months(_ days: [Day]) -> [Month] {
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

    /// The days `query` shows, newest first. A search, or the photos the filters let through
    /// (`filtered`: `LibraryFeed.filtered`; nil lets everything through), regroups
    /// them to those photos (with `samples` per day); days left with none drop out.
    public func days(matching query: LibraryQuery, filtered: Set<String>? = nil, samples: Int = 0) -> [Day] {
        let calendar = Calendar.current
        let inScope = days.filter { day in
            switch query.scope {
            case .all: return true
            case .day(let id): return day.id == id
            case .month(let year, let month):
                guard let date = day.date else { return false }
                return calendar.component(.year, from: date) == year && calendar.component(.month, from: date) == month
            }
        }
        let search = query.searchText
        guard !search.isEmpty || filtered != nil else { return inScope }
        let found = inScope.flatMap(\.libraryPhotos).compactMap { libraryPhotos[$0] }.filter {
            (filtered?.contains($0.id) ?? true)
                && (search.isEmpty || $0.name.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
        }
        return Self.days(found, samples: samples) { (date: $0.date, id: $0.id) }
    }
}

/// The library as both apps' Library screens show it, read from the database's mirror
/// (`LibraryDatabase`), not from the catalog: each change rewrites only the photos it touched,
/// and the listing takes in only those. `LibrarySession` owns one, opens it on its library, and
/// tells it when the library changed.
@MainActor
public final class LibraryFeed: ObservableObject {
    @Published public private(set) var listing = LibraryListing()
    /// False until the first look at the library finishes, so an empty state doesn't flash.
    @Published public private(set) var loaded = false
    /// A change is waiting or being taken in: an empty Library may be about to fill.
    @Published public private(set) var updating = false
    /// Goes up once `listing` and `loaded` show a change (or the library closed), for models
    /// that follow the feed rather than its parts.
    @Published public private(set) var revision = 0
    /// What the last revision changed, for models that keep their own copy of photos.
    public private(set) var lastChange = Change.everything
    /// The Library's filters, in every scope.
    @Published public var filter = LibraryFilter() { didSet { if filter != oldValue { refilter() } } }
    /// The photos `filter` lets through, from the database (nil lets everything through): asked
    /// again whenever the library or the index changes, and shown with a revision.
    public private(set) var filtered: Set<String>?

    /// What a revision changed.
    public struct Change: Sendable {
        /// The photos whose rows changed; nil for every photo (an open, a close).
        public var keys: Set<String>?
        /// Photos came or went, or moved day: the days were grouped again.
        public var regrouped: Bool
        /// `filtered` changed.
        public var refiltered = false

        public static let everything = Change(keys: nil, regrouped: true, refiltered: true)
    }

    private var library: LightsmithLibrary?
    /// Bumped on each open, so work for a library closed meanwhile is dropped.
    private var generation = 0
    private var pause: Task<Void, Never>?
    private var running = false
    private var due = false
    private var dueEverything = false
    private var filtering: Task<Void, Never>?

    public init() {}

    /// Shows `library`, or nothing. The database's photos show at once; the full check
    /// (`LightsmithLibrary.updateMirror(everything:)`) follows.
    func open(_ library: LightsmithLibrary?) {
        guard library !== self.library else { return }
        generation += 1
        self.library = library
        pause?.cancel()
        listing = LibraryListing()
        filtering?.cancel()
        filtered = nil
        loaded = false
        due = false
        dueEverything = false
        updating = library != nil
        lastChange = .everything
        revision += 1
        if library != nil { changed(everything: true, now: true) }
    }

    /// The library changed. After a pause (changes come in bursts), the mirror catches up and the
    /// listing takes in the photos whose rows changed. `everything`: the mirror's full check too.
    func changed(everything: Bool = false, now: Bool = false) {
        guard library != nil else { return }
        due = true
        if everything { dueEverything = true }
        if !updating { updating = true }
        guard !running else { return }
        pause?.cancel()
        pause = Task { [weak self] in
            if !now { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            await self?.run()
        }
    }

    /// Takes in changes until none are due. Never cancelled midway: the mirror has already
    /// handed over the keys it wrote.
    private func run() async {
        running = true
        while due, let library {
            let generation = self.generation
            if !loaded {
                // What the database already has, before anything is checked (unless it has
                // nothing yet: a new database isn't an empty library).
                // Unreadable: the check below still runs (a failed read here mustn't leave the
                // change due, or it's retried at once, forever).
                let filter = filter
                let photos = await Self.read(library, nil)
                let keys = await Self.keys(library, filter)
                guard generation == self.generation else { break }
                if let photos, !photos.isEmpty { showAll(photos, keys, filter) }
            }
            due = false
            let everything = dueEverything
            dueEverything = false
            let changed = await library.updateMirror(everything: everything)
            guard generation == self.generation else { break }
            if !loaded {
                let filter = filter
                guard let photos = await Self.read(library, nil) else { break }
                let keys = await Self.keys(library, filter)
                guard generation == self.generation else { break }
                showAll(photos, keys, filter)
                continue
            }
            guard !changed.isEmpty, let fetched = await Self.read(library, changed) else { continue }
            // Any change can change what the filters let through (an edit: Edited).
            let filter = filter
            let keys = await Self.keys(library, filter)
            guard generation == self.generation else { break }
            if filter == self.filter {
                // Newer than any refilter still reading from before the mirror was written.
                filtering?.cancel()
                filtered = keys
            }
            var photos = listing.libraryPhotos
            var regrouped = false
            for key in changed {
                let new = fetched[key], old = photos[key]
                if new?.date != old?.date || (new == nil) != (old == nil) { regrouped = true }
                photos[key] = new
            }
            let next = regrouped ? LibraryListing(libraryPhotos: photos) : LibraryListing(libraryPhotos: photos, days: listing.days)
            show(next, Change(keys: changed, regrouped: regrouped, refiltered: !filter.isEmpty))
        }
        running = false
        // A library opened while the last one's run was ending: its first look is due.
        if due, library != nil { changed(now: true); return }
        if updating { updating = false }
    }

    /// The index changed (photos measured here, or another device's rows came in): filters on
    /// what it knows ask again.
    func indexChanged() {
        if filter.usesIndex { refilter() }
    }

    /// Asks the database what `filter` lets through, then shows it.
    private func refilter() {
        filtering?.cancel()
        guard let library, loaded else { return }
        let filter = filter, generation = generation
        filtering = Task {
            let keys = await Self.keys(library, filter)
            guard !Task.isCancelled, generation == self.generation, filter == self.filter, keys != filtered else { return }
            filtered = keys
            show(listing, Change(keys: [], regrouped: false, refiltered: true))
        }
    }

    /// The photos `filter` lets through (nil: it asks nothing), read off the main actor.
    private static func keys(_ library: LightsmithLibrary, _ filter: LibraryFilter) async -> Set<String>? {
        // More Like This off with nothing else asked: the database isn't asked, so its decoded
        // prints are let go here.
        guard !filter.isEmpty else { library.database.forgetPrints(); return nil }
        return await Task.detached { try? library.database.keys(matching: filter) }.value ?? []
    }

    /// The values the library has for each filter.
    public func facets() async -> LibraryFacets {
        guard let library else { return LibraryFacets() }
        return await Task.detached { (try? library.database.facets()) ?? LibraryFacets() }.value
    }

    /// `keys`: what `filter` let through; the filters changed meanwhile ask again.
    private func showAll(_ photos: [String: LibraryListing.LibraryPhoto], _ keys: Set<String>?, _ filter: LibraryFilter) {
        loaded = true
        filtered = keys
        show(LibraryListing(libraryPhotos: photos), .everything)
        if filter != self.filter { refilter() }
    }

    private func show(_ next: LibraryListing, _ change: Change) {
        listing = next
        lastChange = change
        revision += 1
    }

    /// The mirrored photos of `keys` (all if nil), read off the main actor.
    private static func read(_ library: LightsmithLibrary, _ keys: Set<String>?) async -> [String: LibraryListing.LibraryPhoto]? {
        await Task.detached {
            do {
                return try library.mirroredPhotos(keys)
            } catch {
                LightsmithLibrary.log.error("Library database unreadable: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }.value
    }
}
