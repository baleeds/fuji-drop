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

    // MARK: Built in

    /// A profile's matrices as rationals (numerator, denominator), XYZ → camera (`colorMatrix`)
    /// and camera → XYZ D50 (`forwardMatrix`), for the illuminants' EXIF codes (17: StdA, 21:
    /// D65, 23: D50).
    struct Matrices: Sendable {
        let illuminants: (Int, Int)
        let colorMatrix1, colorMatrix2, forwardMatrix1, forwardMatrix2: [(Int32, Int32)]
        let defaultBlackRender: Int
    }

    /// The bodies we have profiles for, by model, copied from RawTherapee's DCPs. The X-T1's
    /// carries a personal copyright (and Adobe's signature): fine to try, not to ship until its
    /// licence is known. The X-T4's is CC0.
    static let builtIn: [String: Matrices] = [
        // FUJIFILM X-T1.dcp (RawTherapee), "Fujifilm X-T1", copyright "Copyright Maciej Dworak"
        "X-T1": Matrices(illuminants: (17, 21),
                     colorMatrix1: [(12670, 10000), (-6600, 10000), (88, 10000), (-2824, 10000), (10665, 10000), (2495, 10000), (-842, 10000), (1988, 10000), (7109, 10000)],
                     colorMatrix2: [(8458, 10000), (-2451, 10000), (-855, 10000), (-4597, 10000), (12447, 10000), (2407, 10000), (-1475, 10000), (2482, 10000), (6526, 10000)],
                     forwardMatrix1: [(6769, 10000), (1355, 10000), (1519, 10000), (2447, 10000), (7117, 10000), (436, 10000), (2, 10000), (12, 10000), (8237, 10000)],
                     forwardMatrix2: [(5767, 10000), (1403, 10000), (2473, 10000), (2496, 10000), (6721, 10000), (783, 10000), (1, 10000), (195, 10000), (8055, 10000)],
                     defaultBlackRender: 0),
        // FUJIFILM X-T4.dcp (RawTherapee), "FUJIFILM X-T4", copyright "RawTherapee CC0"
        "X-T4": Matrices(illuminants: (17, 23),
                     colorMatrix1: [(18038, 10000), (-9020, 10000), (103, 10000), (-3719, 10000), (14063, 10000), (2712, 10000), (-196, 10000), (991, 10000), (6531, 10000)],
                     colorMatrix2: [(9798, 10000), (-3701, 10000), (-878, 10000), (-4460, 10000), (12149, 10000), (2613, 10000), (-705, 10000), (1228, 10000), (6461, 10000)],
                     forwardMatrix1: [(6666, 10000), (1486, 10000), (1491, 10000), (2533, 10000), (7037, 10000), (430, 10000), (15, 10000), (350, 10000), (7886, 10000)],
                     forwardMatrix2: [(6140, 10000), (1279, 10000), (2224, 10000), (2698, 10000), (6609, 10000), (693, 10000), (2, 10000), (160, 10000), (8088, 10000)],
                     defaultBlackRender: 1)
    ]

    /// The built-in profile's matrices for `model` (e.g. "X-T1"), nil if there's none.
    public init?(model: String) {
        guard let m = Self.builtIn[model] else { return nil }
        func srational(_ tag: UInt16, _ v: [(Int32, Int32)]) -> Entry {
            var d = Data()
            for (n, q) in v {
                withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) }
                withUnsafeBytes(of: q.littleEndian) { d.append(contentsOf: $0) }
            }
            return Entry(tag: tag, type: 10, count: UInt32(v.count), value: d)
        }
        func short(_ tag: UInt16, _ v: Int) -> Entry {
            Entry(tag: tag, type: 3, count: 1, value: withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) })
        }
        func long(_ tag: UInt16, _ v: Int) -> Entry {
            Entry(tag: tag, type: 4, count: 1, value: withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) })
        }
        entries = [srational(50721, m.colorMatrix1), srational(50722, m.colorMatrix2),
                   short(50778, m.illuminants.0), short(50779, m.illuminants.1),
                   srational(50964, m.forwardMatrix1), srational(50965, m.forwardMatrix2),
                   long(51110, m.defaultBlackRender)]
    }
}
