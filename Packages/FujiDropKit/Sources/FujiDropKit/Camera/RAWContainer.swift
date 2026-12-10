import Foundation

/// A RAW file format: how to find a file's embedded preview and maker note, whichever camera
/// made it (`Cameras` says that). A parsed header is a value of its container: `RAFHeader`
/// (every Fujifilm), `TIFFRAWHeader` (NEF; DNG, ARW and CR2 once a make claims them).
///
/// A container parses from the bytes read so far (`ByteWindow`) and asks for more by throwing
/// `ByteWindow.NeedBytes`; `RAWContainers` does the reading, so one parser serves a file on
/// disk and a camera over USB alike.
protocol RAWContainer: Sendable {
    /// Whether a file starting with `head` (its first `RAWContainers.readLength` bytes) is one.
    static func claims(_ head: Data) -> Bool
    /// The header, from a file this container claims.
    static func parse(_ window: ByteWindow) throws -> Self

    /// The model as the header names it ("X-T1", "NIKON D7200").
    var cameraModel: String { get }
    var jpegOffset: Int { get }
    var jpegLength: Int { get }
    /// The preview as the app stores it, from its bytes as they are in the file.
    func preview(from jpeg: Data) -> Data
    /// The Exif MakerNote's bytes, for the make to parse (`Make.makerNotes`).
    func makerNote(_ window: ByteWindow) throws -> Data?
}

/// The parts of a file read so far.
struct ByteWindow: Sendable {
    /// Bytes outside what has been read: `RAWContainers` reads them and asks again.
    struct NeedBytes: Error {
        var offset: Int
        var length: Int
    }

    var chunks: [(offset: Int, data: Data)]

    init(_ chunks: [(offset: Int, data: Data)] = []) {
        self.chunks = chunks
    }

    /// A whole block in memory: any read past it fails.
    init(_ bytes: [UInt8]) {
        self.init([(0, Data(bytes))])
    }

    /// The chunk holding `length` bytes at `offset`, and where they start in it: no copy.
    func locate(_ offset: Int, _ length: Int) throws -> (data: Data, from: Data.Index) {
        guard offset >= 0, length >= 0 else { throw RAWContainers.ReadError.malformed }
        for (start, data) in chunks where offset >= start && offset + length <= start + data.count {
            return (data, data.startIndex + (offset - start))
        }
        throw NeedBytes(offset: offset, length: length)
    }

    func bytes(_ offset: Int, _ length: Int) throws -> [UInt8] {
        let (data, from) = try locate(offset, length)
        return [UInt8](data[from..<(from + length)])
    }
}

/// The registry of RAW containers, and reading one with partial reads, so a preview comes over
/// the cable without the whole file.
public enum RAWContainers {
    static let all: [any RAWContainer.Type] = [RAFHeader.self, TIFFRAWHeader.self]

    /// The RAWs the app imports (pairing, the files path, the RAW cache): each make's own
    /// (`Make.rawExtensions`), which a container claims by its first bytes.
    public static let extensions = Set(Cameras.makes.flatMap(\.rawExtensions))

    /// The first read: a RAF's whole header, and enough to tell any container.
    public static let readLength = RAFHeader.readLength
    /// Smallest read when more bytes are needed: a NEF's Exif IFD and SubIFDs each fit.
    static let chunk = 64 * 1024
    /// Reads at most for one parse: a NEF's IFD0 and Exif, its SubIFDs, and slack.
    static let maxReads = 6

    public enum ReadError: LocalizedError {
        case unknownFormat(String)
        case malformed
        case noPreview
        case truncated
        case tooManyReads

        public var errorDescription: String? {
            switch self {
            case .unknownFormat(let head): return "Not a RAW this app reads (starts \(head))"
            case .malformed: return "The RAW's header doesn't parse"
            case .noPreview: return "No JPEG preview in this RAW"
            case .truncated: return "The RAW ends before its header does"
            case .tooManyReads: return "The RAW's header points too far apart to read"
            }
        }
    }

    /// Reads `length` bytes at `offset` of a file (fewer at its end).
    typealias Read = (_ offset: Int, _ length: Int) throws -> Data

    /// The container that claims a file starting with `head`.
    static func container(of head: Data) throws -> any RAWContainer.Type {
        guard let c = all.first(where: { $0.claims(head) }) else { throw ReadError.unknownFormat(PTP.hex(head, limit: 16)) }
        return c
    }

    /// Runs `step` until it has the bytes it needs, reading them into `window`.
    static func resolve<T>(_ window: inout ByteWindow, _ read: Read, _ step: (ByteWindow) throws -> T) throws -> T {
        for _ in 0..<maxReads {
            do { return try step(window) } catch let need as ByteWindow.NeedBytes {
                let data = try read(need.offset, max(need.length, chunk))
                guard data.count >= need.length else { throw ReadError.truncated }
                window.chunks.append((need.offset, data))
            }
        }
        throw ReadError.tooManyReads
    }

    /// `resolve` over an asynchronous source (a camera over USB).
    static func resolve<T>(_ window: inout ByteWindow, _ read: (_ offset: Int, _ length: Int) async throws -> Data,
                           _ step: (ByteWindow) throws -> T) async throws -> T {
        for _ in 0..<maxReads {
            do { return try step(window) } catch let need as ByteWindow.NeedBytes {
                let data = try await read(need.offset, max(need.length, chunk))
                guard data.count >= need.length else { throw ReadError.truncated }
                window.chunks.append((need.offset, data))
            }
        }
        throw ReadError.tooManyReads
    }

    /// Reads the header from the file's first `readLength` bytes, asking for more as needed.
    static func read(head: Data, _ read: Read) throws -> any RAWContainer {
        let c = try container(of: head)
        var window = ByteWindow([(0, head)])
        return try resolve(&window, read) { try c.parse($0) }
    }

    /// `read(head:_:)` over an asynchronous source (a camera over USB).
    static func read(head: Data, _ read: (_ offset: Int, _ length: Int) async throws -> Data) async throws -> any RAWContainer {
        let c = try container(of: head)
        var window = ByteWindow([(0, head)])
        return try await resolve(&window, read) { try c.parse($0) }
    }

    /// The header of a RAW on disk, and the file open for more reads while `body` runs.
    static func reading<T>(_ url: URL, _ body: (any RAWContainer, Read) throws -> T) throws -> T {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        func read(_ offset: Int, _ length: Int) throws -> Data {
            try file.seek(toOffset: UInt64(offset))
            return try file.read(upToCount: length) ?? Data()
        }
        return try body(try Self.read(head: try read(0, readLength), read), read)
    }

    /// The preview JPEG of a RAW on disk, ready to store (`preview(from:)`).
    public static func embeddedJPEG(in url: URL) throws -> Data {
        try reading(url) { header, read in
            let jpeg = try read(header.jpegOffset, header.jpegLength)
            guard jpeg.count == header.jpegLength else { throw ReadError.truncated }
            return header.preview(from: jpeg)
        }
    }

    /// The Exif MakerNote's bytes of a RAW on disk, for its make to parse (`Make.makerNotes`).
    public static func makerNote(in url: URL) -> Data? {
        try? reading(url) { header, read -> Data? in
            var window = ByteWindow()
            return try resolve(&window, read) { try header.makerNote($0) }
        } ?? nil
    }
}
