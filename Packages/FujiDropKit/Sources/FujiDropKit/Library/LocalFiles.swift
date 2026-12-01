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
        /// Path relative to the picked folder (or just the file name for picked files),
        /// e.g. "DCIM/100_FUJI/DSCF3650.RAF". Distinguishes reused file numbers across folders.
        public var relativePath: String
        public var size: Int64

        public init(url: URL, relativePath: String, size: Int64) {
            self.url = url
            self.relativePath = relativePath
            self.size = size
        }

        public var isRAF: Bool { (url.pathExtension.uppercased()) == "RAF" }
    }

    /// Extensions treated as photos. RAF is read directly; the rest go through ImageIO.
    static let imageExtensions: Set<String> = [
        "RAF", "JPG", "JPEG", "HEIC", "HEIF", "PNG", "TIF", "TIFF",
        "DNG", "ARW", "CR2", "CR3", "NEF", "ORF", "RW2",
    ]

    public static func isImage(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.uppercased())
    }

    /// Image files in `folder` and all its subfolders (hidden files and packages skipped).
    public static func scan(folder: URL) -> [File] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        let base = folder.standardizedFileURL.path
        var files: [File] = []
        for case let url as URL in enumerator where isImage(url) {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true
            else { continue }
            var relative = url.standardizedFileURL.path
            if relative.hasPrefix(base) { relative.removeFirst(base.count) }
            while relative.hasPrefix("/") { relative.removeFirst() }
            files.append(File(url: url, relativePath: relative, size: Int64(values.fileSize ?? 0)))
        }
        return files
    }

    /// Individually picked files (any non-image files are ignored).
    public static func files(_ urls: [URL]) -> [File] {
        urls.filter(isImage).map { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return File(url: url, relativePath: url.lastPathComponent, size: Int64(size))
        }
    }

    // MARK: Dates

    /// When the photo was taken: EXIF DateTimeOriginal (in the phone's time zone, like the
    /// camera's clock), else TIFF DateTime, else the file's creation/modification date.
    public static func captureDate(of url: URL) -> Date? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let text = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
                ?? (exif?[kCGImagePropertyExifDateTimeDigitized] as? String)
                ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
            if let text, let date = parseExifDate(text) { return date }
        }
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate
    }

    /// Capture dates for many files, read in parallel (blocking; call off the main thread).
    public static func captureDates(of urls: [URL]) -> [Date?] {
        var dates = [Date?](repeating: nil, count: urls.count)
        dates.withUnsafeMutableBufferPointer { out in
            let out = out
            DispatchQueue.concurrentPerform(iterations: urls.count) { out[$0] = captureDate(of: urls[$0]) }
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
        case notRAF(URL)
        case shortRead(URL)
        case undecodable(URL)

        public var errorDescription: String? {
            switch self {
            case .notRAF(let u): return "\(u.lastPathComponent) is not a Fujifilm RAF"
            case .shortRead(let u): return "\(u.lastPathComponent) ended early"
            case .undecodable(let u): return "Could not read an image from \(u.lastPathComponent)"
            }
        }
    }

    /// A JPEG preview for the file: the RAF's embedded preview (two small reads, like the
    /// camera path), or for other formats a ~1920 px JPEG rendered with ImageIO.
    public static func previewJPEG(of file: File, maxPixelSize: Int = 1920) throws -> Data {
        if file.isRAF { return try embeddedPreview(ofRAF: file.url) }
        guard let image = ImageLoading.thumbnail(at: file.url, maxPixelSize: maxPixelSize),
              let data = jpegData(image) else { throw LocalFileError.undecodable(file.url) }
        return data
    }

    public static func embeddedPreview(ofRAF url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: RAFHeader.readLength) ?? Data()
        guard let header = RAFHeader(head) else { throw LocalFileError.notRAF(url) }
        try handle.seek(toOffset: UInt64(header.jpegOffset))
        let jpeg = try handle.read(upToCount: header.jpegLength) ?? Data()
        guard jpeg.count == header.jpegLength else { throw LocalFileError.shortRead(url) }
        return jpeg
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
