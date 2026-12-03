import FujiDropKit
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The Keepers library on this iPhone (docs/KEEPERS-LIBRARY-PLAN.md), behind Settings ›
/// Developer › "Keepers library (in progress)". Off, Keepers saves to Photos as always. On,
/// keeps go into the library, in one of two stores for now:
/// - **On this iPhone** (Local folder): On My iPhone › Keepers › Keepers Library, excluded from
///   the phone's backup (the owner's choice, Dec 2: their iCloud space is tight).
/// - **Google Drive**: `Keepers Library` in My Drive, through the Drive API (`DriveStore`), after
///   signing in with Google.
/// Each store has its own catalog (Application Support/Library/<store>), so switching never
/// mixes them.
@MainActor
final class AppLibrary: ObservableObject {
    static let shared = AppLibrary()

    enum StoreKind: String, CaseIterable {
        case local, drive
        var title: String { self == .local ? "On this iPhone" : "Google Drive" }
    }

    static let enabledKey = "library.enabled"
    static let storeKey = "library.store"
    static let clientIDKey = "library.driveClientID"
    /// Read from any thread (the keep destination checks it per keep).
    nonisolated static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// Open while the library is on (and, for Google Drive, signed in).
    @Published private(set) var library: KeepersLibrary?
    @Published private(set) var storeKind: StoreKind
    /// Why it couldn't open or sync, for Settings.
    @Published private(set) var openError: String?
    /// Bumped whenever the library changes here (a keep, a delete, a sync), for views.
    @Published private(set) var revision = 0
    @Published private(set) var driveSignedIn = false
    @Published private(set) var driveStatus: String?
    @Published var driveClientID: String {
        didSet { UserDefaults.standard.set(driveClientID, forKey: Self.clientIDKey); makeAuth() }
    }
    private(set) var driveAuth: DriveAuth?
    private var driveStore: DriveStore?
    private var syncing = false
    private var poller: Task<Void, Never>?
    /// When the last sync finished.
    @Published private(set) var lastSync: Date?
    /// How often to look for other devices' changes while Keepers is open (Google Drive only:
    /// a folder on this iPhone has no other devices). One change-feed request each time.
    static let pollInterval: Duration = .seconds(60)

