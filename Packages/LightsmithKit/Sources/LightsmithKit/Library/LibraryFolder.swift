import Foundation

/// The library folder the owner picked: the truth that every device's catalog caches
/// (docs/LIBRARY-FORMAT-PLAN.md, "The shape"). Knows the layout, finds conflict copies by
/// name, and lists what's there; all file access goes through its `LibraryFileSystem`.
///
/// ```
/// <root>/2026/2026-12-03/DSCF1234.RAF          original, never rewritten
/// <root>/2026/2026-12-03/DSCF1234.keepers/item.json
///                                         variant-<uuid>.json
///                                         preview.heic, preview-small.heic
///                                         measured-<hash>.json, measured-<hash>.png
///                                             (the auto masks, `PhotoMeasurements`)
/// <root>/Presets/preset-<uuid>.json            the library's presets (`SharedRecord`)
/// ```
public struct LibraryFolder: Sendable {
    public let root: URL
    public let fileSystem: LibraryFileSystem

    public init(root: URL, fileSystem: LibraryFileSystem = CoordinatedFileSystem()) {
        self.root = root
        self.fileSystem = fileSystem
    }

    public func url(_ relativePath: String) -> URL {
        relativePath.isEmpty ? root : root.appendingPathComponent(relativePath)
    }

    // MARK: Bookmark

