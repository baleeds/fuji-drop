import Foundation

/// Fujifilm MakerNote fields, read from the EXIF block of a RAF's embedded JPEG.
///
/// We need it for the shooting settings Apple's RAW pipeline may ignore, mainly the
/// dynamic range mode: in DR200/DR400 the camera underexposes the RAW by 1/2 stops and
/// brightens its own JPEG to match.
///
/// Layout: the JPEG's APP1 "Exif" segment holds a TIFF block (usually big-endian). IFD0
/// points to the Exif IFD, whose MakerNote tag (0x927C) holds: "FUJIFILM", a little-endian
/// UInt32 offset to an IFD, then a little-endian IFD whose offsets count from the start of
/// the MakerNote. Tag numbers follow ExifTool's FujiFilm table.
public struct FujiMakerNote: Equatable, Sendable {
    public enum Value: Equatable, Sendable, CustomStringConvertible {
        case ints([Int])
        case text(String)
        case other(type: UInt16, count: Int)

        public var description: String {
            switch self {
            case .ints(let v): return v.count == 1 ? "\(v[0])" : "\(v)"
            case .text(let s): return "\"\(s)\""
            case .other(let type, let count): return "<type \(type) × \(count)>"
            }
        }
    }

    public enum Tag {
        public static let quality: UInt16 = 0x1000
        public static let whiteBalance: UInt16 = 0x1002
        /// Colour, and the monochrome film simulations (they're set here, not in FilmMode).
        public static let saturation: UInt16 = 0x1003
        public static let shadowTone: UInt16 = 0x1040
        public static let highlightTone: UInt16 = 0x1041
        public static let dynamicRange: UInt16 = 0x1400
        public static let filmMode: UInt16 = 0x1401
        public static let dynamicRangeSetting: UInt16 = 0x1402
        public static let developmentDynamicRange: UInt16 = 0x1403
        public static let autoDynamicRange: UInt16 = 0x140B
    }

    static let names: [UInt16: String] = [
        Tag.quality: "Quality",
        Tag.whiteBalance: "WhiteBalance",
        Tag.saturation: "Saturation",
        Tag.shadowTone: "ShadowTone",
        Tag.highlightTone: "HighlightTone",
        Tag.dynamicRange: "DynamicRange",
        Tag.filmMode: "FilmMode",
        Tag.dynamicRangeSetting: "DynamicRangeSetting",
        Tag.developmentDynamicRange: "DevelopmentDynamicRange",
        Tag.autoDynamicRange: "AutoDynamicRange",
    ]

    public var tags: [UInt16: Value]

    public init(tags: [UInt16: Value]) {
        self.tags = tags
    }

    /// Parses the MakerNote out of a JPEG file's EXIF block.
    public init?(jpeg: Data) {
        guard let tiff = Self.exifTIFF(inJPEG: [UInt8](jpeg)),
              let makerNote = Self.makerNote(inTIFF: tiff)
        else { return nil }
        self.init(makerNote: makerNote)
    }

    /// Parses the MakerNote of a RAF file, from its embedded JPEG: first its start (an EXIF
    /// segment is at most 64 KB, and usually comes first), then all of it. Nil for anything that
    /// isn't a RAF.
    public init?(raf url: URL) {
        let start = 0x20000
        guard let head = RAFHeader.embeddedJPEG(in: url, maxBytes: start) else { return nil }
        if let note = FujiMakerNote(jpeg: head) {
            self = note
        } else if head.count == start, let whole = RAFHeader.embeddedJPEG(in: url), let note = FujiMakerNote(jpeg: whole) {
            self = note
        } else {
            return nil
        }
    }

    /// Parses the raw MakerNote bytes (starting with "FUJIFILM").
    public init?(makerNote data: Data) {
        self.init(makerNote: [UInt8](data))
    }

    init?(makerNote b: [UInt8]) {
        guard b.count >= 12, String(decoding: b[0..<8], as: UTF8.self) == "FUJIFILM" else { return nil }
        let reader = TIFFReader(bytes: b, littleEndian: true)
        guard let ifd = reader.u32(8), let entries = reader.entries(at: Int(ifd)) else { return nil }
        var tags: [UInt16: Value] = [:]
        for entry in entries { tags[entry.tag] = reader.value(of: entry) }
        self.tags = tags
    }

    public func int(_ tag: UInt16) -> Int? {
        if case .ints(let v) = tags[tag], let first = v.first { return first }
        return nil
    }

    /// DR100/DR200/DR400 as a percentage, or nil if the file doesn't say.
    /// Manual DR is in DevelopmentDynamicRange; DR Auto leaves that 0 and puts the
    /// chosen value in AutoDynamicRange.
    public var effectiveDynamicRange: Int? {
        if let d = int(Tag.developmentDynamicRange), d > 0 { return d }
        if let a = int(Tag.autoDynamicRange), a > 0 { return a }
        return nil
    }

    /// The film simulation the camera was set to, by Fujifilm's name ("Classic Chrome",
    /// "Monochrome + R Filter"), or nil if the file doesn't say or it's one we don't know.
    /// Values follow ExifTool's FujiFilm table.
    public var filmSimulation: String? {
        if let s = int(Tag.saturation), let mono = Self.monochrome[s] { return mono }
        return int(Tag.filmMode).flatMap { Self.filmModes[$0] }
    }

    static let filmModes: [Int: String] = [
        0x000: "Provia/Standard", 0x120: "Astia/Soft", 0x200: "Velvia/Vivid", 0x400: "Velvia/Vivid",
        0x500: "Pro Neg. Std", 0x501: "Pro Neg. Hi", 0x600: "Classic Chrome", 0x700: "Eterna",
        0x800: "Classic Negative", 0x900: "Eterna Bleach Bypass", 0xA00: "Nostalgic Neg.", 0xB00: "Reala Ace",
    ]

    static let monochrome: [Int: String] = [
        0x300: "Monochrome", 0x301: "Monochrome + R Filter", 0x302: "Monochrome + Ye Filter",
        0x303: "Monochrome + G Filter", 0x310: "Sepia", 0x500: "Acros", 0x501: "Acros + R Filter",
        0x502: "Acros + Ye Filter", 0x503: "Acros + G Filter",
    ]

    /// How many stops the camera underexposed the RAW for its DR mode (0, 1 or 2).
    public var dynamicRangeStops: Double? {
        effectiveDynamicRange.map { log2(Double($0) / 100) }
    }

    /// The tags we know by name, then a count of the rest, for reports.
    public var summary: String {
        let known = Self.names.keys.sorted().compactMap { tag -> String? in
            guard let value = tags[tag] else { return nil }
            return "\(Self.names[tag]!) (0x\(String(tag, radix: 16))) = \(value)"
        }
        let others = tags.count - known.count
        return (known + ["\(others) other tags"]).joined(separator: ", ")
    }

    // MARK: Locating the MakerNote

    /// Returns the TIFF block inside the first APP1 "Exif" segment.
    static func exifTIFF(inJPEG b: [UInt8]) -> [UInt8]? {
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
        guard t.count >= 8 else { return nil }
        let little: Bool
        switch (t[0], t[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return nil
        }
        let reader = TIFFReader(bytes: t, littleEndian: little)
        guard reader.u16(2) == 42,
              let ifd0 = reader.u32(4),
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