    /// While the app is in front: syncs now, then every `pollInterval`.
    func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            await self?.sync()
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self, self.storeKind == .drive else { continue }
                await self.sync()
            }
        }
    }

    func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    /// On My iPhone › Keepers › Keepers Library (Documents is shown in the Files app).
    nonisolated static var folderURL: URL {
        URL.documentsDirectory.appendingPathComponent("Keepers Library", isDirectory: true)
    }

    nonisolated static func catalogURL(_ kind: StoreKind) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(kind == .local ? "Local" : "Drive", isDirectory: true)
    }

    private init() {
        storeKind = StoreKind(rawValue: UserDefaults.standard.string(forKey: Self.storeKey) ?? "") ?? .local
        // Pasted in Settings, else built in (GOOGLE_CLIENT_ID in Config/Local.xcconfig).
        let pasted = UserDefaults.standard.string(forKey: Self.clientIDKey) ?? ""
        let builtIn = (Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String) ?? ""
        driveClientID = pasted.isEmpty ? builtIn : pasted
        makeAuth()
        if Self.isEnabled { open() }
    }

    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on { open() } else { close() }
        objectWillChange.send()
        revision += 1
    }

    func setStore(_ kind: StoreKind) {
        guard kind != storeKind else { return }
        close()
        storeKind = kind
        UserDefaults.standard.set(kind.rawValue, forKey: Self.storeKey)
        if isEnabled { open() }
        revision += 1
    }

    private func close() {
        if let library { Task { try? await library.save() } }
        library = nil
        driveStore = nil
        openError = nil
    }

    private func makeAuth() {
        let id = driveClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.hasSuffix(".apps.googleusercontent.com") else {
            driveAuth = nil
            driveSignedIn = false
            return
        }
        guard driveAuth?.clientID != id else { return }
        let auth = DriveAuth(clientID: id, storage: KeychainDriveTokenStorage())
        driveAuth = auth
        Task { driveSignedIn = await auth.isSignedIn }
    }

    private func open() {
        guard library == nil else { return }
        do {
            let catalog = Self.catalogURL(storeKind)
            let device = try DeviceID.local(in: catalog, name: UIDevice.current.name)
            let store: LibraryStore
            switch storeKind {
            case .local:
                var folder = Self.folderURL
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Excluded with everything inside it: the originals aren't in the phone's backup.
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                store = FolderStore(folder: LibraryFolder(root: folder),
                                    stateDirectory: KeepersLibrary.syncDirectory(in: catalog))
            case .drive:
                guard let auth = driveAuth, driveSignedIn else {
                    openError = "Sign in with Google to use the library in Google Drive."
                    return
                }
                let drive = DriveStore(auth: auth, stateDirectory: KeepersLibrary.syncDirectory(in: catalog),
                                       cacheDirectory: URL.cachesDirectory.appendingPathComponent("LibraryDrive", isDirectory: true))
                driveStore = drive
                store = drive
            }
            library = try KeepersLibrary(store: store, catalogDirectory: catalog, device: device)
            openError = nil
            Task { await sync() }
        } catch {
            openError = error.localizedDescription
        }
    }

    // MARK: Google sign-in

    /// Signs in through the web sheet (`authenticate` presents it), then opens the library.
    func signInWithGoogle(_ authenticate: (URL, String) async throws -> URL) async {
        guard let auth = driveAuth else { openError = "Paste Keepers' iOS client ID first."; return }
        do {
            let callback = try await authenticate(await auth.signInURL(), auth.callbackScheme)
            try await auth.finishSignIn(callback: callback)
            driveSignedIn = true
            openError = nil
            if isEnabled, storeKind == .drive { open() }
        } catch {
            openError = "Google sign-in: \(error.localizedDescription)"
        }
    }

    func signOutOfGoogle() async {
        await driveAuth?.signOut()
        driveSignedIn = false
        if storeKind == .drive { close() }
        revision += 1
    }

    // MARK: Syncing

    /// Brings in other devices' changes, resumes uploads, and (Google Drive) refreshes the
    /// snapshot a new device starts from. On opening and each time the app comes forward.
    func sync() async {
        guard let library, !syncing else { return }
        syncing = true
        defer { syncing = false }
        if let driveStore { await driveStore.resumeUploads() }
        do {
            let report = try await library.reconcile()
            openError = nil
            if let driveStore, !(report.added.isEmpty && report.updated.isEmpty && report.removed.isEmpty) {
                _ = try? await driveStore.writeSnapshot()
            }
            lastSync = Date()
        } catch {
            openError = error.localizedDescription
        }
        await updateDriveStatus()
        revision += 1
    }

    func updateDriveStatus() async {
        guard let driveStore else { driveStatus = nil; return }
        let uploads = await driveStore.pendingUploads().count
        var parts: [String] = []
        if uploads > 0 { parts.append(uploads == 1 ? "1 original uploading" : "\(uploads) originals uploading") }
        if let error = await driveStore.lastUploadError { parts.append("Upload: \(error.localizedDescription)") }
        if let error = await driveStore.lastSyncError { parts.append("Sync: \(error.localizedDescription)") }
        driveStatus = parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
    }

    func changed() { revision += 1 }

    /// Saves the catalog and the store's state (going to the background).
    func save() async {
        try? await library?.save()
    }
}

/// Keeps go to the Keepers library while it's on, else to Photos. Removing goes wherever the
/// keep went: library keys are `Shot.key`s, Photos ids are local identifiers.
struct AppKeepDestination: KeepDestination {
    let photos = PhotosKeepDestination()

    var name: String { AppLibrary.isEnabled ? "Keepers library" : photos.name }

    func keep(_ frame: KeptFrame) async throws -> String {
        guard AppLibrary.isEnabled, let library = await AppLibrary.shared.library else {
            return try await photos.keep(frame)
        }
        return try await LibraryKeeping.keep(frame, into: library)
    }

    func remove(id: String) async -> Bool {
        if let library = await AppLibrary.shared.library, await library.item(id) != nil {
            do {
                try await library.deleteKeeper(id)
                await AppLibrary.shared.changed()
                return true
            } catch {
                return false
            }
        }
        return await photos.remove(id: id)
    }

    func isAccessDenied(_ error: Error) -> Bool { photos.isAccessDenied(error) }
}