    /// A bookmark to keep the picked folder across launches. Security-scoped on the Mac; on
    /// iPhone a folder from the document picker carries its scope in a plain bookmark.
    public static func bookmark(for folder: URL) throws -> Data {
        #if os(macOS)
        return try folder.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    /// The folder a bookmark points to. Stale means it still resolved but should be saved
    /// again (`bookmark(for:)`), as Apple asks. Call `startAccessing()` before using it.
    public static func resolve(bookmark: Data, fileSystem: LibraryFileSystem = CoordinatedFileSystem())
        throws -> (folder: LibraryFolder, isStale: Bool) {
        var stale = false
        #if os(macOS)
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
        #else
        let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        #endif
        return (LibraryFolder(root: url, fileSystem: fileSystem), stale)
    }

    /// Opens the folder's security scope; balance with `stopAccessing()`.
    public func startAccessing() -> Bool { root.startAccessingSecurityScopedResource() }
    public func stopAccessing() { root.stopAccessingSecurityScopedResource() }

    // MARK: Layout

    public static let folderExtension = "keepers"
    public static let itemFileName = "item.json"
    public static let previewFileName = "preview.heic"
    /// The shared preview's small copy (`PreviewTiers.smallPixels`).
    public static let smallPreviewFileName = "preview-small.heic"
    /// The library-wide records' folder (`SharedRecord.fileName` inside).
    public static let presetsFolderName = "Presets"

    public static func variantFileName(_ id: UUID) -> String { "variant-\(id.uuidString).json" }
    /// A variant's own preview, and the recipe it was made from beside it.
    static func variantPreviewName(_ id: UUID) -> String { "preview-\(id.uuidString).heic" }
    static func variantPreviewVersionName(_ id: UUID) -> String { "preview-\(id.uuidString).version" }

    /// A measurement file of the photo (`PhotoMeasurements`' record, or a mask).
    static func measurementFileName(_ name: String) -> String { "measured-\(name)" }
    static func isMeasurementFile(_ name: String) -> Bool { name.hasPrefix("measured-") }
    /// The variant a `preview-<id>.version` file is for.
    static func variantPreviewID(versionFile name: String) -> UUID? { uuid(in: name, between: "preview-", and: ".version") }

    /// The variant ID in a file name like "variant-<id>.json".
    static func uuid(in name: String, between prefix: String, and suffix: String) -> UUID? {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
        return UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count)))
    }

    /// A variant record's name, or a conflict copy of one.
    static func isVariantFile(_ name: String) -> Bool {
        let base = originalName(ofCopy: name) ?? name
        return base.hasPrefix("variant-") && base.hasSuffix(".json")
    }

    /// The item record, or a conflict copy of it.
    static func isItemFile(_ name: String) -> Bool { (originalName(ofCopy: name) ?? name) == itemFileName }

    /// "2026/2026-12-03": a photo's year and day folders, from its capture date in the
    /// device's time zone, as the Library groups days. (Two devices in different time zones
    /// can file the same frame under two days; reconcile merges them by key.)
    public static func dayFolder(for date: Date, calendar: Calendar = .current) -> String {
        let day = day(for: date, calendar: calendar)
        return "\(day.prefix(4))/\(day)"
    }

    /// "2026-12-03": `date`'s day in `calendar` (a day folder's name; Shuffle's days).
    static func day(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    static func isYearFolder(_ name: String) -> Bool { name.count == 4 && name.allSatisfy(\.isNumber) }

    static func isDayFolder(_ name: String) -> Bool {
        let parts = name.split(separator: "-")
        return parts.count == 3 && parts[0].count == 4 && parts[1].count == 2 && parts[2].count == 2
            && parts.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    // MARK: Conflict copies

    // What providers call a second copy: "name (1).ext" (Google Drive), "name (MacBook's
    // conflicted copy 2026-12-03).ext" (Dropbox), "name (conflicted copy …).ext", and
    // "name 2.ext" (iCloud Drive in Finder).
    private static let copySuffix = try! NSRegularExpression(
        pattern: #"^(.+?)(?: \((?:\d+|[^()]*conflicted copy[^()]*)\)| \d{1,2})$"#, options: [.caseInsensitive])

    /// "variant-X (1).json" → "variant-X.json"; nil for a name that isn't a copy.
    public static func originalName(ofCopy name: String) -> String? {
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        let range = NSRange(stem.startIndex..., in: stem)
        guard let match = copySuffix.firstMatch(in: stem, range: range),
              let base = Range(match.range(at: 1), in: stem) else { return nil }
        return ext.isEmpty ? String(stem[base]) : "\(stem[base]).\(ext)"
    }

    // MARK: Listing

    /// One day folder: its files (originals and their copies) and each `.keepers` folder's.
    struct Day {
        var path: String
        var files: [String: LibraryFileEntry]
        var libraryPhotos: [String: [LibraryFileEntry]]
    }

    /// Every day folder. Throws `folderUnavailable` when the root itself isn't there, so a
    /// signed-out provider never reads as an empty library.
    func scan() throws -> [Day] {
        let fs = fileSystem
        guard fs.exists(root) else { throw LibraryError.folderUnavailable }
        var days: [Day] = []
        for year in try fs.list(root) where year.isDirectory && Self.isYearFolder(year.name) {
            for day in try fs.list(url(year.name)) where day.isDirectory && Self.isDayFolder(day.name) {
                let path = "\(year.name)/\(day.name)"
                var files: [String: LibraryFileEntry] = [:]
                var libraryPhotos: [String: [LibraryFileEntry]] = [:]
                for entry in try fs.list(url(path)) {
                    if entry.isDirectory {
                        if (entry.name as NSString).pathExtension == Self.folderExtension {
                            libraryPhotos[entry.name] = try fs.list(url("\(path)/\(entry.name)")).filter { !$0.isDirectory }
                        }
                    } else {
                        files[entry.name] = entry
                    }
                }
                days.append(Day(path: path, files: files, libraryPhotos: libraryPhotos))
            }
        }
        return days
    }
}

/// New originals on this device until the folder's provider has them (plan: "Staging").
/// `Application Support/Library/Staging/<digest of key>/<file>`, excluded from backup: the
/// copy is only there to cover the upload.
struct LibraryStaging {
    let directory: URL

    struct Staged {
        var key: String
        var files: [URL]
        var date: Date
        /// The photo's item as it was kept (`remember`), so the store can be asked about the
        /// files even when the catalog has lost the photo.
        var itemData: Data?
    }

    init(directory: URL) {
        self.directory = directory
    }

    private func folder(for key: String) -> URL { directory.appendingPathComponent(LibraryCoding.digest(key)) }

    func url(key: String, fileName: String) -> URL { folder(for: key).appendingPathComponent(fileName) }

    /// Copies `source` into staging as `fileName`.
    @discardableResult
    func stage(_ source: URL, key: String, as fileName: String) throws -> URL {
        let fm = FileManager.default
        var dir = folder(for: key)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(key.utf8).write(to: dir.appendingPathComponent(".key"))
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        let target = dir.appendingPathComponent(fileName)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.copyItem(at: source, to: target)
        return target
    }

    /// Keeps the item beside the staged files (`.item`).
    func remember(_ itemData: Data, key: String) {
        let dir = folder(for: key)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try? itemData.write(to: dir.appendingPathComponent(".item"), options: .atomic)
    }

    func has(key: String, fileName: String) -> Bool {
        FileManager.default.fileExists(atPath: url(key: key, fileName: fileName).path)
    }

    func remove(key: String, fileName: String) {
        let fm = FileManager.default
        try? fm.removeItem(at: url(key: key, fileName: fileName))
        let dir = folder(for: key)
        let left = (try? fm.contentsOfDirectory(atPath: dir.path))?.filter { !$0.hasPrefix(".") } ?? []
        if left.isEmpty { try? fm.removeItem(at: dir) }
    }

    func remove(key: String) { try? FileManager.default.removeItem(at: folder(for: key)) }

    /// How many files are staged (without reading each photo's `.key` and `.item`).
    func fileCount() -> Int {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(atPath: directory.path) else { return 0 }
        return dirs.reduce(0) { count, dir in
            let files = (try? fm.contentsOfDirectory(atPath: directory.appendingPathComponent(dir).path)) ?? []
            return count + files.filter { !$0.hasPrefix(".") }.count
        }
    }

    func all() -> [Staged] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return dirs.compactMap { dir in
            let keyFile = dir.appendingPathComponent(".key")
            guard let data = try? Data(contentsOf: keyFile),
                  let key = String(data: data, encoding: .utf8) else { return nil }
            let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") }
            // When it was staged: the key file is written once, with the first file.
            let date = (try? keyFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            return Staged(key: key, files: files, date: date,
                          itemData: try? Data(contentsOf: dir.appendingPathComponent(".item")))
        }
    }
}
