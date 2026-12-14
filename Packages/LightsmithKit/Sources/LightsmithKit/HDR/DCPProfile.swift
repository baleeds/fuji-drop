import Foundation

/// SPIKE: a camera profile's colour tags read from a DCP file (Adobe's DNG Camera Profile: a
/// TIFF-like file, "IIRC"), to write into a DNG in place of LibRaw's single matrix
/// (`DNGWriter.write(…, profile:)`). Entries are kept as raw little-endian TIFF values, as
/// both formats store them.
public struct DCPProfile: Sendable {
    public struct Entry: Sendable {
        public let tag: UInt16, type: UInt16, count: UInt32
        public let value: Data
    }

    public enum Part: Sendable {
        /// The two calibration matrices and illuminants, and the forward matrices.
        case matrices
        /// Those, and the hue/saturation correction tables.
        case matricesAndHueSat
    }

    public let entries: [Entry]

    static let matrixTags: Set<UInt16> = [50721, 50722, 50778, 50779, 50964, 50965, 51110]
    static let hueSatTags: Set<UInt16> = [50937, 50938, 50939, 51107]

    public init(contentsOf url: URL, parts: Part) throws {
        let d = try Data(contentsOf: url)
        func u16(_ o: Int) -> UInt16 { UInt16(d[o]) | UInt16(d[o + 1]) << 8 }
        func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }
        guard d.count > 8, d[0] == 0x49, d[1] == 0x49 else { throw CocoaError(.fileReadCorruptFile) }
        let ifd = Int(u32(4)), n = Int(u16(ifd))
        let sizes: [UInt16: Int] = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8, 11: 4, 12: 8]
        let wanted = parts == .matrices ? Self.matrixTags : Self.matrixTags.union(Self.hueSatTags)
        var out: [Entry] = []
        for i in 0..<n {
            let o = ifd + 2 + 12 * i
            let tag = u16(o), type = u16(o + 2), count = u32(o + 4)
            guard wanted.contains(tag) else { continue }
            let size = (sizes[type] ?? 1) * Int(count)
            let start = size <= 4 ? o + 8 : Int(u32(o + 8))
            guard start + size <= d.count else { throw CocoaError(.fileReadCorruptFile) }
            out.append(Entry(tag: tag, type: type, count: count, value: d.subdata(in: start..<(start + size))))
        }
        guard out.contains(where: { $0.tag == 50721 }) else { throw CocoaError(.fileReadCorruptFile) }
        entries = out
    }
}
