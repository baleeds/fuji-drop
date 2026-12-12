import Combine
import FujiDropKit
import ImageIO
import Photos
import SwiftUI
import UIKit

/// The Library: photos saved by Keepers that are still in Photos, by day, in time order (moments
/// are for culling; the Library doesn't show them). Built from `CullingModel.saved` (what's kept) and `keepers` (name,
/// date, moment), with images and edits read from Photos. Needs no camera.
///
/// Photos deleted outside Keepers drop out. With full Photos access they're also forgotten,
/// so they show as unsaved next time their card is plugged in; with limited access a missing
/// photo may just be hidden from Keepers, so nothing is forgotten.
@MainActor
final class LibraryModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    struct Keeper: Identifiable {
        /// `Shot.key`.
        let id: String
        let picture: KeeperPicture
        let name: String
        let date: Date?
        let isEdited: Bool
        /// The camera model, for a paste's mixed-camera warning (library keepers).
        var camera: String?
        /// A library keeper's live variants, oldest first.
        var variants: [VariantInfo] = []
        /// A library keeper's original: on this iPhone, in the cloud, uploading, missing.
        var originalStatus: OriginalStatus?

        /// The Photos asset, for keepers still read from Photos.
        var asset: PHAsset? {
            if case .photos(let asset) = picture { return asset }
            return nil
        }
        var isInLibrary: Bool { asset == nil }
    }

    /// One variant of a library keeper, for the viewer's strip.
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
        let title: String
        /// Keeper ids in time order.
        let keepers: [String]
        let sampleIDs: [String]
        /// "14 kept · 9:12 AM – 5:40 PM".
        let subtitle: String
    }

    enum Access: Equatable {
        case unknown, full, limited, denied
        var canRead: Bool { self == .full || self == .limited }
    }

    /// What a reload reads from the culling model: kept assets and their records.
    private struct Kept: Equatable {
        let saved: [String: String]
        let keepers: [String: KeeperRecord]
    }

    @Published private(set) var keepers: [String: Keeper] = [:]
    @Published private(set) var days: [Day] = []
    @Published private(set) var access = Access.unknown
    /// False until the first look (library or Photos) finishes, so the empty state doesn't flash.
    @Published private(set) var loaded = false
    /// A reload is coming or under way: an empty Library may be about to fill (the first sync
    /// just brought keepers in), so it isn't called empty yet.
    @Published private(set) var reloading = false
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
    /// Each keeper's day id, so the gallery finds its day without scanning every day.
    private var dayOf: [String: String] = [:]

    let model: CullingModel
    private var observation: AnyCancellable?
    private var registered = false
    private var pendingReload: Task<Void, Never>?
    /// The last fetch, so Photos changes that don't touch a keeper are ignored.
    private var fetched: PHFetchResult<PHAsset>?

    init(model: CullingModel) {
        self.model = model
        super.init()
        // The variants shown before are shown again whether or not the place is put back.
        savedPlace = UserDefaults.standard.data(forKey: Self.placeKey).flatMap { try? JSONDecoder().decode(Place.self, from: $0) }
        shownVariants = savedPlace?.variants ?? [:]
        // Saves, removals and new moments land in `saved` and `keepers`; reload a moment later.
        observation = model.$book
            .map { (book: PickBook) -> Kept in Kept(saved: book.saved, keepers: book.keepers) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleReload() } }
        // The Keepers library changed (or was turned on or off).
        libraryObservation = AppLibrary.shared.$revision
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.libraryChanged() } }
        // Not behind an open editor: once, when it closes.
        editorObservation = AppLibrary.shared.$editorOpen
            .removeDuplicates()
            .filter { !$0 }
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.changedWhileEditing else { return }
                    self.changedWhileEditing = false
                    self.scheduleReload()
                }
            }
    }

    private var libraryObservation: AnyCancellable?
    private var editorObservation: AnyCancellable?
    /// The library changed while an editor was open: reload when it closes.
    private var changedWhileEditing = false

    private func libraryChanged() {
        guard !AppLibrary.shared.editorOpen else { changedWhileEditing = true; return }
        scheduleReload()
    }
    private var libraryLoad: Task<Void, Never>?

    /// Asks for Photos access if there's anything to show, then loads.
    func start() async {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined, !model.saved.isEmpty {
            _ = await PhotoSaver.requestAccess()
        }
        reload()
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            // Only edits and deletions of keepers matter (new saves arrive through `saved`).
            guard let fetched = self.fetched, changeInstance.changeDetails(for: fetched) != nil else { return }
            self.scheduleReload()
        }
    }

    private func scheduleReload() {
        if !reloading { reloading = true }
        pendingReload?.cancel()
        pendingReload = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    func reload() {
        // The Keepers library, while it's on, is the only source (migration brings Photos keepers in).
        if !AppLibrary.shared.isEnabled, !model.keptElsewhere.isEmpty { model.keptElsewhere = [] }
        if let library = AppLibrary.shared.library {
            fetched = nil
            if !reloading { reloading = true }
            libraryLoad?.cancel()
            libraryLoad = Task { [weak self] in await self?.reloadLibrary(library) }
            return
        }
        let newAccess: Access
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: newAccess = .full
        case .limited: newAccess = .limited
        case .denied, .restricted: newAccess = .denied
        default: newAccess = .unknown
        }
        if access != newAccess { access = newAccess }
        defer {
            if !loaded { loaded = true }
            if reloading { reloading = false }
        }
        // Watch Photos for edits and deletions once there's access (possibly granted by the
        // first save, after launch).
        if !registered, access.canRead {
            PHPhotoLibrary.shared().register(self)
            registered = true
        }
        let saved = model.saved, records = model.keepers
        guard access.canRead, !saved.isEmpty else {
            fetched = nil
            if !keepers.isEmpty { show([:]) }
            return
        }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: Array(saved.values), options: nil)
        fetched = result
        var assets: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in assets[asset.localIdentifier] = asset }

        var found: [String: Keeper] = [:]
        var missing: [String] = []
        for (key, assetID) in saved {
            guard let asset = assets[assetID] else { missing.append(key); continue }
            let record = records[key]
            found[key] = Keeper(id: key, picture: .photos(asset), name: record?.name ?? CullingModel.Shot.name(fromKey: key),
                                date: record?.date ?? asset.creationDate,
                                isEdited: asset.hasAdjustments)
        }
        show(found)
        // Deleted in Photos: forget them, but only when Keepers can see the whole library.
        if access == .full, !missing.isEmpty {
            model.camera.record("Library: \(missing.count) kept photos are no longer in Photos; forgetting them.")
            model.forgetKeepers(missing)
        }
    }

    /// Keepers from the Keepers library: each one's main variant and its local preview.
    private func reloadLibrary(_ library: KeepersLibrary) async {
        var found: [String: Keeper] = [:]
        for (key, keeper) in await LibraryListing.keepers(in: library) {
            let variants = keeper.variants.map { entry in
                VariantInfo(id: entry.id, name: entry.name, picture: LibraryPicture(entry), state: entry.state,
                            isMain: entry.isMain, isEdited: entry.isEdited)
            }
            guard let picture = variants.first(where: \.isMain)?.picture else { continue }
            found[key] = Keeper(id: key, picture: .library(picture), name: keeper.name, date: keeper.date,
                                isEdited: keeper.isEdited, camera: keeper.camera?.model, variants: variants,
                                originalStatus: keeper.originalStatus)
        }
        guard !Task.isCancelled, AppLibrary.shared.library === library else { return }
        // Culling shows these as kept, wherever they were kept.
        let keys = Set(found.keys)
        if model.keptElsewhere != keys { model.keptElsewhere = keys }
        if access != .full { access = .full }
        show(found)
        if !loaded { loaded = true }
        if reloading { reloading = false }
    }

    private func show(_ found: [String: Keeper]) {
        var index: [String: String] = [:]
        let grouped = LibraryListing.days(Array(found.values), samples: DayCollageLayout.samples) { ($0.date, $0.id) }.map { day in
            for id in day.keepers { index[id] = day.id }
            return Day(id: day.id, title: day.title, keepers: day.keepers, sampleIDs: day.sampleIDs, subtitle: day.subtitle)
        }
        keepers = found
        days = grouped
        dayOf = index
        dayIndex = Dictionary(grouped.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        // What's gone leaves the selection.
        selection.show { self.selectableKeepers(in: $0) }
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

    /// The day's keepers select mode can pick (in the Keepers library).
    func selectableKeepers(in dayID: String) -> [String] { selectable(day(dayID)?.keepers ?? []) }

    // MARK: Where it was

    /// The variant shown of each keeper, when it isn't the main one, as the viewer left it:
    /// shown again when the keeper is opened again, this launch or the next. Not published:
    /// only the viewer shows it, from its own copy.
    var shownVariants: [String: UUID] = [:]
    /// The keeper last shown in the viewer: Back to its day scrolls there, and the viewer is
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
        if case .photo? = path.last, let keeper = lastViewed {
            path[path.count - 1] = .photo(LibraryPhotoRef(key: keeper))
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

    /// The ones select mode can pick (in the library, so they can be exported).
    func selectable(_ ids: [String]) -> [String] {
        ids.filter { keepers[$0]?.isInLibrary == true }
    }

    func timeLabel(_ id: String) -> String {
        guard let keeper = keepers[id] else { return "" }
        return keeper.date?.formatted(date: .omitted, time: .shortened) ?? keeper.name
    }

    /// Remove from Keepers: leaves Photos alone.
    func remove(_ id: String) {
        model.forgetKeepers([id])
    }

    /// Delete from Photos (iOS asks to confirm), or, for a library keeper, from the library:
    /// its original and every variant, on every device.
    func delete(_ id: String) async {
        guard let keeper = keepers[id] else { return }
        if let asset = keeper.asset {
            await model.deleteKeeper(key: id, assetID: asset.localIdentifier)
        } else if let library = AppLibrary.shared.library {
            do {
                try await library.deleteKeeper(id)
                model.forgetKeepers([id])
                AppLibrary.shared.changed(originals: true)
            } catch {
                report("Couldn't Delete Keeper", error)
            }
        }
    }
}

/// Select mode and what's picked, shared by a day's grid and its gallery: one selection
/// (`LibrarySelection`, as on the Mac) for the day being selected in. Only keepers in the Keepers
/// library can be picked: the selection holds only those.
@MainActor
final class LibrarySelectMode: ObservableObject {
    @Published private(set) var selecting = false
    @Published private(set) var picked = LibrarySelection()
    /// The day `picked` holds.
    private var day: String?

    /// Select mode in `dayID` (its pickable keepers `keys`), with `key` picked if given. Picks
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

/// Where a keeper's picture comes from: Photos (with any edit), or the Keepers library's
/// local preview of its main variant.
enum KeeperPicture {
    case photos(PHAsset)
    case library(LibraryPicture)

    /// Changes when the picture does: keys decoded images.
    var versionKey: String {
        switch self {
        case .photos(let asset): return asset.versionKey
        case .library(let picture): return picture.version
        }
    }

    /// Width over height, when known without decoding.
    @MainActor var aspect: CGFloat? {
        switch self {
        case .photos(let asset): return CGFloat(asset.pixelWidth) / CGFloat(max(asset.pixelHeight, 1))
        case .library(let picture): return LibraryImageLoader.aspect(of: picture)
        }
    }
}

struct LibraryPicture {
    let key: String
    let variant: UUID
    /// The local preview (~1920 px); may not be rendered yet.
    let url: URL
    let version: String
    /// The variant as of its last change, whatever its preview file (`LibraryImageLoader.showJustEdited`).
    let change: String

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
    }
}

/// Loads library previews from disk, downsampled, off the main thread.
@MainActor
enum LibraryImageLoader {
    /// Each preview's shape, with the version it was read from: a rewritten preview (a crop)
    /// may have another.
    private static var aspects: [URL: (version: String, aspect: CGFloat)] = [:]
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

    static func aspect(of picture: LibraryPicture) -> CGFloat? {
        if let image = justEditedImage(for: picture) { return CGFloat(image.width) / CGFloat(max(image.height, 1)) }
        let url = picture.url
        if let known = aspects[url], known.version == picture.version { return known.aspect }
        guard let aspect = ImageLoading.aspect(at: url).map({ CGFloat($0) }) else { return nil }
        aspects[url] = (picture.version, aspect)
        return aspect
    }

    /// The preview at `pixels` on its long side, through `ImagePipeline` (`priority`: `.nearby`
    /// for a pager's neighbours). Nil while it isn't rendered yet, so it's tried again later.
    static func load(_ picture: LibraryPicture, pixels: Int,
                     priority: ImagePipeline.Priority = .visible) async -> UIImage? {
        let image: CGImage?
        if let fresh = justEditedImage(for: picture) {
            image = await ImagePipeline.shared.image(for: .init(key: "justEdited:\(picture.change)@\(pixels)", priority: priority) {
                ImageLoading.thumbnail(of: fresh, maxPixelSize: pixels)
            })
        } else {
            image = await ImagePipeline.shared.file(picture.url, key: "library:\(picture.version)", pixels: pixels, priority: priority)
        }
        return image.map { UIImage(cgImage: $0) }
    }
}

extension PHAsset {
    /// Changes when the photo or its edit does: keys decoded images.
    var versionKey: String { "\(localIdentifier)|\(modificationDate?.timeIntervalSince1970 ?? 0)" }
}

/// Loads kept photos' images from Photos (edits included).
@MainActor
enum AssetImageLoader {
    static let manager = PHImageManager.default()

    /// The image at `pixels` on its long side; calls `update` once with a quick, soft version
    /// and again with the sharp one. Cancels with the task.
    static func load(_ asset: PHAsset, pixels: CGFloat, contentMode: PHImageContentMode = .aspectFill,
                     update: @escaping (UIImage) -> Void) async {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        options.resizeMode = .fast
        let size = CGSize(width: pixels, height: pixels)
        let request = ImageRequest()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                // Cancelled before getting here: don't start.
                guard !request.isFinished, !Task.isCancelled else { done.resume(); return }
                request.continuation = done
                request.id = manager.requestImage(for: asset, targetSize: size, contentMode: contentMode,
                                                  options: options) { image, info in
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    MainActor.assumeIsolated {
                        if let image, !request.isFinished { update(image) }
                        if !degraded || info?[PHImageErrorKey] != nil { request.finish() }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                manager.cancelImageRequest(request.id)
                request.finish()
            }
        }
    }
}

/// One Photos image request: its id (to cancel) and the wait for it, resumed exactly once.
@MainActor
private final class ImageRequest {
    var id: PHImageRequestID = PHInvalidImageRequestID
    var continuation: CheckedContinuation<Void, Never>?
    private(set) var isFinished = false

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        continuation?.resume()
        continuation = nil
    }
}