/// Putting a kept frame into the library.
enum LibraryKeeping {
    /// The long side of library previews (the plan's ~1920 px).
    static let previewPixels = 1920

    /// Keeps the frame's RAW as the original, with one unedited variant, and its JPEG
    /// (downscaled to a HEIC) as the main variant's preview, so the Library shows it at once.
    static func keep(_ frame: KeptFrame, into library: KeepersLibrary) async throws -> String {
        let kind: Original.Kind
        switch frame.format {
        case .raf: kind = .raf
        case .dng: kind = .dng
        case .merged: kind = .merged
        }
        let request = KeepRequest(key: frame.key, name: frame.name, captureDate: frame.date, moment: frame.moment,
                                  original: frame.raw, kind: kind, keptRAF: frame.keptRAF,
                                  settings: EditSettings(), variantName: "Original")
        let item = try await library.keep(request)
        if let preview = await Background.decode({ () -> Data? in previewHEIC(from: frame.jpeg) }) {
            try? await library.storePreview(preview, for: VariantRef(key: item.key, id: item.mainVariant))
        }
        await AppLibrary.shared.changed()
        return item.key
    }

    /// A ~1920 px HEIC of an image file (JPEG falls back if HEIC can't be written).
    nonisolated static func previewHEIC(from url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: previewPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        for type in [UTType.heic, .jpeg] {
            guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            if CGImageDestinationFinalize(dest) { return data as Data }
            data.length = 0
        }
        return nil
    }
}

/// Export from the Keepers library at one fixed preset for now (full size, JPEG, location
/// kept), to Photos or the share sheet; the export sheet with sizes and formats comes later
/// (docs/KEEPERS-LIBRARY-PLAN.md, "Export"). Each export is recorded on the variant (✓, or ●
/// once it changes).
@MainActor
enum LibraryExporting {
    enum ExportError: LocalizedError {
        case notInLibrary, originalMissing
        var errorDescription: String? {
            switch self {
            case .notInLibrary: return "It isn't in the Keepers library any more."
            case .originalMissing: return "Its original isn't on this iPhone."
            }
        }
    }

    /// A full-size JPEG of the keeper's main variant, named after the keeper, in a temporary
    /// folder (the caller removes it). Takes a few seconds.
    static func render(_ key: String) async throws -> (jpeg: URL, original: URL, item: KeeperItem, variant: Variant) {
        guard let library = AppLibrary.shared.library, let item = await library.item(key),
              let variant = await library.mainVariant(of: key) else { throw ExportError.notInLibrary }
        guard let original = await library.originalURL(of: key),
              FileManager.default.fileExists(atPath: original.path) else { throw ExportError.originalMissing }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let jpeg = folder.appendingPathComponent("\(item.name).jpg")
        let settings = variant.isUnedited ? nil : variant.settings
        try await Background.raw { () -> Result<Void, Error> in
            Result { try RecipeRender.writeJPEG(original: original, settings: settings, to: jpeg) }
        }.get()
        return (jpeg, original, item, variant)
    }

    /// Saves the edit to Photos as RAW+JPEG, the JPEG (with the edit) as what Photos shows.
    static func toPhotos(_ key: String) async throws {
        let r = try await render(key)
        defer { try? FileManager.default.removeItem(at: r.jpeg.deletingLastPathComponent()) }
        // Photos names the RAW after the file: link it under the keeper's name.
        let raw = r.jpeg.deletingLastPathComponent().appendingPathComponent(r.item.original.fileName)
        try FileManager.default.linkOrCopy(r.original, to: raw)
        let assetID = try await PhotoSaver.savePair(jpeg: r.jpeg, raw: raw, creationDate: r.item.captureDate,
                                                    rawIsEditingBase: false)
        try await record(key, variant: r.variant.id, destination: .photos(localIdentifier: assetID))
    }

    static func record(_ key: String, variant: UUID, destination: Destination) async throws {
        guard let library = AppLibrary.shared.library else { return }
        try await library.recordExport(of: key, variant: variant, destination: destination, preset: .standard)
        AppLibrary.shared.changed()
    }
}

/// The share sheet for an exported file; records the export when it's actually shared.
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    let completed: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, done, _, _ in completed(done) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
