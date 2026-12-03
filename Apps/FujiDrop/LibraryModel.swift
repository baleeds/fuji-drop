import Combine
import FujiDropKit
import Photos
import SwiftUI
import UIKit

/// The Library: photos saved by Keepers that are still in Photos, by day and by the moment
/// they were picked from. Built from `CullingModel.saved` (what's kept) and `keepers` (name,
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
        let asset: PHAsset
        let name: String
        let date: Date?
        let moment: String?

        var isEdited: Bool { asset.hasAdjustments }
    }

    struct Day: Identifiable {
        let id: String
        let title: String
        /// Keeper ids, each moment in time order.
        let moments: [[String]]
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
    /// False until the first look in Photos finishes, so the empty state doesn't flash.
    @Published private(set) var loaded = false
    /// Each keeper's moment, so a viewer finds its moment without scanning every day.
    private var momentOf: [String: [String]] = [:]

    let model: CullingModel
    private var observation: AnyCancellable?
    private var registered = false
    private var pendingReload: Task<Void, Never>?
    /// The last fetch, so Photos changes that don't touch a keeper are ignored.
    private var fetched: PHFetchResult<PHAsset>?

    init(model: CullingModel) {
        self.model = model
        super.init()
        // Saves, removals and new moments land in `saved` and `keepers`; reload a moment later.
        observation = model.$book
            .map { (book: PickBook) -> Kept in Kept(saved: book.saved, keepers: book.keepers) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleReload() } }
    }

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
        pendingReload?.cancel()
        pendingReload = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    func reload() {
        let newAccess: Access
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: newAccess = .full
        case .limited: newAccess = .limited
        case .denied, .restricted: newAccess = .denied
        default: newAccess = .unknown
        }
        if access != newAccess { access = newAccess }
        defer { if !loaded { loaded = true } }
        // Watch Photos for edits and deletions once there's access (possibly granted by the
        // first save, after launch).
        if !registered, access.canRead {
            PHPhotoLibrary.shared().register(self)
            registered = true
        }
        let saved = model.saved, records = model.keepers
        guard access.canRead, !saved.isEmpty else {
            fetched = nil
            if !keepers.isEmpty { keepers = [:]; days = []; momentOf = [:] }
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
            found[key] = Keeper(id: key, asset: asset, name: record?.name ?? CullingModel.Shot.name(fromKey: key),
                                date: record?.date ?? asset.creationDate, moment: record?.moment)
        }
        var index: [String: [String]] = [:]
        let grouped = DayGrouping.group(Array(found.values), date: \.date).map { group in
            let moments = KeeperGrouping.moments(group.items, date: \.date, moment: \.moment,
                                                 burstGap: model.grouper.burstGap)
            let flat = moments.flatMap { $0 }
            for moment in moments { for keeper in moment { index[keeper.id] = moment.map(\.id) } }
            let count = flat.count == 1 ? "1 kept" : "\(flat.count) kept"
            return Day(id: group.id, title: DayGrouping.title(group.day), moments: moments.map { $0.map(\.id) },
                       sampleIDs: TimeSampling.spread(flat, count: DayCollageLayout.samples, date: \.date).map(\.id),
                       subtitle: [count, DayGrouping.timeSpan(flat.compactMap(\.date))].compactMap { $0 }
                           .joined(separator: " · "))
        }
        keepers = found
        days = grouped
        momentOf = index
        // Deleted in Photos: forget them, but only when Keepers can see the whole library.
        if access == .full, !missing.isEmpty {
            model.camera.record("Library: \(missing.count) kept photos are no longer in Photos; forgetting them.")
            model.forgetKeepers(missing)
        }
    }

    func day(_ id: String) -> Day? { days.first { $0.id == id } }

    /// The moment as it is now (removing a photo shrinks it).
    func liveMoment(_ ids: [String]) -> [String] {
        ids.lazy.compactMap { self.momentOf[$0] }.first ?? []
    }

    func timeLabel(_ id: String) -> String {
        guard let keeper = keepers[id] else { return "" }
        return keeper.date?.formatted(date: .omitted, time: .shortened) ?? keeper.name
    }

    /// Remove from Keepers: leaves Photos alone.
    func remove(_ id: String) {
        model.forgetKeepers([id])
    }

    /// Delete from Photos (iOS asks to confirm).
    func delete(_ id: String) async {
        guard let assetID = keepers[id]?.asset.localIdentifier else { return }
        await model.deleteKeeper(key: id, assetID: assetID)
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
