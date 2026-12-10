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
        guard let reader = TIFFReader(tiff: t), let ifd0 = reader.u32(4),
              let exifPointer = reader.entries(at: Int(ifd0))?.first(where: { $0.tag == 0x8769 }),
              let exifOffset = reader.u32(exifPointer.valueField),
              let makerEntry = reader.entries(at: Int(exifOffset))?.first(where: { $0.tag == 0x927C }),
              let range = reader.dataRange(of: makerEntry)
        else { return nil }
        return Array(t[range])
    }
}

/// Minimal bounds-checked TIFF/IFD reader. Every read returns nil instead of trapping.
struct TIFFReader {
    struct Entry {
        var tag: UInt16
        var type: UInt16
        var count: Int
        /// Position of the entry's 4-byte value/offset field.
        var valueField: Int
    }

    let bytes: [UInt8]
    let littleEndian: Bool

    static let typeSizes: [UInt16: Int] = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8]

    func u16(_ o: Int) -> UInt16? {
        guard o >= 0, o + 2 <= bytes.count else { return nil }
        let a = UInt16(bytes[o]), b = UInt16(bytes[o + 1])
        return littleEndian ? (b << 8 | a) : (a << 8 | b)
    }

    func u32(_ o: Int) -> UInt32? {
        guard let hi = u16(littleEndian ? o + 2 : o), let lo = u16(littleEndian ? o : o + 2) else { return nil }
        return UInt32(hi) << 16 | UInt32(lo)
    }

    func entries(at o: Int) -> [Entry]? {
        guard let n = u16(o), n > 0, n < 1000, o + 2 + Int(n) * 12 <= bytes.count else { return nil }
        return (0..<Int(n)).compactMap { k in
            let base = o + 2 + k * 12
            guard let tag = u16(base), let type = u16(base + 2), let count = u32(base + 4) else { return nil }
            return Entry(tag: tag, type: type, count: Int(count), valueField: base + 8)
        }
    }

    func dataRange(of e: Entry) -> Range<Int>? {
        guard let size = Self.typeSizes[e.type], e.count >= 0, e.count < 1 << 24 else { return nil }
        let total = size * e.count
        let start: Int
        if total <= 4 {
            start = e.valueField
        } else {
            guard let offset = u32(e.valueField) else { return nil }
            start = Int(offset)
        }
        guard start >= 0, start + total <= bytes.count else { return nil }
        return start..<(start + total)
    }

    func value(of e: Entry) -> FujiMakerNote.Value {
        guard let range = dataRange(of: e) else { return .other(type: e.type, count: e.count) }
        switch e.type {
        case 2:
            let text = String(decoding: bytes[range].prefix { $0 != 0 }, as: UTF8.self)
            return .text(text.trimmingCharacters(in: .whitespaces))
        case 1, 3, 4, 6, 8, 9:
            guard e.count <= 64 else { return .other(type: e.type, count: e.count) }
            let size = Self.typeSizes[e.type]!
            let values: [Int] = (0..<e.count).compactMap { k in
                let o = range.lowerBound + k * size
                switch e.type {
                case 1: return Int(bytes[o])
                case 6: return Int(Int8(bitPattern: bytes[o]))
                case 3: return u16(o).map { Int($0) }
                case 8: return u16(o).map { Int(Int16(bitPattern: $0)) }
                case 4: return u32(o).map { Int($0) }
                default: return u32(o).map { Int(Int32(bitPattern: $0)) }
                }
            }
            return .ints(values)
        default:
            return .other(type: e.type, count: e.count)
        }
    }
}

extension TIFFReader {
    /// A reader of a whole TIFF block ("II*\0" or "MM\0*"), its byte order from its header;
    /// its IFD0 is at `u32(4)`.
    init?(tiff t: [UInt8]) {
        guard t.count >= 8, TIFFRAWHeader.isTIFF(Data(t.prefix(4))) else { return nil }
        self.init(bytes: t, littleEndian: t[0] == 0x49)
    }
}
