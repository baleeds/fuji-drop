import Foundation

/// Where a kept frame goes once its files are ready: a JPEG and its RAW (RAF or DNG) as one
/// photo. On the iPhone that's Photos (`PhotoSaver.savePair`), supplied by the app; the coming
/// library swaps in its own folder without the culling flow changing.
public protocol KeepDestination: Sendable {
    /// For the log and messages: "Photos".
    var name: String { get }
    /// Keeps the pair and returns its id there (a Photos asset id), as stored in `saved`.
    func keep(jpeg: URL, raw: URL, creationDate: Date?) async throws -> String
    /// Removes a kept photo (deselecting it). Photos asks the owner first; false if they said
    /// no or it failed, and it stays kept.
    func remove(id: String) async -> Bool
    /// Whether `error` means nothing can be kept until the owner allows it (Photos access
    /// denied). The queue then waits instead of failing every pick.
    func isAccessDenied(_ error: Error) -> Bool
}
