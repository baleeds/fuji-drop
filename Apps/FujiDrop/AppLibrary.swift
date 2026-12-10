import FujiDropKit
import Network
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The Keepers Library on this iPhone (docs/KEEPERS-LIBRARY-PLAN.md): where keeps go. The
/// session itself is `LibrarySession` in FujiDropKit, shared with the Mac; this is what only the
/// iPhone does. Always on once the first-run choice is made (`LibraryChoiceView`); keepers still
/// in Photos from before show until they're moved in. One of two stores for now:
/// - **On this iPhone** (Local folder): On My iPhone › Keepers › Keepers Library, excluded from
///   the phone's backup (the owner's choice, Dec 2: their iCloud space is tight).
/// - **Google Drive**: `Keepers Library` in My Drive, through the Drive API (`DriveStore`), after
///   signing in with Google.
typealias AppLibrary = LibrarySession

extension LibrarySession {
    static let shared = LibrarySession(host: PhoneLibraryHost())

    /// On My iPhone › Keepers › Keepers Library (Documents is shown in the Files app).
    nonisolated static var folderURL: URL {
        URL.documentsDirectory.appendingPathComponent("Keepers Library", isDirectory: true)
    }
}

extension LibrarySession.StoreKind {
    var title: String { self == .local ? "On this iPhone" : "Google Drive" }
    /// Where originals are kept, in a sentence: "in Google Drive", "in the library folder".
    var placeName: String { self == .local ? "the library folder" : "Google Drive" }
    /// What choosing it means (the first-run choice and Settings).
    var detail: String {
        switch self {
        case .drive:
            return "Originals and edits go to a Keepers Library folder in your Google Drive, so they're backed up and other devices can use them. Each photo takes about 30–50 MB of Drive space."
        case .local:
            return "Originals and edits stay on this iPhone, in Files › On My iPhone › Keepers."
        }
    }
    /// The risk to say plainly when choosing it.
    var warning: String? {
        self == .local
            ? "Not in your iPhone's backup: if this iPhone is lost, broken or erased, these photos are gone. Photos you exported stay where you put them."
            : nil
    }
}

/// The iPhone's side of the library session: app state, the local folder, and handing uploads
/// to iOS's background transfers (`BackgroundUploads`).
@MainActor
final class PhoneLibraryHost: LibrarySessionHost {
    var isActive: Bool { UIApplication.shared.applicationState == .active }
    var isInBackground: Bool { UIApplication.shared.applicationState == .background }
    var deviceName: String { UIDevice.current.name }

    func localFolder() throws -> URL? {
        var folder = LibrarySession.folderURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Excluded with everything inside it: the originals aren't in the phone's backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return folder
    }

    func handOverUploads(from store: DriveStore) async {
        await BackgroundUploads.shared.handOver(from: store)
    }

    func takeBackUploads() async {
        await BackgroundUploads.shared.takeBack()
    }

    func beginBackgroundWork(_ name: String) -> () -> Void {
        let app = UIApplication.shared
        var id = UIBackgroundTaskIdentifier.invalid
        id = app.beginBackgroundTask(withName: name) { app.endBackgroundTask(id) }
        return { app.endBackgroundTask(id) }
    }
}

/// Keeps go to the Keepers library while it's on, else to Photos. Removing goes wherever the
/// keep went: library keys are `Shot.key`s, Photos ids are local identifiers.
struct AppKeepDestination: KeepDestination {
    let photos = PhotosKeepDestination()

    var name: String { AppLibrary.isEnabled ? "Keepers Library" : photos.name }

    func keep(_ frame: KeptFrame) async throws -> String {
        guard AppLibrary.isEnabled, let library = await AppLibrary.shared.library else {
            return try await photos.keep(frame)
        }
        let key = try await LibraryKeeping.keep(frame, into: library)
        await AppLibrary.shared.changed(originals: true)
        return key
    }

    func remove(id: String, key: String) async -> Bool {
        // Kept in the library (its id is the key): only the library can remove it, never Photos.
        let libraryKeeper = id == key
        let library = AppLibrary.isEnabled ? await AppLibrary.shared.library : nil
        if let library, await library.item(key) != nil {
            // While the library is on, a keeper in it is removed there (Photos keeps any copy).
            do {
                try await library.deleteKeeper(key)
                await AppLibrary.shared.changed(originals: true)
                return true
            } catch {
                return false
            }
        }
        if libraryKeeper {
            // Gone from the library already (deleted on another device); unknown while it's closed.
            return library != nil
        }
        return await photos.remove(id: id, key: key)
    }

    func isAccessDenied(_ error: Error) -> Bool { photos.isAccessDenied(error) }
}

/// Export records from the Keepers library (the export itself is `LibraryExportQueue`). Each
/// export is recorded on the variant (✓, or ● once it changes).
@MainActor
enum LibraryExporting {
    typealias ExportError = LibraryOriginalError

    /// Records one export; the caller refreshes the Library (`AppLibrary.changed`) once for a batch.
    static func record(_ key: String, variant: UUID, destination: Destination, preset: ExportPreset) async throws {
        guard let library = AppLibrary.shared.library else { return }
        try await library.recordExport(of: key, variant: variant, destination: destination, preset: preset)
    }
}

