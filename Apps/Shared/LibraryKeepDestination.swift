import LightsmithKit
import Foundation

/// Where culling's keeps go, on both apps: the Lightsmith Library. While it isn't open (still
/// opening, or it can't be reached) nothing is kept: the keep queue waits, and its line says so
/// with Try Again. Removing goes there too.
struct LibraryKeepDestination: KeepDestination {
    struct NoLibrary: LocalizedError {
        var errorDescription: String? { "The Lightsmith Library isn't open." }
    }

    var name: String { "Lightsmith Library" }

    func keep(_ frame: KeptFrame) async throws -> String {
        guard let library = await LibrarySession.shared.library else { throw NoLibrary() }
        let key = try await LibraryKeeping.keep(frame, into: library)
        await LibrarySession.shared.changed(originals: true)
        return key
    }

    func remove(key: String) async -> Bool {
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

    /// Nothing can be kept until the library opens: the queue stops and offers Try Again.
    func isUnavailable(_ error: Error) -> Bool { error is NoLibrary }
}
