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
    /// The toolbar's search: only photos whose name holds it show, in every scope. Empty shows all.
    @Published var search = "" { didSet { if search != oldValue { refreshShown() } } }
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
    /// Where Lightsmith was when it last closed, until the first listing.
    private var restoring: Place?
    /// Something asked for that failed (rename, delete…), shown once.
    @Published var failure: String?

    let session: LibrarySession
    /// Culling, told which frames are kept anywhere.
    private let culling: CullingModel
    private var watch: AnyCancellable?
    /// Saves the place as Lightsmith goes to the back or quits, rather than on every page or scroll.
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
        loading = Task {
            let listing = await LibraryListing.load(library)
            guard !Task.isCancelled, session.library === library else { return }
            self.listing = listing
            months = Self.months(listing.days)
            // Culling shows these as kept, wherever they were kept ("kept anywhere counts").
            let keys = Set(listing.libraryPhotos.keys)
            if culling.keptElsewhere != keys { culling.keptElsewhere = keys }
            loaded = true
            // Back where it was at the last quit, on the first listing only: a library that
            // fills later (a first sync) doesn't move the owner somewhere they didn't choose.
            if let place = restoring {
                restoring = nil
                if !listing.libraryPhotos.isEmpty { restore(place) }
            }
            // The current photo gone in a sync: `refreshShown` moved to the nearest one left;
            // none left, the grid.
            followCurrent()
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
        if let top = place.top { gridTop = top }
        guard let key = place.current, pageIndex[key] != nil else { return }
        if let variant = place.variant { lastVariant[key] = variant }
        layout = place.layout ?? .gallery
        select(key)
        editing = layout == .gallery && place.editing
    }

    private func refreshShown() {
        let inScope = listing.days.filter { day in
            switch scope {
            case .all: return true
            case .day(let id): return day.id == id
            }
        }
        shownDays = Self.matching(search, in: inScope, photos: listing.libraryPhotos)
        pageOrder = shownDays.flatMap(\.libraryPhotos)
        pageIndex = Dictionary(pageOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        dayOf = Dictionary(shownDays.flatMap { day in day.libraryPhotos.map { ($0, day.id) } }, uniquingKeysWith: { a, _ in a })
        picked.show(pageOrder)
    }

    /// `days` regrouped to the photos whose name holds `search` (case and accents aside); days
    /// left with none drop out.
    private static func matching(_ search: String, in days: [LibraryListing.Day],
                                 photos: [String: LibraryListing.LibraryPhoto]) -> [LibraryListing.Day] {
        let search = search.trimmingCharacters(in: .whitespaces)
        guard !search.isEmpty else { return days }
        let found = days.flatMap(\.libraryPhotos).compactMap { photos[$0] }.filter {
            $0.name.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        return LibraryListing.days(found, samples: 0) { (date: $0.date, id: $0.id) }
    }

    var scopeTitle: String {
        switch scope {
        case .all: return "All Photos"
        case .day(let id): return listing.days.first { $0.id == id }?.title ?? ""
        }
    }

    // MARK: The grid's place

    /// The photo at the top of the grid in the scope shown: the grid scrolls there as it
    /// appears and keeps it up to date as it scrolls. Not published: nothing redraws for it.
    var gridTop: String? {
        get { memory[scope]?.top }
        set { memory[scope, default: ScopeMemory()].top = newValue }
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
        if let current { gridTop = current }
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
