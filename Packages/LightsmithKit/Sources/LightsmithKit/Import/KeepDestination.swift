import Foundation

/// One frame ready to keep: its RAW (RAF or DNG) and a full-size JPEG, with what the library
/// needs to file it.
public struct KeptFrame: Sendable {
    /// `Shot.key`: camera, name and size; the camera part is as each device named it, so devices match on `Shot.fileIdentity` (`CullingModel.keptElsewhereKey`).
    public var key: String
    /// The shot's name (DSCF1234), which the library names the files after.
    public var name: String
    public var date: Date?
    /// The key of the moment's first frame, as `LibraryPhotoRecord.moment`.
    public var moment: String?
    public var jpeg: URL
    public var raw: URL
    public var format: SaveFormat
    /// With DNG saves and "Also keep RAW files", the original RAW.
    public var keptRAF: URL?
    /// What culling measured of it, for the library's index.
    public var seed: AnalysisSeed?

    public init(key: String, name: String, date: Date?, moment: String?, jpeg: URL, raw: URL,
                format: SaveFormat, keptRAF: URL? = nil, seed: AnalysisSeed? = nil) {
        self.seed = seed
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

/// Where a kept frame goes once its files are ready: the Lightsmith Library, supplied by the app
/// (`LibraryKeepDestination` on both).
public protocol KeepDestination: Sendable {
    /// For the log and messages: "Lightsmith Library".
    var name: String { get }
    /// Keeps the frame and returns its id there (its key in the Lightsmith Library), as stored in
    /// `saved`.
    func keep(_ frame: KeptFrame) async throws -> String
    /// Removes a kept photo (deselecting it), by its key in the library. False if it failed,
    /// and it stays kept.
    func remove(key: String) async -> Bool
    /// Whether `error` means nothing can be kept for now (the library isn't open). The queue
    /// then waits instead of failing every pick.
    func isUnavailable(_ error: Error) -> Bool
}
