import Foundation

/// One entry in a folder listing.
public struct LibraryFileEntry: Sendable, Hashable {
    /// The real name. An iCloud placeholder (".DSCF1234.RAF.icloud") is listed under the name
    /// of the file it stands for, with `isPlaceholder` set.
    public var name: String
    public var isDirectory: Bool
    public var size: Int64
    public var modified: Date?
    /// Not on this device yet: reading it downloads it first.
    public var isPlaceholder: Bool

    public init(name: String, isDirectory: Bool, size: Int64, modified: Date?, isPlaceholder: Bool = false) {
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.isPlaceholder = isPlaceholder
    }
}

/// What the provider says about one file.
public struct LibraryFileState: Sendable, Equatable {
    public var exists: Bool
    public var size: Int64
    public var modified: Date?
    /// Kept by a sync provider (iCloud Drive, or a File Provider such as Google Drive).
    public var isUbiquitous: Bool
    /// The bytes are on this device. Always true for a plain local file.
    public var isDownloaded: Bool
    /// The provider has the bytes. Always true for a plain local file; a provider that
    /// doesn't say stays false, and staging falls back to its age (`LibraryFolder`).
    public var isUploaded: Bool

    public init(exists: Bool, size: Int64 = 0, modified: Date? = nil, isUbiquitous: Bool = false,
                isDownloaded: Bool = true, isUploaded: Bool = true) {
        self.exists = exists
        self.size = size
        self.modified = modified
        self.isUbiquitous = isUbiquitous
        self.isDownloaded = isDownloaded
        self.isUploaded = isUploaded
    }

    public static let absent = LibraryFileState(exists: false, isDownloaded: false, isUploaded: false)
}

/// Everything the library does to its folder, behind one small protocol: the app uses
/// `CoordinatedFileSystem`; tests wrap it to fake a provider's states, failures and conflict
/// versions, and point two libraries at one folder to play two devices.
public protocol LibraryFileSystem: Sendable {
    /// The folder's entries, hidden files skipped (placeholders listed by their real name).
    /// A folder that doesn't exist lists as empty; one that can't be read throws.
    func list(_ directory: URL) throws -> [LibraryFileEntry]
    func exists(_ url: URL) -> Bool
    /// The whole file, downloaded first if the provider has it elsewhere.
    func read(_ url: URL) throws -> Data
    /// Replaces the file in one step (temporary file, then rename), making folders on the
    /// way, so another device never reads half a record.
    func write(_ data: Data, to url: URL) throws
    /// Copies a file in (an original), replacing what's there in one step.
    func copy(_ source: URL, to destination: URL) throws
    /// Removes a file or a folder; nothing there is fine.
    func remove(_ url: URL) throws
    func state(of url: URL) -> LibraryFileState
    /// Other versions of the file the provider kept in a conflict (iCloud's `NSFileVersion`),
    /// as their bytes. Empty where the provider makes conflict copies instead.
    func conflictVersions(of url: URL) -> [Data]
    /// Marks those versions resolved and removes them.
    func resolveConflicts(of url: URL)
}

/// The library folder through `NSFileCoordinator`, as Apple asks for files a provider may
/// be changing: a coordinated read waits for a sync in progress and downloads a file that
/// isn't on the device; a coordinated write tells the provider about the change.
public struct CoordinatedFileSystem: LibraryFileSystem {
    public init() {}

