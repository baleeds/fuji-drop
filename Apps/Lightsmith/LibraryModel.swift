import Combine
import LightsmithKit
import ImageIO
import SwiftUI
import UIKit

/// The Library: the photos in the Lightsmith Library, by day, in time order (moments are for
/// culling; the Library doesn't show them), each with its variants and local previews. Needs no
/// camera.
@MainActor
final class LibraryModel: ObservableObject {
    struct LibraryPhoto: Identifiable {
        /// `Shot.key`.
        let id: String
        /// The main variant's local preview.
        let picture: LibraryPicture
        let name: String
        let date: Date?
        let isEdited: Bool
        /// The camera model, for a paste's mixed-camera warning.
        var camera: String?
        /// Its live variants, oldest first.
        var variants: [VariantInfo] = []
        /// Its original: on this iPhone, in the cloud, uploading, missing.
        var originalStatus: OriginalStatus?
    }

    /// One variant of a library photo, for the viewer's strip.
    struct VariantInfo: Identifiable {
        let id: UUID
        let name: String
        let picture: LibraryPicture
        let state: ExportState
        let isMain: Bool
        let isEdited: Bool
    }

    struct Day: Identifiable {
        let id: String
        /// Its start; nil for undated photos (and More Like This's group).
        let date: Date?
        let title: String
        /// Photo ids in time order.
        let libraryPhotos: [String]
        let sampleIDs: [String]
        /// "14 kept · 9:12 AM – 5:40 PM".
        let subtitle: String
    }

    @Published private(set) var libraryPhotos: [String: LibraryPhoto] = [:]
    @Published private(set) var days: [Day] = []
    /// The days along the scrubber (`LibraryTimeline`).
    private(set) var timeline = LibraryTimeline()
    /// False until the library's first look finishes, so the empty state doesn't flash.
    @Published private(set) var loaded = false
    /// Every photo is in, not the feed's first page alone (`LibraryFeed.partial`): the place
    /// kept from the last launch can be put back.
    @Published private(set) var whole = false
    /// A reload is coming or under way: an empty Library may be about to fill (the first sync
    /// just brought photos in), so it isn't called empty yet.
    @Published private(set) var reloading = false
    /// The days screen's filters (`LibraryFeed.filter`): what they let through shows with the
    /// feed's next revision.
    @Published var filter = LibraryFilter() { didSet { AppLibrary.shared.feed.filter = filter } }
    /// Changes when the Library should go back to its days (More Like This shows its photos there).
    @Published private(set) var toDays = 0

    /// More Like This: the photos most like `key` (with the other filters), on the days screen.
    func moreLikeThis(_ key: String) {
        similarIndexed = AppLibrary.shared.library?.database.hasPrint(key) ?? false
        filter.similar = key
        toDays += 1
    }

    /// Whether the photo More Like This searches from has been indexed (else it finds nothing).
    @Published private(set) var similarIndexed = true

    /// The photo More Like This is showing photos like, by name.
    var similarName: String? {
        filter.similar.map { libraryPhotos[$0]?.name ?? CullingModel.Shot.name(fromKey: $0) }
    }
    /// The library as the feed last gave it (`LibrarySession.feed`), before the search.
    private var listing = LibraryListing()
    /// Something the owner asked for failed (a delete, a variant change): shown, then cleared.
    @Published var failure: Failure?

    struct Failure {
        let title: String
        let message: String
    }

    /// Shows a failure of something the owner asked for, and logs it.
    func report(_ title: String, _ error: Error) {
        model.camera.record("Library: \(title): \(error.localizedDescription)")
        failure = Failure(title: title, message: error.localizedDescription)
    }
    /// Each photo's day id, so the gallery finds its day without scanning every day.
    private var dayOf: [String: String] = [:]

    let model: CullingModel

