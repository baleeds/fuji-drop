import AppKit
import Combine
import LightsmithKit
import Foundation

/// The Mac Library (docs/DESKTOP-PLAN.md › Library): the shared listing, what the sidebar picked,
/// how it's laid out (grid or gallery), and the one selection every view shares. Reloads whenever
/// the library changes here or a sync brings something in.
///
/// The grid and the gallery are two ways of looking at the same photos: they share the selection,
/// the current photo, every action (`LibraryActions`) and every key. The editor is the gallery
/// with the editor's panel in.
@MainActor
final class MacLibraryModel: ObservableObject {
    /// What the sidebar shows.
    typealias Scope = LibraryQuery.Scope
    /// A month in the sidebar, newest first, with its days as collages.
    typealias Month = LibraryListing.Month

    @Published private(set) var listing = LibraryListing() { didSet { refreshShown() } }
    @Published private(set) var months: [Month] = []
    @Published private(set) var loaded = false
    /// The place kept from the last launch has been put back (or there was none to put back).
    @Published private(set) var placeRestored = false
    /// What the sidebar picked; change it with `choose(_:)`.
    @Published private(set) var scope: Scope = .all { didSet { refreshShown() } }
    /// The toolbar's filters (`LibraryFeed.filter`), in every scope: what they let through shows
    /// with the feed's next revision.
    @Published var filter = LibraryFilter() { didSet { session.feed.filter = filter } }

    /// More Like This: the photos most like `key` (with the other filters), in the grid of all
    /// photos, `key` current.
    func moreLikeThis(_ key: String) {
        similarIndexed = session.library?.database.hasPrint(key) ?? false
        filter.similar = key
        choose(.all)
        showGrid()
        placeGrid(at: key)
    }

    /// Whether the photo More Like This searches from has been indexed (else it finds nothing).
    @Published private(set) var similarIndexed = true

    /// The photo More Like This is showing photos like, by name.
    var similarName: String? {
        filter.similar.map { listing.libraryPhotos[$0]?.name ?? CullingModel.Shot.name(fromKey: $0) }
    }
    /// The days `scope` covers, newest first, and every photo in them in time order: what the
    /// grid shows, the gallery pages through and its film strip holds. Kept here, not worked
    /// out on each redraw.
    private(set) var shownDays: [LibraryListing.Day] = []
    private(set) var pageOrder: [String] = []
    /// Each photo's place in `pageOrder`, and the shown day it's in.
    private var pageIndex: [String: Int] = [:]
    private var dayOf: [String: String] = [:]
    /// The grid (a tile per photo) or the gallery (the current photo large, over the film strip).
    enum Layout: String, Codable { case grid, gallery }
    @Published var layout = Layout.grid
    /// The one selection (`LibrarySelection`: its rules, tested in the kit). Change it through
    /// `select`, `selectAll`, `page` and the rest here, which keep the current variant with it.
    @Published private(set) var picked = LibrarySelection()
    /// Selected photos.
    var selection: Set<String> { picked.selected }
    /// The current photo: the one the gallery shows, the last clicked in the grid.
    var current: String? { picked.current }
    /// The current photo's variant shown (its main one unless another is chosen).
    @Published var currentVariant: UUID? {
        didSet {
            // Only a variant other than the main one is worth remembering.
            if let current { lastVariant[current] = currentVariant == listing.libraryPhotos[current]?.mainVariant ? nil : currentVariant }
        }
    }
    /// The editor's panel is in (the gallery, editing the current photo).
    @Published var editing = false
    /// Shuffle's card is open (`MacShuffleCard`).
    @Published var showingShuffle = false
    /// The editor is open from Shuffle: closing it shows the card again (the day done, the edit
    /// and the streak).
    var editingFromShuffle = false
    /// What each scope was left showing, put back when it's picked again.
    private struct ScopeMemory {
        /// The photo last current there.
        var current: String?
        var selection: Set<String> = []
        /// The grid's top row (its first photo).
        var top: String?
    }
    private var memory: [Scope: ScopeMemory] = [:]
    /// The variant last shown of each photo, when not its main one: shown again when paging
    /// back to it.
    private var lastVariant: [String: UUID] = [:]
    /// Where Lightsmith was when it last closed, until the first listing of every photo.
    private var restoring: Place?
    /// Something asked for that failed (rename, delete…), shown once.
    @Published var failure: String?

