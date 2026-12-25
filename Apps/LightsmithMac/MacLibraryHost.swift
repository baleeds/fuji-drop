import AppKit
import CryptoKit
import LightsmithKit
import Foundation

extension LibrarySession {
    static let shared = LibrarySession(host: MacLibraryHost.shared)
}

extension LibrarySession.StoreKind {
    var title: String { self == .local ? "A folder on this Mac" : "Google Drive" }
}

/// The Mac's side of the library session. Uploads run whenever Lightsmith is open (there's no
/// background hand-over as on the iPhone), and the local store is a folder the owner picks,
/// remembered as a security-scoped bookmark.
@MainActor
final class MacLibraryHost: LibrarySessionHost {
    static let shared = MacLibraryHost()
    static let folderBookmarkKey = "library.mac.folderBookmark"

    /// The folder in use, while its access is open.
    private var openFolder: URL?
    /// The picked folder's path, for showing (worked out when it's picked or first opened, not
    /// on every redraw).
    private(set) var folderPath: String?

    init() {
        folderPath = resolveFolder()?.url.path
    }

    var isActive: Bool { true }
    var isInBackground: Bool { false }
    var deviceName: String { Host.current().localizedName ?? "Mac" }
    /// The Mac keeps a full preview of every photo, so it indexes the whole library.
    var indexesLibrary: Bool { true }

    func localFolder() throws -> URL? {
        if let openFolder { return openFolder }
        guard let (url, stale) = resolveFolder(), url.startAccessingSecurityScopedResource() else { return nil }
        openFolder = url
        folderPath = url.path
        // Refreshed only once access has started: before that, making a new bookmark can fail.
        if stale { saveBookmark(url) }
        return url
    }

    /// One catalog per folder (Application Support/Library/Local-<hash of its path>), so picking
    /// another folder never mixes two libraries' catalogs.
    func localCatalogName(for folder: URL) -> String {
        let digest = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8))
        return "Local-" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Remembers `url` as the library folder (from the open panel).
    func setFolder(_ url: URL) throws {
        let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: Self.folderBookmarkKey)
        openFolder?.stopAccessingSecurityScopedResource()
        openFolder = nil
        folderPath = url.path
    }

    private func saveBookmark(_ url: URL) {
        if let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(data, forKey: Self.folderBookmarkKey)
        }
    }

    /// The saved folder, and whether its bookmark needs making again. Reads only.
    private func resolveFolder() -> (url: URL, stale: Bool)? {
        guard let data = UserDefaults.standard.data(forKey: Self.folderBookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        return (url, stale)
    }

    /// Asks for the library's folder: an existing Lightsmith Library, or an empty folder for a new one.
    func pickFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use This Folder"
        panel.message = "Choose a Lightsmith Library folder, or an empty folder for a new library."
        return panel.runModal() == .OK ? panel.url : nil
    }
}