    init(model: CullingModel) {
        self.model = model
        // The variants shown before are shown again whether or not the place is put back.
        savedPlace = UserDefaults.standard.data(forKey: Self.placeKey).flatMap { try? JSONDecoder().decode(Place.self, from: $0) }
        shownVariants = savedPlace?.variants ?? [:]
        let feed = AppLibrary.shared.feed
        // The Lightsmith Library changed (a keep, an edit, a sync) or opened, as the feed took it in.
        feedObservation = feed.$revision
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.feedChanged() } }
        updatingObservation = feed.$updating
            .removeDuplicates()
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateReloading() } }
        // Not behind an open editor: once, when it closes.
        editorObservation = AppLibrary.shared.$editorOpen
            .removeDuplicates()
            .filter { !$0 }
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.changedWhileEditing else { return }
                    self.feedChanged()
                }
            }
    }

    private var feedObservation: AnyCancellable?
    private var updatingObservation: AnyCancellable?
    private var editorObservation: AnyCancellable?
    /// The library changed while an editor was open: shown when it closes, every photo then.
    private var changedWhileEditing = false

    func start() async {
        feedChanged()
    }

    /// Reloading while the feed is taking a change in, unless that change waits for an editor
    /// to close.
    private func updateReloading() {
        let now = AppLibrary.shared.feed.updating && !changedWhileEditing
        if reloading != now { reloading = now }
    }

    /// Takes in what the feed shows now: only the photos it changed, when it says which. Until the
    /// library's open (or when it can't be), the Library is empty: the store's banner says why.
    private func feedChanged() {
        guard !AppLibrary.shared.editorOpen else {
            changedWhileEditing = true
            return
        }
        let feed = AppLibrary.shared.feed
        defer { updateReloading() }
        guard AppLibrary.shared.library != nil else {
            listing = LibraryListing()
            if !libraryPhotos.isEmpty { show([:]) }
            if AppLibrary.shared.openError != nil, !loaded { loaded = true; whole = true }
            return
        }
        guard feed.loaded else { return }
        listing = feed.listing
        let change = changedWhileEditing ? .everything : feed.lastChange
        changedWhileEditing = false
        var found = libraryPhotos
        if let keys = change.keys {
            for key in keys { found[key] = listing.libraryPhotos[key].flatMap(Self.photo) }
        } else {
            found = listing.libraryPhotos.compactMapValues(Self.photo)
        }
        if change.regrouped, !feed.partial {
            // Culling shows these as kept, wherever they were kept (every photo, not the first page).
            let keys = Set(found.keys)
            if model.keptElsewhere != keys { model.keptElsewhere = keys }
        }
        if change.regrouped || change.refiltered {
            show(found)
        } else {
            libraryPhotos = found
        }
        if !loaded {
            loaded = true
            LaunchTimeline.mark("library model loaded: \(days.count) days")
        }
        if !whole, !feed.partial { whole = true }
    }

    private static func photo(_ libraryPhoto: LibraryListing.LibraryPhoto) -> LibraryPhoto? {
        let variants = libraryPhoto.variants.map { entry in
            VariantInfo(id: entry.id, name: entry.name, picture: LibraryPicture(entry), state: entry.state,
                        isMain: entry.isMain, isEdited: entry.isEdited)
        }
        guard let picture = variants.first(where: \.isMain)?.picture else { return nil }
        return LibraryPhoto(id: libraryPhoto.id, picture: picture, name: libraryPhoto.name, date: libraryPhoto.date,
                            isEdited: libraryPhoto.isEdited, camera: libraryPhoto.camera?.model, variants: variants,
                            originalStatus: libraryPhoto.originalStatus)
    }

    private func show(_ found: [String: LibraryPhoto]) {
        libraryPhotos = found
        regroup()
    }

    /// The days the search and filters show.
    private func regroup() {
        var index: [String: String] = [:]
        let grouped = listing.days(matching: LibraryQuery(), filtered: AppLibrary.shared.feed.filtered,
                                   ranked: AppLibrary.shared.feed.ranked,
                                   samples: DayCollageLayout.samples).map { day in
            for id in day.libraryPhotos { index[id] = day.id }
            return Day(id: day.id, date: day.date, title: day.title, libraryPhotos: day.libraryPhotos, sampleIDs: day.sampleIDs, subtitle: day.subtitle)
        }
        days = grouped
        // Every day card is the same height (`DayCollage`, the stack's spacing).
        timeline = LibraryTimeline(grouped.map { ($0.id, $0.date, 1) })
        dayOf = index
        dayIndex = Dictionary(grouped.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        // What's gone leaves the selection.
        selection.show { self.libraryPhotos(in: $0) }
    }

    /// Each day's place in `days`, so a lookup in a view's body doesn't scan every day.
    private var dayIndex: [String: Int] = [:]

    func day(_ id: String) -> Day? { dayIndex[id].flatMap { days.indices.contains($0) ? days[$0] : nil } }

    /// The id of the day `key` is in, if it's still in the Library.
    func dayID(of key: String) -> String? { dayOf[key] }

    // MARK: Select mode

    /// Select mode, shared by a day's grid and its gallery. Its own object, so a tap redraws
    /// only the views that show the selection.
    let selection = LibrarySelectMode()

    /// Every action on photos, and its sheets (`PhoneLibraryActions`).
    lazy var actions = PhoneLibraryActions(library: self)

    /// The day's photos, which select mode picks from.
    func libraryPhotos(in dayID: String) -> [String] { day(dayID)?.libraryPhotos ?? [] }

    // MARK: Where it was

    /// The variant shown of each photo, when it isn't the main one, as the viewer left it:
    /// shown again when the photo is opened again, this launch or the next. Not published:
    /// only the viewer shows it, from its own copy.
    var shownVariants: [String: UUID] = [:]
    /// The photo last shown in the viewer: Back to its day scrolls there, and the viewer is
    /// saved on it.
    var lastViewed: String?

    private struct Place: Codable {
        var path: [LibraryRoute]
        var variants: [String: UUID]
    }
    private static let placeKey = "library.place"
    /// The place saved at the last launch (read in `init`), until it's put back.
    private var savedPlace: Place?
    /// The saved place has been put back (or there was none to): until then it isn't written
    /// over.
    private var placeRestored = false

    /// Saved going to the background: the Library's screens (`path`), the viewer on the photo
    /// it's showing, and the variants shown.
    func savePlace(_ path: [LibraryRoute]) {
        guard placeRestored else { return }
        var path = path
        if case .photo? = path.last, let libraryPhoto = lastViewed {
            path[path.count - 1] = .photo(LibraryPhotoRef(key: libraryPhoto))
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(Place(path: path, variants: shownVariants)), forKey: Self.placeKey)
    }

    /// `path` with the screens saved at the last launch put back, if the owner hasn't gone in
    /// yet: as far as the Library still has them (a day or photo that's gone ends them there).
    func restorePlace(over path: [LibraryRoute]) -> [LibraryRoute] {
        placeRestored = true
        guard path.isEmpty, let place = savedPlace else { return path }
        return Array(place.path.prefix { route in
            switch route {
            case .day(let ref): return day(ref.id) != nil
            case .photo(let ref): return dayOf[ref.key] != nil
            }
        })
    }

    func timeLabel(_ id: String) -> String {
        guard let libraryPhoto = libraryPhotos[id] else { return "" }
        return libraryPhoto.date?.formatted(date: .omitted, time: .shortened) ?? libraryPhoto.name
    }

    /// Deletes a photo from the library: its original and every variant, on every device.
    func delete(_ id: String) async {
        guard libraryPhotos[id] != nil, let library = AppLibrary.shared.library else { return }
        do {
            try await library.deletePhoto(id)
            model.forgetPhotos([id])
            AppLibrary.shared.changed(originals: true)
        } catch {
            report("Couldn't Delete Photo", error)
        }
    }
}

