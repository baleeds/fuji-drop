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
    init?(jpeg: Data) {
        guard let tiff = EXIF.tiff(inJPEG: [UInt8](jpeg)), let makerNote = EXIF.makerNote(inTIFF: tiff) else { return nil }
        self.init(makerNote: makerNote)
    }

    /// Parses the MakerNote of a RAF file, from its embedded JPEG (`RAWContainers.makerNote`).
    /// Nil for anything that isn't a Fujifilm RAW.
    public init?(raf url: URL) {
        guard let note = RAWContainers.makerNote(in: url) else { return nil }
        self.init(makerNote: note)
    }

    /// Parses the raw MakerNote bytes (starting with "FUJIFILM").
    public init?(makerNote data: Data) {
        self.init(makerNote: [UInt8](data))
    }

    init?(makerNote b: [UInt8]) {
        guard b.count >= 12, String(decoding: b[0..<8], as: UTF8.self) == "FUJIFILM" else { return nil }
        let reader = TIFFReader(window: ByteWindow(b), littleEndian: true)
        guard let ifd = try? reader.u32(8), let entries = try? reader.entries(at: Int(ifd)) else { return nil }
        var tags: [UInt16: Value] = [:]
        for entry in entries.values { tags[UInt16(entry.tag)] = reader.value(of: entry) }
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
}