    let session: LibrarySession
    /// Culling, told which frames are kept anywhere.
    private let culling: CullingModel
    private var watch: AnyCancellable?
    /// Saves the place as Lightsmith goes to the back or quits, rather than on every page or scroll.
    private var saving: AnyCancellable?

    init(session: LibrarySession, culling: CullingModel) {
        self.session = session
        self.culling = culling
        restoring = UserDefaults.standard.data(forKey: Self.placeKey).flatMap { try? JSONDecoder().decode(Place.self, from: $0) }
        // The library changed here or a sync brought something in, as the feed took it in.
        watch = session.feed.$revision.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.feedChanged() }
        }
        saving = NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification))
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.savePlace() } }
    }

    private func feedChanged() {
        guard session.library != nil else {
            // Closed (signed out, another store): nothing of the last one stays.
            guard loaded || !listing.libraryPhotos.isEmpty else { return }
            listing = LibraryListing()
            months = []
            loaded = false
            picked = LibrarySelection()
            currentVariant = nil
            editing = false
            layout = .grid
            // Nothing of the last library's places carries over to the next one.
            scope = .all
            memory = [:]
            lastVariant = [:]
            return
        }
        let feed = session.feed
        guard feed.loaded else { return }
        listing = feed.listing
        if feed.lastChange.regrouped {
            months = LibraryListing.months(listing.days)
            // Culling shows these as kept, wherever they were kept ("kept anywhere counts"):
            // once every photo is in (not the first page alone).
            let keys = Set(listing.libraryPhotos.keys)
            if !feed.partial, culling.keptElsewhere != keys { culling.keptElsewhere = keys }
        }
        loaded = true
        // Back where it was at the last quit, on the first listing of every photo only (the
        // place may be older than the first page): a library that fills later (a first sync)
        // doesn't move the owner somewhere they didn't choose.
        if let place = restoring, !feed.partial {
            restoring = nil
            if !listing.libraryPhotos.isEmpty { restore(place) }
            placeRestored = true
        }
        // The current photo gone in a sync: `refreshShown` moved to the nearest one left;
        // none left, the grid.
        followCurrent()
    }

    /// The sidebar's choice. The same choice again changes nothing (writing it back would
    /// redraw everything). A new one puts back that scope's own selection, as far as it still
    /// shows those photos, and keeps the layout: the gallery (and the editor) stay in, on the
    /// photo shown if the new scope has it, else the one last current there, else its first.
    func choose(_ new: Scope) {
        guard new != scope else { return }
        restoring = nil
        let shown = current
        memory[scope] = ScopeMemory(current: shown, selection: selection, top: memory[scope]?.top)
        scope = new
        let next = [shown, memory[new]?.current].compactMap { $0 }.first { pageIndex[$0] != nil }
        picked.restore(selected: memory[new]?.selection ?? [], current: next)
        if current == nil, layout == .gallery, let first = pageOrder.first { picked.click(first) }
        followCurrent()
    }

    /// The Library's day `key` is in (every day, whatever the scope), if it still has the photo.
    func libraryDay(of key: String) -> LibraryListing.Day? {
        listing.days.first { $0.libraryPhotos.contains(key) }
    }

    /// Shuffle's Jump to Day: the day `key` was taken, in the grid, with `key` selected at the
    /// grid's top (if the filters let it show).
    func showDay(of key: String) {
        guard let day = libraryDay(of: key) else { return }
        editing = false
        layout = .grid
        choose(.day(day.id))
        guard position(of: key) != nil else { return }
        select(key)
        placeGrid(at: key)
    }

    // MARK: Where it was

    /// The sidebar's scope, the layout and the current photo (and whether it's being edited),
    /// kept between launches.
    private struct Place: Codable {
        var scope: Scope
        var layout: Layout?
        var current: String?
        var variant: UUID?
        var editing: Bool
        /// The photo at the top of the grid.
        var top: String?
    }
    private static let placeKey = "library.mac.place"

    /// Written as Lightsmith goes to the back or quits, once the library has loaded (and anything
    /// saved from the last launch has been put back): a library closed (signed out) leaves the
    /// last place as it was.
    private func savePlace() {
        guard loaded, restoring == nil else { return }
        let place = Place(scope: scope, layout: layout, current: current, variant: currentVariant, editing: editing, top: gridTop)
        UserDefaults.standard.set(try? JSONEncoder().encode(place), forKey: Self.placeKey)
    }

    /// Puts back the saved place, as far as the library still has it: a day that's gone shows
    /// All Photos, a photo that's gone the grid, a variant that's gone the photo's main.
    private func restore(_ place: Place) {
        if case .day(let id) = place.scope, !listing.days.contains(where: { $0.id == id }) {
            scope = .all
        } else {
            scope = place.scope
        }
        if let top = place.top { placeGrid(at: top) }
        guard let key = place.current, pageIndex[key] != nil else { return }
        if let variant = place.variant { lastVariant[key] = variant }
        layout = place.layout ?? .gallery
        select(key)
        editing = layout == .gallery && place.editing
    }

    private func refreshShown() {
        shownDays = listing.days(matching: LibraryQuery(scope: scope), filtered: session.feed.filtered, ranked: session.feed.ranked)
        pageOrder = shownDays.flatMap(\.libraryPhotos)
        pageIndex = Dictionary(pageOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        dayOf = Dictionary(shownDays.flatMap { day in day.libraryPhotos.map { ($0, day.id) } }, uniquingKeysWith: { a, _ in a })
        picked.show(pageOrder)
        shownVersion += 1
    }

    /// Goes up whenever `shownDays` (or the photos in them) are worked out again: what the
    /// grid's scrubber is laid out from.
    private(set) var shownVersion = 0

    var scopeTitle: String {
        switch scope {
        case .all: return "All Photos"
        case .day(let id): return listing.days.first { $0.id == id }?.title ?? ""
        case .month(let year, let month): return months.first { $0.year == year && $0.month == month }?.title ?? ""
        }
    }

    // MARK: The grid's place

    /// The photo at the top of the grid in the scope shown: the grid scrolls there as it
    /// appears and keeps it up to date as it scrolls. Not published: nothing redraws for it.
    var gridTop: String? {
        get { memory[scope]?.top }
        set { memory[scope, default: ScopeMemory()].top = newValue }
    }

    /// Counts the times the grid was sent somewhere (`placeGrid`): only then does it scroll to
    /// `gridTop`, not each time it redraws (a click snapped it to a row's top edge).
    @Published private(set) var gridPlaced = 0

    /// Scrolls the grid to `key` at its top.
    func placeGrid(at key: String) {
        gridTop = key
        gridPlaced += 1
    }

    /// A photo's place in `pageOrder`.
    func position(of key: String) -> Int? { pageIndex[key] }

    /// The id of the shown day a photo is in.
    func day(of key: String) -> String? { dayOf[key] }

    /// The photo `step` places from `key` in `pageOrder`, if there is one.
    func neighbour(of key: String, step: Int) -> String? {
        guard let i = pageIndex[key], pageOrder.indices.contains(i + step) else { return nil }
        return pageOrder[i + step]
    }

    // MARK: The selection

    /// A click on `key`, in the grid or the strip alike.
    func select(_ key: String, _ extend: LibrarySelection.Extend = .none) { change { $0.click(key, extend) } }

    /// ⌘A: every photo the sidebar shows.
    func selectAll() { change { $0.selectAll() } }

    /// A click on the grid's background: nothing selected or current, so nothing for the
    /// toolbar or keys to act on.
    func clearSelection() { change { $0.clear() } }

    /// ← → and ‹ ›: the next photo, selected alone.
    func page(_ step: Int) { change { $0.page(step) } }

    /// Whether ‹ or › can go anywhere.
    func canPage(_ step: Int) -> Bool { picked.next(step) != nil }

    /// The photos selected, in time order.
    var selectedPhotos: [String] { picked.selectedInOrder }

    func isSelected(_ key: String) -> Bool { picked.selected.contains(key) }

    /// What an action works on (`LibrarySelection.actionKeys`).
    func actionKeys(clicked: String? = nil) -> [String] { picked.actionKeys(clicked: clicked) }

    /// Each photo's variant an action works on: the current photo's variant shown, every other
    /// photo's main one.
    func refs(_ keys: [String]) -> [VariantRef] {
        keys.compactMap { key in
            guard let libraryPhoto = listing.libraryPhotos[key] else { return nil }
            let shown = key == current ? currentVariant.flatMap { id in libraryPhoto.variants.first { $0.id == id }?.id } : nil
            return VariantRef(key: key, id: shown ?? libraryPhoto.mainVariant)
        }
    }

    /// Changes the selection, then follows a new current photo with its variant.
    private func change(_ body: (inout LibrarySelection) -> Void) {
        var new = picked
        body(&new)
        guard new != picked else { return }
        picked = new
        followCurrent()
    }

    /// The current photo's variant, the one last shown of it if it still has it, else its main
    /// one; nothing current, the grid.
    private func followCurrent() {
        guard let current else {
            currentVariant = nil
            editing = false
            layout = .grid
            return
        }
        memory[scope, default: ScopeMemory()].current = current
        let libraryPhoto = listing.libraryPhotos[current]
        // Still the same photo, on a variant it still has: it stays.
        if current == lastShown, let id = currentVariant, libraryPhoto?.variants.contains(where: { $0.id == id }) == true { return }
        lastShown = current
        if let last = lastVariant[current], libraryPhoto?.variants.contains(where: { $0.id == last }) == true {
            currentVariant = last
        } else {
            currentVariant = libraryPhoto?.mainVariant
        }
    }
    /// The photo `currentVariant` belongs to.
    private var lastShown: String?

    // MARK: Layout

    /// The gallery, on `key` (the current photo if nil). A photo not selected becomes the
    /// selection; one already in it leaves the selection as it was.
    func showGallery(_ key: String? = nil) {
        if let key = key ?? current ?? selectedPhotos.first ?? pageOrder.first {
            layout = .gallery
            change { $0.focus(key) }
        }
    }

    /// The grid, the current photo at its top. The selection stays.
    func showGrid() {
        editing = false
        if let current { placeGrid(at: current) }
        layout = .grid
    }

    // MARK: Editing

    /// Edits `key` (the current photo if nil): the gallery with the editor's panel in.
    /// `variant`: that one rather than the one shown.
    func edit(_ key: String? = nil, variant: UUID? = nil) {
        guard let key = key ?? current ?? selectedPhotos.first else { return }
        showGallery(key)
        if let variant { currentVariant = variant }
        editing = true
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
        if currentVariant == id { currentVariant = listing.libraryPhotos[key]?.variants.first { $0.id != id }?.id }
        change("Couldn't delete the variant") { try await $0.deleteVariant(id, of: key) }
    }

    /// Deletes `keys` on every device. The current photo among them: the nearest one left, after
    /// it first, becomes current (the gallery stays on it).
    func deletePhotos(_ keys: [String]) {
        change { $0.remove(Set(keys)) }
        change("Couldn't delete \(keys.count == 1 ? "the photo" : "the photos")", originals: true) { library in
            for key in keys { try await library.deletePhoto(key) }
        }
    }

    private func change(_ title: String, originals: Bool = false, _ work: @escaping (LightsmithLibrary) async throws -> Void) {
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

    /// Find Original…: asks for the photo's original, then relinks it. The viewer, its menu and
    /// the editor's bar all ask from here.
    func findOriginal(of key: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Find the original of \(listing.libraryPhotos[key]?.name ?? key)."
        panel.prompt = "Use This File"
        if panel.runModal() == .OK, let url = panel.url { relink(key, to: url) }
    }

    /// Find Original…: `file` is the photo's original.
    func relink(_ key: String, to file: URL) {
        Task {
            do { try await session.relinkOriginal(of: key, from: file) } catch {
                failure = "Couldn't use that file: \(error.localizedDescription)"
            }
        }
    }
}
