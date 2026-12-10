import CoreGraphics
import Foundation

/// Selecting frames and keeping them: selecting saves to the keep destination in the
/// background, and deselecting a kept frame removes it there, so selection always matches
/// what's kept.
extension CullingModel {
    // MARK: Selection

    /// Selected frames by `Shot.key`.
    public var picks: Set<String> { book.picks }
    /// Kept frames: `Shot.key` → the destination's id (a Photos asset id).
    public var saved: [String: String] { book.saved }
    /// The `SaveFormat` each keep used, by `Shot.key`.
    public var savedFormats: [String: String] { book.savedFormats }
    /// Name, date and moment of each selection, by `Shot.key`.
    public var keepers: [String: KeeperRecord] { book.keepers }

    public func isSelected(_ id: String) -> Bool {
        shots[id].map { book.isSelected($0.key) || keptElsewhereKey($0.key) != nil } ?? false
    }

    /// The library's key for a frame kept on any device, if it is: the same file (name and
    /// size), whatever the camera was called where it was kept.
    public func keptElsewhereKey(_ key: String) -> String? {
        if keptElsewhere.isEmpty { return nil }
        return keptElsewhere.contains(key) ? key : keptElsewhereByFile[Shot.fileIdentity(key)]
    }

    /// How many of `ids` are kept (`isSelected`), without building the list.
    public func keptCount(in ids: [String]) -> Int {
        ids.count(where: isSelected)
    }

    /// Selected frames among `ids`, in their order.
    public func selected(in ids: [String]) -> [String] {
        ids.filter(isSelected)
    }

    public func isSaved(_ id: String) -> Bool {
        shots[id].map { book.isSaved($0.key) || keptElsewhereKey($0.key) != nil } ?? false
    }

    /// The destination's id (Photos asset) a saved frame was saved as.
    public func assetID(_ id: String) -> String? {
        shots[id].flatMap { saved[$0.key] }
    }

    /// Selecting saves in the background. Deselecting drops an unsaved frame from the queue,
    /// or asks the destination to remove a saved one (Photos asks the owner, and it stays
    /// selected if they keep it).
    public func toggleSelection(_ id: String) {
        guard let key = shots[id]?.key else { return }
        // Kept only in the library (on another device, say): deselecting removes it there. Not
        // while it's being kept here: that keep finishes and the frame counts as kept.
        if saved[key] == nil, let libraryKey = keptElsewhereKey(key), !book.isWaiting(key) {
            Task { await deleteKeeper(key: libraryKey, assetID: libraryKey) }
            return
        }
        guard book.isSelected(key) else {
            book.select(key)
            recordKeeper(id)
            saves.save([id])
            return
        }
        if let asset = saved[key] {
            Task { await deleteKeeper(key: key, assetID: asset) }
        } else {
            forgetKeepers([key])
            saves.unqueue(key: key)
        }
    }

    /// Asks the destination to remove a kept photo; if it goes, it's forgotten (unsaved on the
    /// card again). Returns whether it was removed.
    @discardableResult
    public func deleteKeeper(key: String, assetID: String) async -> Bool {
        guard await destination.remove(id: assetID, key: key) else { return false }
        keptElsewhere.remove(key)
        forgetKeepers([key])
        return true
    }

    /// Forgets kept photos (Remove from Keepers, or deleted in Photos): they leave the Library
    /// and show as unsaved next time their card is plugged in. The destination is untouched.
    public func forgetKeepers(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        book.forget(keys)
    }

    /// Remembers a selected frame's name, date and moment for the Library. The moment is the
    /// one on screen when it was picked; a save that finishes later keeps it.
    private func recordKeeper(_ id: String) {
        guard let shot = shots[id] else { return }
        let moment = moments.first { $0.contains(id) }?.first.flatMap { shots[$0]?.key }
        book.remember(shot.key, name: id, date: shot.date, moment: moment)
    }

    /// A save finished. Also (re)selects it: it's kept now, even if it was deselected while
    /// being written.
    public func markSaved(id: String, key: String, assetID: String, format: SaveFormat) {
        if shots[id]?.key == key { recordKeeper(id) }
        book.markSaved(key, id: assetID, format: format)
    }

    /// Selected frames on the card not yet kept (e.g. cut off by an earlier unplug), in time
    /// order.
    func unsavedSelections() -> [String] {
        shots.values
            .filter { book.isWaiting($0.key) }
            .sorted { ($0.date ?? .distantPast, $0.id) < ($1.date ?? .distantPast, $1.id) }
            .map(\.id)
    }
}

// MARK: - Keeping

/// Why a frame couldn't be kept.
enum KeepError: LocalizedError {
    case notOnCard, downloadFailed, needsMerge
    var errorDescription: String? {
        switch self {
        case .notOnCard: return "No longer on the card"
        case .needsMerge: return "The merged photo was cleared: merge it again to save it"
        case .downloadFailed: return "Couldn't download the RAW file"
        }
    }
}

/// The work of keeping one frame: get the RAF (shared with compare's cache), render a
/// full-size JPEG, then hand both to the destination as one RAW+JPEG photo with the RAF as
/// the editing base. A merged frame keeps its DNG, with a full-size JPEG rendered from it the
/// same way (the DNG is the editing base). About 3 s per pick on the phone; less if compare already
/// downloaded and decoded the RAF.
///
/// With Settings › Save RAW as › DNG, a camera frame is converted instead (`DNGConverter`:
/// LibRaw decode, linear DNG, JPEG from the same decode) and the DNG becomes the editing base;
/// "Also keep RAF files" copies the original into `ImportConfiguration.keptRAFFolder`.
extension CullingModel: KeepQueueHost {
    public func keepKey(of id: String) -> String? { shots[id]?.key }
    public func isKept(_ id: String) -> Bool { isSaved(id) }
    public func keepThumbnail(of id: String) -> CGImage? { shots[id]?.thumbnail }
    public func prefetch(_ id: String) async { _ = await rawURL(id) }
    public func isAccessDenied(_ error: Error) -> Bool { destination.isAccessDenied(error) }
    public var destinationName: String { destination.name }
    public func record(_ text: String) { camera.record(text) }

