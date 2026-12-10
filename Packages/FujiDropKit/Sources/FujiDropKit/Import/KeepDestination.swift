import Foundation

/// One frame ready to keep: its RAW (RAF or DNG) and a full-size JPEG, with what the library
/// needs to file it.
public struct KeptFrame: Sendable {
    /// `Shot.key`: camera, name and size; the camera part is as each device named it, so devices match on `Shot.fileIdentity` (`CullingModel.keptElsewhereKey`).
    public var key: String
    /// The shot's name (DSCF1234), which the library names the files after.
    public var name: String
    public var date: Date?
    /// The key of the moment's first frame, as `KeeperRecord.moment`.
    public var moment: String?
    public var jpeg: URL
    public var raw: URL
    public var format: SaveFormat
    /// With DNG saves and "Also keep RAW files", the original RAW.
    public var keptRAF: URL?

    public init(key: String, name: String, date: Date?, moment: String?, jpeg: URL, raw: URL,
                format: SaveFormat, keptRAF: URL? = nil) {
        self.key = key
        self.name = name
        self.date = date
        self.moment = moment
        self.jpeg = jpeg
        self.raw = raw
        self.format = format
        self.keptRAF = keptRAF
    }
}

/// Where a kept frame goes once its files are ready. On the iPhone that's Photos
/// (`PhotoSaver.savePair`, a JPEG and its RAW as one photo) or the Keepers library, supplied by
/// the app, without the culling flow changing.
public protocol KeepDestination: Sendable {
    /// For the log and messages: "Photos".
    var name: String { get }
    /// Keeps the frame and returns its id there (a Photos asset id, or the key in the
    /// Keepers library), as stored in `saved`.
    func keep(_ frame: KeptFrame) async throws -> String
    /// Removes a kept photo (deselecting it): `id` as `keep` returned it, `key` the frame's
    /// `Shot.key`. Photos asks the owner first; false if they said no or it failed, and it
    /// stays kept.
    func remove(id: String, key: String) async -> Bool
    /// Whether `error` means nothing can be kept until the owner allows it (Photos access
    /// denied). The queue then waits instead of failing every pick.
    func isAccessDenied(_ error: Error) -> Bool
}
