import Foundation

/// Where a RAW's embedded JPEG preview is, whichever camera made it: a Fujifilm RAF (one
/// fixed header) or a TIFF-based RAW such as a Nikon NEF (a few IFDs). Read with partial
/// reads, so a preview comes over the cable without the whole file.
public enum RAWHeader: Equatable, Sendable {
    case raf(RAFHeader)
    case tiff(TIFFRAWHeader)

    /// The first read: enough for a RAF's header, and to tell a TIFF apart.
    public static let readLength = RAFHeader.readLength

    public enum ReadError: LocalizedError {
        case unknownFormat(String)

        public var errorDescription: String? {
            switch self {
            case .unknownFormat(let head): return "Not a RAW this app reads (starts \(head))"
            }
        }
    }

    public var cameraModel: String {
        switch self {
        case .raf(let h): return h.cameraModel
        case .tiff(let h): return h.cameraModel
        }
    }

    public var jpegOffset: Int {
        switch self {
        case .raf(let h): return h.jpegOffset
        case .tiff(let h): return h.jpegOffset
        }
    }

    public var jpegLength: Int {
        switch self {
        case .raf(let h): return h.jpegLength
        case .tiff(let h): return h.jpegLength
        }
    }

    /// The preview as the app stores it: a RAF's JPEG as is (it has the camera's EXIF), a
    /// TIFF RAW's with the header's metadata written in.
    public func preview(from jpeg: Data) -> Data {
        switch self {
        case .raf: return jpeg
        case .tiff(let h): return h.preview(from: jpeg)
        }
    }

    /// Reads the header from the file's first `readLength` bytes, asking for more if it's a
    /// TIFF RAW.
    public static func read(head: Data, _ read: (_ offset: Int, _ length: Int) throws -> Data) throws -> RAWHeader {
        if let raf = RAFHeader(head) { return .raf(raf) }
        guard TIFFRAWHeader.isTIFF(head) else { throw ReadError.unknownFormat(PTP.hex(head, limit: 16)) }
        return .tiff(try TIFFRAWHeader.read(head: head, read))
    }

    /// `read(head:_:)` over an asynchronous source (a camera over USB).
    public static func read(head: Data, _ read: (_ offset: Int, _ length: Int) async throws -> Data) async throws -> RAWHeader {
        if let raf = RAFHeader(head) { return .raf(raf) }
        guard TIFFRAWHeader.isTIFF(head) else { throw ReadError.unknownFormat(PTP.hex(head, limit: 16)) }
        return .tiff(try await TIFFRAWHeader.read(head: head, read))
    }

    /// Reads `length` bytes at `offset` of a file (fewer at its end).
    public typealias FileRead = (_ offset: Int, _ length: Int) throws -> Data

    /// Opens a file on disk for partial reads while `body` runs.
    public static func reading<T>(_ url: URL, _ body: (@escaping FileRead) throws -> T) throws -> T {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try body { offset, length in
            try file.seek(toOffset: UInt64(offset))
            return try file.read(upToCount: length) ?? Data()
        }
    }

    /// The header of a RAW on disk, and the file open for more reads while `body` runs.
    public static func reading<T>(_ url: URL, _ body: (RAWHeader, FileRead) throws -> T) throws -> T {
        try reading(url) { read in try body(try Self.read(head: try read(0, readLength), read), read) }
    }

    /// The preview JPEG of a RAW on disk, ready to store (`preview(from:)`), or only the first
    /// `maxBytes` of the JPEG as it is in the file (enough for a RAF's EXIF).
    public static func embeddedJPEG(in url: URL, maxBytes: Int = .max) -> Data? {
        try? reading(url) { header, read -> Data? in
            let length = min(header.jpegLength, maxBytes)
            let jpeg = try read(header.jpegOffset, length)
            guard jpeg.count == length else { return nil }
            return maxBytes < header.jpegLength ? jpeg : header.preview(from: jpeg)
        } ?? nil
    }

    /// The Exif MakerNote's bytes of a RAW on disk, for its make to parse (`Make.makerNotes`):
    /// a TIFF RAW's from its Exif IFD; a RAF's from its preview's EXIF, read from the JPEG's
    /// start (an EXIF segment is at most 64 KB and comes first) and only if needed all of it.
    public static func makerNote(in url: URL) -> Data? {
        try? reading(url) { header, read -> Data? in
            switch header {
            case .tiff(let h):
                guard let range = h.makerNote else { return nil }
                let note = try read(range.lowerBound, range.count)
                return note.count == range.count ? note : nil
            case .raf(let h):
                for length in Set([min(h.jpegLength, 0x20000), h.jpegLength]).sorted() {
                    let jpeg = try read(h.jpegOffset, length)
                    guard jpeg.count == length else { return nil }
                    if let tiff = EXIF.tiff(inJPEG: [UInt8](jpeg)), let note = EXIF.makerNote(inTIFF: tiff) { return Data(note) }
                }
                return nil
            }
        } ?? nil
    }
}
