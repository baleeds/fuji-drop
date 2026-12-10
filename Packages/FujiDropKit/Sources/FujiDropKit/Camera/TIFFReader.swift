import Foundation

/// Finding an Exif MakerNote, whichever make wrote it.
enum EXIF {
    /// Returns the TIFF block inside the first APP1 "Exif" segment.
    static func tiff(inJPEG b: [UInt8]) -> [UInt8]? {
        guard b.count >= 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
        var i = 2
        while i + 4 <= b.count {
            guard b[i] == 0xFF else { return nil }
            let marker = b[i + 1]
            if marker == 0xFF { i += 1; continue }                       // fill byte
            if marker == 0x01 || (0xD0...0xD8).contains(marker) { i += 2; continue }  // no length
            if marker == 0xDA || marker == 0xD9 { return nil }          // image data / end
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            let start = i + 4, end = i + 2 + length
            guard length >= 2, end <= b.count else { return nil }
            if marker == 0xE1, end - start >= 6, Array(b[start..<start + 6]) == Array("Exif\0\0".utf8) {
                return Array(b[(start + 6)..<end])
            }
            i = end
        }
        return nil
    }

    /// Follows IFD0 → Exif IFD → MakerNote and returns the MakerNote bytes.
    static func makerNote(inTIFF t: [UInt8]) -> [UInt8]? {
        guard let r = try? TIFFReader(tiff: ByteWindow(t)),
              let exifOffset = try? r.integers(r.entries(at: r.firstIFD())[0x8769]).first,
              let note = try? r.entries(at: exifOffset)[0x927C] else { return nil }
        return try? r.bytes(of: note)
    }
}

/// A bounds-checked TIFF/IFD reader over the bytes read so far: a read outside them throws
/// (`ByteWindow.NeedBytes`), so a RAW's header asks for more of the file and a block in memory
/// fails cleanly.
struct TIFFReader {
    /// One IFD entry: its type, count, and where its 4-byte value/offset field is.
    struct Entry {
        var tag: Int
        var type: Int
        var count: Int
        var valueField: Int
    }

    let window: ByteWindow
    let littleEndian: Bool

    static let typeSizes: [Int: Int] = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4]

    /// Whether `data` starts like a TIFF ("II*\0" or "MM\0*").
    static func isTIFF(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(4))
        return b == [0x49, 0x49, 0x2A, 0x00] || b == [0x4D, 0x4D, 0x00, 0x2A]
    }

    /// A reader of a TIFF starting at the window's 0, its byte order from its header; nil if it
    /// isn't one.
    init?(tiff window: ByteWindow) throws {
        let head = try window.bytes(0, 8)
        guard Self.isTIFF(Data(head)) else { return nil }
        self.init(window: window, littleEndian: head[0] == 0x49)
    }

    init(window: ByteWindow, littleEndian: Bool) {
        self.window = window
        self.littleEndian = littleEndian
    }

    func u8(_ o: Int) throws -> UInt8 {
        let (d, i) = try window.locate(o, 1)
        return d[i]
    }

    func u16(_ o: Int) throws -> Int {
        let (d, i) = try window.locate(o, 2)
        return littleEndian ? Int(d[i]) | Int(d[i + 1]) << 8 : Int(d[i]) << 8 | Int(d[i + 1])
    }

    func u32(_ o: Int) throws -> UInt32 {
        let (d, i) = try window.locate(o, 4)
        let b = (UInt32(d[i]), UInt32(d[i + 1]), UInt32(d[i + 2]), UInt32(d[i + 3]))
        return littleEndian ? b.0 | b.1 << 8 | b.2 << 16 | b.3 << 24 : b.0 << 24 | b.1 << 16 | b.2 << 8 | b.3
    }

    /// Where IFD0 is, from the TIFF header.
    func firstIFD() throws -> Int { Int(try u32(4)) }

    /// The entries of the IFD at `offset`, by tag.
    func entries(at offset: Int) throws -> [Int: Entry] {
        let n = try u16(offset)
        guard n < 1000 else { throw RAWContainers.ReadError.malformed }
        // Every entry in one go, so a short read asks for the whole IFD at once.
        _ = try window.locate(offset, 2 + 12 * n)
        var out: [Int: Entry] = [:]
        for i in 0..<n {
            let p = offset + 2 + 12 * i
            let tag = try u16(p)
            out[tag] = Entry(tag: tag, type: try u16(p + 2), count: Int(try u32(p + 4)), valueField: p + 8)
        }
        return out
    }

    /// Where an entry's value starts: in its value field if it fits, else where that points.
    func valueOffset(_ e: Entry) throws -> Int {
        guard let size = Self.typeSizes[e.type], e.count >= 0, e.count < 1 << 24 else { throw RAWContainers.ReadError.malformed }
        return size * e.count <= 4 ? e.valueField : Int(try u32(e.valueField))
    }

    /// An entry's value, as bytes.
    func bytes(of e: Entry) throws -> [UInt8] {
        try window.bytes(try valueOffset(e), Self.typeSizes[e.type]! * e.count)
    }

    /// BYTE, SHORT, LONG or IFD values, signed or not (at most `limit`: a SubIFD list, an
    /// offset, an orientation).
    func integers(_ e: Entry?, limit: Int = 16) throws -> [Int] {
        guard let e, e.count > 0, e.count <= limit, [1, 3, 4, 6, 8, 9, 13].contains(e.type) else { return [] }
        let at = try valueOffset(e)
        switch e.type {
        case 1: return try (0..<e.count).map { Int(try u8(at + $0)) }
        case 6: return try (0..<e.count).map { Int(Int8(bitPattern: try u8(at + $0))) }
        case 3: return try (0..<e.count).map { try u16(at + 2 * $0) }
        case 8: return try (0..<e.count).map { Int(Int16(truncatingIfNeeded: try u16(at + 2 * $0))) }
        case 4, 13: return try (0..<e.count).map { Int(try u32(at + 4 * $0)) }
        case 9: return try (0..<e.count).map { Int(Int32(bitPattern: try u32(at + 4 * $0))) }
        default: return []
        }
    }

    /// RATIONAL or SRATIONAL values.
    func rationals(_ e: Entry?) throws -> [Double] {
        guard let e, e.type == 5 || e.type == 10, e.count > 0, e.count <= 16 else { return [] }
        let at = try valueOffset(e)
        return try (0..<e.count).compactMap { i in
            let n = try u32(at + 8 * i), d = try u32(at + 8 * i + 4)
            let (num, den) = e.type == 10 ? (Double(Int32(bitPattern: n)), Double(Int32(bitPattern: d))) : (Double(n), Double(d))
            return den == 0 ? nil : num / den
        }
    }

    /// ASCII, trimmed; nil if empty.
    func string(_ e: Entry?) throws -> String? {
        guard let e, e.type == 2, e.count > 0, e.count <= 256 else { return nil }
        let b = try bytes(of: e).prefix { $0 != 0 }
        let s = String(decoding: b, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    /// Any entry's value, for maker notes; `.other` if it can't be read.
    func value(of e: Entry) -> FujiMakerNote.Value {
        let other = FujiMakerNote.Value.other(type: UInt16(e.type), count: e.count)
        switch e.type {
        case 2:
            guard let b = try? bytes(of: e) else { return other }
            return .text(String(decoding: b.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces))
        case 1, 3, 4, 6, 8, 9:
            guard e.count <= 64, let values = try? integers(e, limit: 64) else { return other }
            return .ints(values)
        default:
            return other
        }
    }
}