/// Select mode and what's picked, shared by a day's grid and its gallery: one selection
/// (`LibrarySelection`, as on the Mac) for the day being selected in.
@MainActor
final class LibrarySelectMode: ObservableObject {
    @Published private(set) var selecting = false
    @Published private(set) var picked = LibrarySelection()
    /// The day `picked` holds.
    private var day: String?

    /// Select mode in `dayID` (its pickable photos `keys`), with `key` picked if given. Picks
    /// already made in that day stay.
    func start(in dayID: String, keys: [String], with key: String? = nil) {
        if day != dayID {
            day = dayID
            picked = LibrarySelection(keys)
        }
        if let key { picked.add(key) }
        selecting = true
    }

    /// Cancel: select mode ends and nothing stays picked.
    func stop() {
        selecting = false
        picked.selectNone()
    }

    /// A tap in select mode: picks `key`, or unpicks it.
    func toggle(_ key: String) { picked.click(key, .toggle) }

    func toggleAll() { picked.toggleAll() }

    /// The Library changed: what's gone leaves the selection.
    func show(_ keys: (String) -> [String]) {
        if let day { picked.show(keys(day)) }
    }
}

struct LibraryPicture {
    let key: String
    let variant: UUID
    /// The small preview, for tiles (`LibraryListing.VariantEntry.previewURL`); may not be rendered yet.
    let url: URL
    let version: String
    /// The variant as of its last change, whatever its preview file (`LibraryImageLoader.showJustEdited`).
    let change: String
    /// Width over height, once its preview has been read.
    let aspect: Double?