/// The share sheet for exported files; reports whether they were actually shared.
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    let completed: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, done, _, _ in completed(done) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Moving the keepers saved to Photos into the Keepers library (docs/KEEPERS-LIBRARY-PLAN.md,
/// "Migration from Photos"). One at a time, in the background; stops when asked or when the
/// library closes, and picks up where it left off (keys done are remembered per store).
/// Photos is only read, never changed.
///
/// Each keeper: its RAW copied out of Photos becomes the original; a Keepers edit becomes the
/// main variant's recipe ("Edit"); Photos' rendering of it (with the edit) becomes the preview;
/// and the photo already in Photos is recorded as an export of that variant, so it shows ✓.
/// An edit Keepers can't read (made in Photos, or by a newer Keepers) is left behind: the RAW
/// comes in unedited and it's counted in the summary.
@MainActor
final class LibraryMigration: ObservableObject {
    static let shared = LibraryMigration()

    @Published private(set) var running = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var current: String?
    @Published private(set) var failures: [String] = []
    @Published private(set) var summary: String?
    private var task: Task<Void, Never>?

    private func doneKey(_ kind: AppLibrary.StoreKind) -> String { "library.migrated.\(kind.rawValue)" }

    private func migrated(_ kind: AppLibrary.StoreKind) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: doneKey(kind)) ?? [])
    }

    private func markMigrated(_ key: String, _ kind: AppLibrary.StoreKind) {
        var keys = migrated(kind)
        keys.insert(key)
        UserDefaults.standard.set(Array(keys), forKey: doneKey(kind))
    }

    /// Photos keepers not yet in the library, oldest first.
    func pending(_ model: CullingModel) -> [String] {
        let done = migrated(AppLibrary.shared.storeKind)
        // Library keeps (their id is the key) and keepers already in the library aren't in Photos
        // to move.
        return model.saved.filter { !done.contains($0.key) && $0.value != $0.key && model.keptElsewhereKey($0.key) == nil }
            .map(\.key)
            .sorted { (model.keepers[$0]?.date ?? .distantPast, $0) < (model.keepers[$1]?.date ?? .distantPast, $1) }
    }

    func start(_ model: CullingModel) {
        guard !running, let library = AppLibrary.shared.library else { return }
        let kind = AppLibrary.shared.storeKind
        let todo = pending(model)
        guard !todo.isEmpty else { return }
        running = true
        failures = []
        summary = nil
        done = 0
        total = todo.count
        task = Task {
            var edits = 0, unedited = 0, leftBehind = 0
            for key in todo {
                guard !Task.isCancelled, AppLibrary.shared.library === library, let assetID = model.saved[key] else { break }
                current = model.keepers[key]?.name ?? CullingModel.Shot.name(fromKey: key)
                do {
                    switch try await migrate(key, assetID: assetID, model: model, library: library) {
                    case .edit: edits += 1
                    case .unedited: unedited += 1
                    case .editLeftBehind: leftBehind += 1
                    }
                    markMigrated(key, kind)
                } catch {
                    failures.append("\(current ?? key): \(error.localizedDescription)")
                }
                done += 1
                AppLibrary.shared.changed(originals: true)
            }
            var parts = ["Moved \(edits + unedited + leftBehind) of \(total)", "\(edits) with edits"]
            if leftBehind > 0 { parts.append("\(leftBehind) whose edit Keepers can't read came in unedited") }
            if !failures.isEmpty { parts.append("\(failures.count) failed") }
            if Task.isCancelled { parts.insert("Paused", at: 0) }
            summary = parts.joined(separator: " · ")
            model.camera.record("Migration: \(summary ?? "")" + (failures.isEmpty ? "" : ". " + failures.joined(separator: "; ")))
            current = nil
            running = false
            task = nil
        }
    }

    func stop() { task?.cancel() }

    private enum Outcome { case edit, unedited, editLeftBehind }

    private func migrate(_ key: String, assetID: String, model: CullingModel, library: KeepersLibrary) async throws -> Outcome {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Migrate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await PhotoEditor.open(assetID: assetID, into: folder)
        let record = model.keepers[key]
        let kind: Original.Kind
        switch SaveFormat(rawValue: model.savedFormats[key] ?? "") ?? .raf {
        case .raf: kind = .cameraRAW(session.raw)
        case .dng: kind = .dng
        case .merged: kind = .merged
        }
        let request = KeepRequest(key: key, name: record?.name ?? CullingModel.Shot.name(fromKey: key),
                                  captureDate: record?.date ?? session.asset.creationDate, moment: record?.moment,
                                  original: session.raw, kind: kind, settings: EditSettings(), variantName: "Original")
        let item = try await library.keep(request)
        let main = item.mainVariant

        // The Keepers edit becomes the recipe (unless the variant was already edited here).
        let outcome: Outcome
        if let settings = session.settings {
            if await library.variant(main, of: key)?.isUnedited == true {
                try await library.updateVariant(main, of: key, name: "Edit", settings: settings)
            }
            outcome = .edit
        } else {
            outcome = session.hasOtherEdit || session.hasNewerEdit ? .editLeftBehind : .unedited
        }

        // Photos' rendering, edit included, as the preview.
        var rendered: UIImage?
        await AssetImageLoader.load(session.asset, pixels: CGFloat(LibraryKeeping.previewPixels), contentMode: .aspectFit) {
            rendered = $0
        }
        if let cg = rendered?.cgImage, let data = await Background.decode({ LibraryKeeping.heic(cg) }) {
            _ = try? await library.storePreview(data, for: VariantRef(key: key, id: main))
        }

        // The photo in Photos counts as an export of the variant as it is now (✓, not ●).
        let photos = Destination.photos(localIdentifier: assetID)
        if await library.variant(main, of: key)?.exports.contains(where: { $0.destination == photos }) != true {
            try await library.recordExport(of: key, variant: main, destination: photos, preset: .standard)
        }
        return outcome
    }
}
