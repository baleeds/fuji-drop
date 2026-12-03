import FujiDropKit
import Foundation

/// Keeps from the Mac's culling go to the Keepers library (there's no Photos fallback on the
/// Mac: Import is offered once the library is set up). Removing goes there too.
struct MacKeepDestination: KeepDestination {
    struct NoLibrary: LocalizedError {
        var errorDescription: String? { "Set up the Keepers Library first (Keepers › Settings)." }
    }

    var name: String { "Keepers Library" }

    func keep(_ frame: KeptFrame) async throws -> String {
        guard let library = await LibrarySession.shared.library else { throw NoLibrary() }
        let key = try await LibraryKeeping.keep(frame, into: library)
        await LibrarySession.shared.changed(originals: true)
        return key
    }

    func remove(id: String, key: String) async -> Bool {
        guard let library = await LibrarySession.shared.library else { return false }
        guard await library.item(key) != nil else { return true }
        do {
            try await library.deleteKeeper(key)
            await LibrarySession.shared.changed(originals: true)
            return true
        } catch {
            return false
        }
    }

    func isAccessDenied(_ error: Error) -> Bool { error is NoLibrary }
}

extension CullingModel {
    /// The Mac's culling: keeps into the library, picks in UserDefaults, the Mac's limits (the
    /// open day copied ahead, bigger thumbnails, more Vision at once), and compare's full-size
    /// renders reused when keeping.
    static let mac: CullingModel = {
        // About fifteen 16 MP renders: both sides of a compare and the frames around them.
        FullResolutionCache.shared.costLimit = 1_000_000_000
        return CullingModel(destination: MacKeepDestination(), store: UserDefaultsCullingStore(),
                            configuration: .mac,
                            cachedFullResolution: { FullResolutionCache.shared.cached(raw: $0) })
    }()
}