    /// `variant`'s preview at `url`, versioned by its last change and by the file: a preview
    /// fetched or rewritten later (the editor's, another device's change rendered here) loads,
    /// never the one before it.
    init(key: String, variant: Variant, url: URL) {
        self.init(LibraryListing.VariantEntry(key: key, variant: variant, previewURL: url, isMain: false))
    }

    static func change(of variant: Variant) -> String { LibraryListing.VariantEntry.change(of: variant) }

    init(_ entry: LibraryListing.VariantEntry) {
        key = entry.key
        variant = entry.id
        url = entry.previewURL
        version = entry.previewVersion
        change = entry.change
        aspect = entry.aspect
    }
}

/// Loads library previews from disk, downsampled, off the main thread.
@MainActor
enum LibraryImageLoader {
    /// The pictures editors just closed on, by variant: the Library shows the edit at once,
    /// while its preview file is still being written. Only for the variant as it was then
    /// (`LibraryPicture.change`): another edit or a sync no longer matches.
    private static var justEdited: [UUID: (change: String, image: CGImage)] = [:]
    private static var memoryWarnings: NSObjectProtocol?

    static func showJustEdited(_ image: CGImage, for variant: Variant) {
        justEdited[variant.id] = (LibraryPicture.change(of: variant), image)
        // Each is a full preview's worth of pixels: let go of them all when memory is short
        // (the Library then shows the previews on disk until the new ones are written).
        memoryWarnings = memoryWarnings ?? NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { justEdited = [:] } }
    }

    /// `variant`'s preview file is written for `change`: it loads from there from now on. A
    /// stand-in for a later change stays until its own file is written.
    static func dropJustEdited(_ variant: Variant) {
        if justEdited[variant.id]?.change == LibraryPicture.change(of: variant) { justEdited[variant.id] = nil }
    }

    private static func justEditedImage(for picture: LibraryPicture) -> CGImage? {
        guard let fresh = justEdited[picture.variant], fresh.change == picture.change else { return nil }
        return fresh.image
    }

    /// The preview at `pixels` on its long side, through `ImagePipeline` (`priority`: `.nearby`
    /// for a pager's neighbours). Nil while it isn't rendered yet, so it's tried again later.
    /// For a tile: the small preview at most (`loadFull` for a viewer).
    static func load(_ picture: LibraryPicture, pixels: Int, priority: ImagePipeline.Priority = .visible) async -> UIImage? {
        let image: CGImage?
        if let fresh = justEditedImage(for: picture) {
            image = await ImagePipeline.shared.image(for: .init(key: "justEdited:\(picture.change)@\(pixels)", priority: priority) {
                ImageLoading.thumbnail(of: fresh, maxPixelSize: pixels)
            })
        } else {
            image = await ImagePipeline.shared.file(picture.url, key: LightsmithLibrary.pictureKey(picture.version, full: false),
                                                    pixels: min(pixels, PreviewTiers.smallPixels), priority: priority)
        }
        return image.map { UIImage(cgImage: $0) }
    }

    /// The gallery's picture: the small preview at once, then the full one
    /// (`LightsmithLibrary.picture`, fetched from the store the first time).
    static func loadFull(_ picture: LibraryPicture, pixels: Int, priority: ImagePipeline.Priority,
                         deliver: @escaping @MainActor (UIImage) -> Void) async {
        guard justEditedImage(for: picture) == nil, let library = AppLibrary.shared.library else {
            if let image = await load(picture, pixels: pixels, priority: priority) { deliver(image) }
            return
        }
        await library.picture(of: VariantRef(key: picture.key, id: picture.variant), version: picture.version,
                              pixels: pixels, priority: priority) { deliver(UIImage(cgImage: $0)) }
    }
}
