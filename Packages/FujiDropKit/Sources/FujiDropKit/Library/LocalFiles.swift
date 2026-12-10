import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Photos stored on the phone itself (Files app: On My iPhone, iCloud Drive, an SD card reader
/// or USB drive), as opposed to on the camera. Finds image files, reads capture dates, and
/// produces the same ~1920 px JPEG previews the camera path caches.
public enum LocalFiles {
    /// One image file found on the phone.
    public struct File: Sendable, Hashable {
        public var url: URL
        /// Path relative to the picked folder (for picked files: parent folder + name),
        /// e.g. "DCIM/100_FUJI/DSCF3650.RAF". Distinguishes reused file numbers across folders.
        public var relativePath: String
        public var size: Int64
        /// Stored in iCloud Drive (or another file provider) and possibly not on the phone yet.
        /// Reads go through a file coordinator, which downloads the file first.
        public var isUbiquitous: Bool
        /// The file's bytes are on the phone now (false for iCloud files not downloaded yet).
        public var isDownloaded: Bool

        public init(url: URL, relativePath: String, size: Int64,
                    isUbiquitous: Bool = false, isDownloaded: Bool = true) {
            self.url = url
            self.relativePath = relativePath
            self.size = size
            self.isUbiquitous = isUbiquitous
            self.isDownloaded = isDownloaded
        }

        public var isRAW: Bool { LocalFiles.rawExtensions.contains(url.pathExtension.uppercased()) }
        /// A RAW whose embedded preview the app reads itself (`RAWHeader`): a RAF or a NEF.
        public var hasReadablePreview: Bool { ShotPairing.rawExtensions.contains(url.pathExtension.uppercased()) }
    }

    static let rawExtensions: Set<String> = ["RAF", "DNG", "ARW", "CR2", "CR3", "NEF", "ORF", "RW2"]

    /// Extensions treated as photos. RAF and NEF previews are read directly; the rest go
    /// through ImageIO.
    static let imageExtensions: Set<String> = rawExtensions.union(
        ["JPG", "JPEG", "HEIC", "HEIF", "PNG", "TIF", "TIFF"])

    public static func isImage(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.uppercased())
    }

    /// The file to import for one shot: a RAW (RAF or NEF first, then other RAW formats), else the
    /// JPEG, else whatever image is there.
    public static func preferred(_ pair: ShotPair<File>) -> File? {
        pair.raw ?? pair.others.first(where: \.isRAW) ?? pair.jpeg ?? pair.others.first
    }

    // MARK: Finding files

    /// Set from any thread to stop a scan early.
    public final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        public init() {}

        public var isStopped: Bool { lock.withLock { stopped } }
        public func stop() { lock.withLock { stopped = true } }
    }

    private static let scanKeys: [URLResourceKey] = [
        .isRegularFileKey, .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
    ]

    /// Image files in `folder` and all its subfolders. Hidden files and packages are skipped,
    /// except iCloud placeholders (".DSCF0001.RAF.icloud"), which stand for files not yet
    /// downloaded and are listed under their real name.
    public static func scan(folder: URL, stop: StopFlag? = nil) -> [File] {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: scanKeys,
            options: [.skipsPackageDescendants]) else { return [] }
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var files: [File] = []
        for case let url as URL in enumerator {
            if stop?.isStopped == true { break }
            let name = url.lastPathComponent
            if name.hasPrefix(".") {
                if let real = realURL(ofPlaceholder: url), isImage(real) {
                    // Path from the placeholder, which exists, with the real name swapped in.
                    let folder = (relativePath(of: url, base: base) as NSString).deletingLastPathComponent
                    let path = (folder as NSString).appendingPathComponent(real.lastPathComponent)
                    files.append(File(url: real, relativePath: path,
                                      size: placeholderSize(url), isUbiquitous: true, isDownloaded: false))
                }
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard isImage(url), let file = file(at: url, relativePath: relativePath(of: url, base: base))
            else { continue }
            files.append(file)
        }
        return files
    }

    /// Individually picked files (non-images ignored). Each is labelled with its parent folder,
    /// and same-named folders in different places get a "~2", "~3"… suffix, so picking
    /// 100_FUJI/DSCF0001.RAF from two cards keeps both.
    public static func files(_ urls: [URL]) -> [File] {
        var labels: [String: String] = [:]   // parent directory path → label
        var used: Set<String> = []
        return urls.filter(isImage).compactMap { url in
            let dir = url.deletingLastPathComponent()
            let label: String
            if let known = labels[dir.path] {
                label = known
            } else {
                let name = dir.lastPathComponent.isEmpty ? "Files" : dir.lastPathComponent
                var candidate = name
                var n = 2
                while used.contains(candidate.uppercased()) { candidate = "\(name)~\(n)"; n += 1 }
                used.insert(candidate.uppercased())
                labels[dir.path] = candidate
                label = candidate
            }
            return file(at: url, relativePath: "\(label)/\(url.lastPathComponent)")
        }
    }

    private static func file(at url: URL, relativePath: String) -> File? {
        guard let v = try? url.resourceValues(forKeys: Set(scanKeys)), v.isRegularFile != false else { return nil }
        let ubiquitous = v.isUbiquitousItem == true
        let status = v.ubiquitousItemDownloadingStatus
        return File(url: url, relativePath: relativePath, size: Int64(v.fileSize ?? 0),
                    isUbiquitous: ubiquitous,
                    isDownloaded: !ubiquitous || status == nil || status == .current || status == .downloaded)
    }

    /// `url`'s path below `base` (path components), or its parent folder + name if it isn't
    /// below `base` (e.g. the enumerator returned a differently spelled path).
    static func relativePath(of url: URL, base: [String]) -> String {
        let parts = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        if parts.count > base.count, Array(parts.prefix(base.count)) == base {
            return parts.dropFirst(base.count).joined(separator: "/")
        }
        return parts.suffix(2).joined(separator: "/")
    }

    /// ".DSCF0001.RAF.icloud" → "DSCF0001.RAF" in the same folder.
    static func realURL(ofPlaceholder url: URL) -> URL? {
        let name = url.lastPathComponent
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return nil }
        let real = String(name.dropFirst().dropLast(".icloud".count))
        guard !real.isEmpty else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent(real)
    }

    /// The real file's size, which the placeholder (a property list) records.
    private static func placeholderSize(_ url: URL) -> Int64 {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return 0 }
        return (plist["NSURLFileSizeKey"] as? NSNumber)?.int64Value ?? 0
    }

    /// Runs `body` on the file's bytes. iCloud files go through a file coordinator, which
    /// downloads them first (blocking until done).
    static func reading<T>(_ file: File, _ body: (URL) throws -> T) throws -> T {
        guard file.isUbiquitous else { return try body(file.url) }
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: file.url, options: [], error: &coordinationError) { url in
            result = Result { try body(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw LocalFileError.unreadable(file.url) }
        return try result.get()
    }

    /// Copies the file into `folder` (created if needed) under a fresh name, downloading an
    /// iCloud file first, and returns the copy. Blocking; call off the main thread.
    public static func copy(_ file: File, into folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("\(UUID().uuidString).\(file.url.pathExtension)")
        try reading(file) { try FileManager.default.copyItem(at: $0, to: target) }
        return target
    }

    // MARK: Dates

    /// When the photo was taken: EXIF DateTimeOriginal (in the phone's time zone, like the
    /// camera's clock), else TIFF DateTime, else the file's modification date (kept when files
    /// are copied, unlike the creation date). iCloud files not on the phone yet aren't
    /// downloaded just for this; they use the modification date.
    public static func captureDate(of file: File) -> Date? {
        if file.isDownloaded, let date = try? reading(file, exifDate) { return date }
        let placeholder = file.url.deletingLastPathComponent()
            .appendingPathComponent(".\(file.url.lastPathComponent).icloud")
        return modificationDate(file.url) ?? modificationDate(placeholder)
    }

    private static func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private static func exifDate(_ url: URL) throws -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let text = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (exif?[kCGImagePropertyExifDateTimeDigitized] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
        return text.flatMap(parseExifDate)
    }

    /// Capture dates for many files, read in parallel (blocking; call off the main thread).
    public static func captureDates(of files: [File]) -> [Date?] {
        var dates = [Date?](repeating: nil, count: files.count)
        dates.withUnsafeMutableBufferPointer { out in
            let out = out
            DispatchQueue.concurrentPerform(iterations: files.count) { out[$0] = captureDate(of: files[$0]) }
        }
        return dates
    }

    /// "2026:11:26 14:03:12" in the current time zone. `date(from:)` is thread-safe.
    private static let exifFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    public static func parseExifDate(_ text: String) -> Date? {
        exifFormatter.date(from: String(text.prefix(19)))
    }

    // MARK: Previews

    public enum LocalFileError: LocalizedError {
        case noPreview(URL)
        case shortRead(URL)
        case undecodable(URL)
        case unreadable(URL)

        public var errorDescription: String? {
            switch self {
            case .noPreview(let u): return "Found no preview in \(u.lastPathComponent)"
            case .shortRead(let u): return "\(u.lastPathComponent) ended early"
            case .undecodable(let u): return "Could not read an image from \(u.lastPathComponent)"
            case .unreadable(let u): return "Could not open \(u.lastPathComponent)"
            }
        }
    }

    /// A JPEG preview for the file: the RAW's embedded preview for a RAF or NEF (a few small
    /// reads, like the camera path), or for other formats a ~1920 px JPEG rendered with
    /// ImageIO. iCloud files are downloaded first.
    public static func previewJPEG(of file: File, maxPixelSize: Int = 1920) throws -> Data {
        try reading(file) { url in
            if file.hasReadablePreview { return try embeddedPreview(of: url) }
            guard let image = ImageLoading.thumbnail(at: url, maxPixelSize: maxPixelSize),
                  let data = jpegData(image) else { throw LocalFileError.undecodable(url) }
            return data
        }
    }

    /// The JPEG embedded in a RAF or NEF, as the camera path stores it (`RAWHeader.preview`).
    public static func embeddedPreview(of url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        func read(_ offset: Int, _ length: Int) throws -> Data {
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: length) ?? Data()
        }
        let header: RAWHeader
        do { header = try RAWHeader.read(head: try read(0, RAWHeader.readLength), read) }
        catch is RAWHeader.ReadError { throw LocalFileError.noPreview(url) }
        catch is TIFFRAWHeader.ReadError { throw LocalFileError.noPreview(url) }
        let jpeg = try read(header.jpegOffset, header.jpegLength)
        guard jpeg.count == header.jpegLength else { throw LocalFileError.shortRead(url) }
        return header.preview(from: jpeg)
    }

    static func jpegData(_ image: CGImage, quality: Double = 0.85) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