    private static let listKeys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]

    public func list(_ directory: URL) throws -> [LibraryFileEntry] {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) else { return [] }
        guard isDirectory.boolValue else { return [] }
        // A listing doesn't need coordination: names and dates are metadata, and a file being
        // written shows its old date until it's replaced.
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Self.listKeys, options: [])
        var entries: [LibraryFileEntry] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            let name = url.lastPathComponent
            let v = try? url.resourceValues(forKeys: Set(Self.listKeys))
            if name.hasPrefix(".") {
                if let real = LocalFiles.realURL(ofPlaceholder: url) {
                    entries.append(LibraryFileEntry(name: real.lastPathComponent, isDirectory: false,
                                                    size: Self.placeholderSize(url),
                                                    modified: v?.contentModificationDate, isPlaceholder: true))
                }
                continue
            }
            entries.append(LibraryFileEntry(name: name, isDirectory: v?.isDirectory == true,
                                            size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate))
        }
        return entries
    }

    public func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) || FileManager.default.fileExists(atPath: Self.placeholder(of: url).path)
    }

    public func read(_ url: URL) throws -> Data {
        try coordinate(reading: url) { try Data(contentsOf: $0) }
    }

    public func write(_ data: Data, to url: URL) throws {
        try coordinate(writing: url, options: .forReplacing) { url in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
    }

    public func copy(_ source: URL, to destination: URL) throws {
        // A coordinated read of the source too: a file in a provider is downloaded first.
        try coordinate(reading: source, writing: destination, options: .forReplacing) { source, url in
            let fm = FileManager.default
            let folder = url.deletingLastPathComponent()
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // Copied beside it under a hidden name (skipped by listings), then swapped in.
            let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).partial")
            try fm.copyItem(at: source, to: temporary)
            do {
                if fm.fileExists(atPath: url.path) {
                    _ = try fm.replaceItemAt(url, withItemAt: temporary)
                } else {
                    try fm.moveItem(at: temporary, to: url)
                }
            } catch {
                try? fm.removeItem(at: temporary)
                throw error
            }
        }
    }

    public func remove(_ url: URL) throws {
        let fm = FileManager.default
        let placeholder = Self.placeholder(of: url)
        guard fm.fileExists(atPath: url.path) || fm.fileExists(atPath: placeholder.path) else { return }
        try coordinate(writing: url, options: .forDeleting) { url in
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            if fm.fileExists(atPath: placeholder.path) { try fm.removeItem(at: placeholder) }
        }
    }

    public func state(of url: URL) -> LibraryFileState {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            // iCloud before the File Provider era: a placeholder stands for the file.
            let placeholder = Self.placeholder(of: url)
            guard fm.fileExists(atPath: placeholder.path) else { return .absent }
            return LibraryFileState(exists: true, size: Self.placeholderSize(placeholder),
                                    isUbiquitous: true, isDownloaded: false, isUploaded: true)
        }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isUbiquitousItemKey,
                                         .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey]
        let v = try? url.resourceValues(forKeys: keys)
        let ubiquitous = v?.isUbiquitousItem == true
        let status = v?.ubiquitousItemDownloadingStatus
        return LibraryFileState(
            exists: true, size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate,
            isUbiquitous: ubiquitous,
            isDownloaded: !ubiquitous || status == nil || status == .current || status == .downloaded,
            isUploaded: !ubiquitous || v?.ubiquitousItemIsUploaded == true)
    }

    public func conflictVersions(of url: URL) -> [Data] {
        (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).compactMap { try? Data(contentsOf: $0.url) }
    }

    public func resolveConflicts(of url: URL) {
        guard let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: url), !versions.isEmpty else { return }
        try? coordinate(writing: url, options: []) { url in
            for version in versions { version.isResolved = true }
            try NSFileVersion.removeOtherVersionsOfItem(at: url)
        }
    }

    // MARK: Coordination

    static func placeholder(of url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// The size an iCloud placeholder records for its file (as `LocalFiles` reads it).
    static func placeholderSize(_ url: URL) -> Int64 {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return 0 }
        return (plist["NSURLFileSizeKey"] as? NSNumber)?.int64Value ?? 0
    }

    private func coordinate<T>(reading url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordinatorError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinatorError) { url in
            result = Result { try body(url) }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private func coordinate(reading source: URL, writing url: URL, options: NSFileCoordinator.WritingOptions,
                            _ body: (URL, URL) throws -> Void) throws {
        var coordinatorError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], writingItemAt: url,
                                                         options: options, error: &coordinatorError) { source, url in
            result = Result { try body(source, url) }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }

    private func coordinate(writing url: URL, options: NSFileCoordinator.WritingOptions,
                            _ body: (URL) throws -> Void) throws {
        var coordinatorError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: options, error: &coordinatorError) { url in
            result = Result { try body(url) }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }
}
