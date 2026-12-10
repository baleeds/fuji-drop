import Foundation

/// Full RAW files (RAF, NEF) downloaded for 100 % comparison and for saving picks. On the phone, small:
/// only the most recent few files are kept (about 33 MB each), and it's cleared when a session
/// ends. On the Mac it holds the open day for a week (`Policy`).
///
/// Each file lives in a folder named by its key (name plus size, like `PreviewCache`, so a
/// reused DSCF number on another card is a different entry) under its own camera file name:
/// `RAF/DSCF1234-33512448/DSCF1234.RAF` (the folder keeps its old name; a NEF goes in it too).
/// So anything made from it (a rendered JPEG, the
/// resources saved to Photos) gets the real name without renaming.
public struct RawCache: Sendable {
    public static let defaultKeep = 6

    /// How long downloaded RAFs stay (`ImportConfiguration.rawCache`).
    public enum Policy: Sendable {
        /// The phone: only the `keep` most recently used, cleared at launch and when a session ends.
        case recent(keep: Int)
        /// The Mac: every RAF, across launches, until the session ends on purpose (the card is
        /// ejected) or one goes `maxAge` unused, so a half-culled day picks up where it was.
        case retained(maxAge: TimeInterval)
    }

    public let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RAF", isDirectory: true)
    }

    /// Where downloads land before `adopt` moves them into place.
    public var incoming: URL { directory.appendingPathComponent("Incoming", isDirectory: true) }

    private func folder(name: String, size: Int64) -> URL {
        directory.appendingPathComponent("\(name)-\(size)", isDirectory: true)
    }

    /// The cached file, whatever RAW it is: `adopt` names it with its extension in capitals
    /// (DSC_0089.NEF), so this checks each RAW the app imports (`ShotPairing.rawExtensions`).
    private func file(name: String, size: Int64) -> URL? {
        let dir = folder(name: name, size: size)
        return ShotPairing.rawExtensions.sorted().lazy
            .map { dir.appendingPathComponent(name).appendingPathExtension($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Whether the RAW is here, without marking it as used.
    public func contains(name: String, size: Int64) -> Bool {
        file(name: name, size: size) != nil
    }

    /// Returns the cached RAW, marking it as recently used.
    public func cachedURL(name: String, size: Int64, now: Date = Date()) -> URL? {
        guard let u = file(name: name, size: size) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: now],
                                               ofItemAtPath: folder(name: name, size: size).path)
        return u
    }

    /// Moves a downloaded file into the cache under its key, keeping its extension: Core Image
    /// picks the RAW decoder from it (a NEF named .RAF doesn't decode).
    @discardableResult
    public func adopt(_ downloaded: URL, name: String, size: Int64, now: Date = Date()) throws -> URL {
        let dir = folder(name: name, size: size)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = downloaded.pathExtension.isEmpty ? "RAF" : downloaded.pathExtension.uppercased()
        let u = dir.appendingPathComponent(name).appendingPathExtension(ext)
        try FileManager.default.moveItem(at: downloaded, to: u)
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: dir.path)
        return u
    }

    /// Each cached file's folder and when it was last used, most recent first.
    private func entries() -> [(url: URL, used: Date)] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? [])
            .filter { $0.lastPathComponent != incoming.lastPathComponent }
            .compactMap { url -> (URL, Date)? in
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isDirectory == true else { return nil }
                return (url, v.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.1 > $1.1 }
    }

    /// After a download: the phone keeps only the most recent few; the Mac keeps them all.
    public func trim(_ policy: Policy) {
        if case .recent(let keep) = policy { prune(keep: keep) }
    }

    /// Removes all but the `keep` most recently used files.
    public func prune(keep: Int = RawCache.defaultKeep) {
        for entry in entries().dropFirst(max(0, keep)) {
            try? FileManager.default.removeItem(at: entry.url)
        }
    }

    /// Removes files last used more than `age` ago.
    public func prune(olderThan age: TimeInterval, now: Date = Date()) {
        for entry in entries() where now.timeIntervalSince(entry.used) > age {
            try? FileManager.default.removeItem(at: entry.url)
        }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Empties the cache at once (one rename) and returns the old folder for the caller to
    /// delete at leisure, so downloads starting right after never land in a folder that's
    /// being deleted. Nil if there was nothing to clear.
    public func detach() -> URL? {
        let trash = directory.deletingLastPathComponent()
            .appendingPathComponent("RAF-old-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.moveItem(at: directory, to: trash)) != nil else { return nil }
        return trash
    }
}