    public func keep(id: String, key: String, prefetchNext: @escaping @MainActor () -> Void) async throws {
        // Saved meanwhile (e.g. by a stopped run finishing it): nothing to do.
        guard !isSaved(id) || shots[id]?.key != key else { return }
        let started = Date()
        // A merged frame whose files were cleared waits for Merge again (never merged here).
        if let sources = shots[id]?.mergedFrom, await mergedEntry(sources) == nil {
            throw KeepError.needsMerge
        }
        // Waits out an unplug; nil means it failed or the file is gone.
        guard let cached = await rawURL(id) else {
            try Task.checkCancellation()
            throw shots[id]?.key == key ? KeepError.downloadFailed : KeepError.notOnCard
        }
        try Task.checkCancellation()
        guard let shot = shots[id], shot.key == key else { throw KeepError.notOnCard }

        // Work from hard links in our own folder: the RAF cache keeps only a few files and
        // other downloads may prune them mid-save. Same names, so Photos gets DSCF1234.RAF.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Renders", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func local(_ url: URL) throws -> URL {
            let link = folder.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.linkOrCopy(url, to: link)
            return link
        }

        // Fetch the next selection's RAF while this one renders (camera and CPU in parallel).
        prefetchNext()

        // The pair to save: a JPEG and its RAW (RAF or DNG).
        let jpeg: URL, raw: URL, format: SaveFormat
        var keptRAF: URL?
        if let sources = shot.mergedFrom {
            // A merged frame: its DNG, and a full-size JPEG rendered from it as a RAF save's is
            // (the merge keeps only a preview, `MergePipeline.previewLongEdge`), with the
            // preview's metadata (the reference RAF's). Reuses compare's render if any.
            guard let entry = await mergedEntry(sources) else { throw KeepError.needsMerge }
            let dngLink = try local(entry.dng)
            // Linked as the DNG is, so the metadata survives the cache pruning this merge meanwhile.
            let preview = folder.appendingPathComponent("\(dngLink.deletingPathExtension().lastPathComponent)-metadata.jpg")
            try FileManager.default.linkOrCopy(entry.jpeg, to: preview)
            let decoded = FullResolutionCache.shared.cached(raw: cached)
            jpeg = try await Background.raw { () -> Result<URL, Error> in
                Result { try RAWRenderer.renderJPEG(from: dngLink, image: decoded, metadataFrom: preview, into: folder) }
            }.get()
            (raw, format) = (dngLink, .merged)
        } else if SaveFormat.current == .dng, fujiCamera.supportsXTransProcessing, shot.source.isRAF {
            // LibRaw decode → linear DNG + a JPEG from the same pixels.
            let rafLink = try local(cached)
            let preview = shot.previewURL, name = shot.id
            let output = try await Background.raw { () -> Result<DNGConverter.Output, Error> in
                Result { try DNGConverter.convert(raw: rafLink, preview: preview, name: name, into: folder) }
            }.get()
            output.report.forEach { camera.record("DNG \(id): \($0)") }
            if SaveFormat.keepsRAF {
                await keepOriginal(rafLink, size: shot.size)
                keptRAF = rafLink
            }
            (jpeg, raw, format) = (output.jpeg, output.dng, .dng)
        } else {
            // The RAF, with a full-size JPEG as the editor opens it (Standard stock, see
            // RAWRenderer), reusing compare's render if any.
            let rafLink = try local(cached)
            let decoded = FullResolutionCache.shared.cached(raw: cached)
            jpeg = try await Background.raw { () -> Result<URL, Error> in
                Result { try RAWRenderer.renderJPEG(from: rafLink, image: decoded, into: folder) }
            }.get()
            (raw, format) = (rafLink, .raf)
        }
        try Task.checkCancellation()

        let frame = KeptFrame(key: key, name: shot.id, date: shot.date, moment: keepers[key]?.moment,
                              jpeg: jpeg, raw: raw, format: format, keptRAF: keptRAF)
        let assetID = try await destination.keep(frame)
        markSaved(id: id, key: key, assetID: assetID, format: format)
        camera.record(String(format: "Saved %@ (%@) to %@ in %.1f s", id, raw.pathExtension, destination.name,
                             Date().timeIntervalSince(started)))
    }

    /// Copies the RAF into the kept-RAF folder (Documents/RAF on the phone, which the Files
    /// app shows), off the main actor. A Photos asset holds one RAW, so with DNG saves this is
    /// the only place the original survives. A different file with the same name (another
    /// card) gets its size appended. Best effort: a failure doesn't stop the save.
    private func keepOriginal(_ raw: URL, size: Int64) async {
        let folder = configuration.keptRAFFolder
        let error = await Background.decode { () -> String? in
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var target = folder.appendingPathComponent(raw.lastPathComponent)
            if let existing = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? Int64 {
                if existing == size { return nil }
                let base = raw.deletingPathExtension().lastPathComponent
                target = folder.appendingPathComponent("\(base)-\(size).\(raw.pathExtension)")
                if fm.fileExists(atPath: target.path) { return nil }
            }
            do {
                try fm.linkOrCopy(raw, to: target)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        if let error { camera.record("Keeping \(raw.lastPathComponent) failed: \(error)") }
    }
}
