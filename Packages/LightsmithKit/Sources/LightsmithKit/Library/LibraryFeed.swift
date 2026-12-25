import Foundation

/// What a Library screen shows: a scope (everything, a month, a day), applied to the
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

    public init(scope: Scope = .all) {
        self.scope = scope
    }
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

    /// The days `query` shows, newest first. The photos the filters let through
    /// (`filtered`: `LibraryFeed.filtered`; nil lets everything through) regroup
    /// them to those photos (with `samples` per day); days left with none drop out. `ranked`
    /// (More Like This, `LibraryFeed.ranked`): one group instead, in its order, closest first.
    public func days(matching query: LibraryQuery, filtered: Set<String>? = nil, ranked: [String]? = nil,
                     samples: Int = 0) -> [Day] {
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
        if let ranked {
            let shown = Set(inScope.flatMap(\.libraryPhotos))
            return Self.similarDay(ranked.filter { shown.contains($0) }, like: ranked.first.flatMap { libraryPhotos[$0]?.name },
                                   samples: samples)
        }
        guard let filtered else { return inScope }
        let found = inScope.flatMap(\.libraryPhotos).compactMap { libraryPhotos[$0] }.filter { filtered.contains($0.id) }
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
    /// `listing` is the first page only (`firstPageSize`): every photo follows. Places kept
    /// from the last launch wait for every photo, as they may be older than the page.
    public private(set) var partial = false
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
    /// More Like This: `filtered`, closest first (`LibraryListing.days(matching:filtered:ranked:)`).
    public private(set) var ranked: [String]?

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
        ranked = nil
        loaded = false
        partial = false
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
                // nothing yet: a new database isn't an empty library): the newest days first
                // (`firstPageSize`), then every photo.
                // Unreadable: the check below still runs (a failed read here mustn't leave the
                // change due, or it's retried at once, forever).
                let filter = filter
                LaunchTimeline.mark("feed reading the mirror")
                let matches = await Self.matches(library, filter)
                if let page = await Self.readFirstPage(library, firstPageSize) {
                    guard generation == self.generation else { break }
                    showAll(page, matches, filter, partial: true)
                    LaunchTimeline.mark("first page shown: \(page.count) photos")
                }
                let photos = await Self.read(library, nil)
                LaunchTimeline.mark("feed read \(photos?.count ?? 0) photos")
                guard generation == self.generation else { break }
                if let photos, !photos.isEmpty { showAll(photos, matches, filter) }
                LaunchTimeline.mark("feed shown")
            }
            due = false
            let everything = dueEverything
            dueEverything = false
            let changed = await library.updateMirror(everything: everything)
            if everything { LaunchTimeline.mark("mirror checked: \(changed.count) changed") }
            guard generation == self.generation else { break }
            // Still only the first page if every photo didn't read above.
            if !loaded || partial {
                let filter = filter
                guard let photos = await Self.read(library, nil) else { break }
                let matches = await Self.matches(library, filter)
                guard generation == self.generation else { break }
                showAll(photos, matches, filter)
                continue
            }
            guard !changed.isEmpty, let fetched = await Self.read(library, changed) else { continue }
            // Any change can change what the filters let through (an edit: Edited).
            let filter = filter
            let matches = await Self.matches(library, filter)
            guard generation == self.generation else { break }
            if filter == self.filter {
                // Newer than any refilter still reading from before the mirror was written.
                filtering?.cancel()
                take(matches)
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
            let matches = await Self.matches(library, filter)
            guard !Task.isCancelled, generation == self.generation, filter == self.filter,
                  matches?.keys != filtered || matches?.ranked != ranked else { return }
            take(matches)
            show(listing, Change(keys: [], regrouped: false, refiltered: true))
        }
    }

    /// The photos `filter` lets through (nil: it asks nothing), read off the main actor.
    private static func matches(_ library: LightsmithLibrary, _ filter: LibraryFilter) async -> LibraryMatches? {
        // More Like This off with nothing else asked: the database isn't asked, so its decoded
        // prints are let go here.
        guard !filter.isEmpty else { library.database.forgetPrints(); return nil }
        return await Task.detached { try? library.database.matches(filter) }.value ?? LibraryMatches(keys: [])
    }

    /// The values the library has for each filter.
    public func facets() async -> LibraryFacets {
        guard let library else { return LibraryFacets() }
        return await Task.detached { (try? library.database.facets()) ?? LibraryFacets() }.value
    }

    /// `matches`: what `filter` let through; the filters changed meanwhile ask again.
    private func showAll(_ photos: [String: LibraryListing.LibraryPhoto], _ matches: LibraryMatches?, _ filter: LibraryFilter,
                         partial: Bool = false) {
        loaded = true
        self.partial = partial
        take(matches)
        show(LibraryListing(libraryPhotos: photos), .everything)
        if filter != self.filter { refilter() }
    }

    private func take(_ matches: LibraryMatches?) {
        filtered = matches?.keys
        ranked = matches?.ranked
    }

    private func show(_ next: LibraryListing, _ change: Change) {
        listing = next
        lastChange = change
        revision += 1
    }

    /// Photos in the first look at a library, before the rest (`LibraryDatabase.firstPage`):
    /// a few screens of the newest.
    var firstPageSize = 300

    /// The newest photos (`LibraryDatabase.firstPage`), read off the main actor; nil when the
    /// library has no more than those, or they can't be read (all of it is read next anyway).
    private static func readFirstPage(_ library: LightsmithLibrary, _ size: Int) async -> [String: LibraryListing.LibraryPhoto]? {
        await Task.detached {
            (try? library.firstPagePhotos(size)) ?? nil
        }.value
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
