import FujiDropKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// The Keepers library on this iPhone (docs/KEEPERS-LIBRARY-PLAN.md), behind Settings ›
/// Developer › "Keepers library (in progress)". Off, Keepers saves to Photos as always. On,
/// keeps go into the library, in a Local folder: On My iPhone › Keepers › Keepers Library,
/// excluded from the phone's backup (the owner's choice, Dec 2: their iCloud space is tight,
/// and the Google Drive store will hold the originals).
@MainActor
final class AppLibrary: ObservableObject {
    static let shared = AppLibrary()

    static let enabledKey = "library.enabled"
    /// Read from any thread (the keep destination checks it per keep).
    nonisolated static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// Open while the library is on.
    @Published private(set) var library: KeepersLibrary?
    /// Why it couldn't open, for Settings.
    @Published private(set) var openError: String?
    /// Bumped whenever the library changes here (a keep, a delete, a reconcile), for views.
    @Published private(set) var revision = 0

    /// On My iPhone › Keepers › Keepers Library (Documents is shown in the Files app).
    nonisolated static var folderURL: URL {
        URL.documentsDirectory.appendingPathComponent("Keepers Library", isDirectory: true)
    }

    /// The catalog, outbox, staging and previews: Application Support/Library.
    nonisolated static var catalogURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Library", isDirectory: true)
    }

    private init() {
        if Self.isEnabled { open() }
    }

    var isEnabled: Bool { library != nil }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on {
            open()
        } else {
            if let library { Task { try? await library.save() } }
            library = nil
            openError = nil
        }
        revision += 1
    }

    private func open() {
        guard library == nil else { return }
        do {
            let fm = FileManager.default
            var folder = Self.folderURL
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // Excluded with everything inside it: the originals aren't in the phone's backup.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            let device = try DeviceID.local(in: Self.catalogURL, name: UIDevice.current.name)
            let library = try KeepersLibrary(folder: LibraryFolder(root: folder), catalogDirectory: Self.catalogURL,
                                             device: device)
            self.library = library
            openError = nil
            Task {
                do { try await library.reconcile() } catch { openError = error.localizedDescription }
                revision += 1
            }
        } catch {
            openError = error.localizedDescription
        }
    }

    func changed() { revision += 1 }

    /// Saves the catalog (going to the background).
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
