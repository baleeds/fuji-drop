import AppKit
import FujiDropKit
import Foundation

extension LibrarySession {
    static let shared = LibrarySession(host: MacLibraryHost.shared)
}

extension LibrarySession.StoreKind {
    var title: String { self == .local ? "A folder on this Mac" : "Google Drive" }
}

/// The Mac's side of the library session. Uploads run whenever Keepers is open (there's no
/// background hand-over as on the iPhone), and the local store is a folder the owner picks,
/// remembered as a security-scoped bookmark.
@MainActor
final class MacLibraryHost: LibrarySessionHost {
    static let shared = MacLibraryHost()
    static let folderBookmarkKey = "library.mac.folderBookmark"

    /// The folder in use, while its access is open.
    private var openFolder: URL?

    var isActive: Bool { true }
    var isInBackground: Bool { false }
    var deviceName: String { Host.current().localizedName ?? "Mac" }

    /// The picked folder's path, for showing.
    var folderPath: String? { resolveFolder()?.path }

    func localFolder() throws -> URL? {
        if let openFolder { return openFolder }
        guard let url = resolveFolder() else { return nil }
        guard url.startAccessingSecurityScopedResource() else { return nil }
        openFolder = url
        return url
    }

    /// Remembers `url` as the library folder (from the open panel).
    func setFolder(_ url: URL) throws {
        let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: Self.folderBookmarkKey)
        openFolder?.stopAccessingSecurityScopedResource()
        openFolder = nil
    }

    private func resolveFolder() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: Self.folderBookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.folderBookmarkKey)
        }
        return url
    }

    /// Asks for the library's folder: an existing Keepers Library, or an empty folder for a new one.
    func pickFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use This Folder"
        panel.message = "Choose a Keepers Library folder, or an empty folder for a new library."
        return panel.runModal() == .OK ? panel.url : nil
    }
}
