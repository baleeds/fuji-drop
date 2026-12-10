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

    /// The preview JPEG of a RAW on disk, ready to store (`preview(from:)`), or only the first
    /// `maxBytes` of the JPEG as it is in the file (enough for a RAF's EXIF).
    public static func embeddedJPEG(in url: URL, maxBytes: Int = .max) -> Data? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        func read(_ offset: Int, _ length: Int) throws -> Data {
            try file.seek(toOffset: UInt64(offset))
            return try file.read(upToCount: length) ?? Data()
        }
        guard let head = try? read(0, readLength), let header = try? Self.read(head: head, read),
              let jpeg = try? read(header.jpegOffset, min(header.jpegLength, maxBytes)),
              jpeg.count == min(header.jpegLength, maxBytes)
        else { return nil }
        return maxBytes < header.jpegLength ? jpeg : header.preview(from: jpeg)
    }
}
