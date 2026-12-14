import Foundation

/// SPIKE: a camera's colour matrices for the LibRaw backing (`LibRawBacking`), written into its
/// DNG (`DNGWriter.write(…, profile:)`) in place of LibRaw's single (Adobe) matrix, as a camera
/// profile's tags: colour matrices, calibration illuminants, forward matrices. Entries are kept
/// as raw little-endian TIFF values.
public struct DCPProfile: Sendable {
    public struct Entry: Sendable {
        public let tag: UInt16, type: UInt16, count: UInt32
        public let value: Data
    }

    public let entries: [Entry]

    /// A profile's matrices as rationals (numerator, denominator), XYZ → camera (`colorMatrix`)
    /// and white-balanced camera → XYZ D50 (`forwardMatrix`), for the illuminants' EXIF codes
    /// (17: Standard A, 21: D65). One illuminant when the second matrices are empty.
    struct Matrices: Sendable {
        let illuminants: (Int, Int)
        let colorMatrix1, colorMatrix2, forwardMatrix1, forwardMatrix2: [(Int32, Int32)]
        let defaultBlackRender: Int
    }

    /// Our own matrices, fitted to Core Image's colour for each body from LibRaw's camera RGB and
    /// Core Image's decode of the same RAFs (`ColorMatrixFitProbeTests`, Dec 14, 2026).
    ///
    /// - X-T1: Standard A and D65, from seven frames (daylight, shade, a night interior). Within
    ///   about 1 % of Core Image's colour (median per block) from 3000 to 8000 K on most frames.
    /// - X-E2: the X-T1's sensor; its camera neutrals measured the same.
    /// - X-E1, X-T4: D65 only. Core Image's colour for these at warm white balances isn't one
    ///   matrix (fits at Standard A failed), and a second matrix made with a measured neutral
    ///   did no better than none.
    static let builtIn: [String: Matrices] = {
        let xt1 = Matrices(illuminants: (17, 21),
                           colorMatrix1: r([13946, -7008, 1018, -3342, 11976, 4766, -321, 1232, 9098]),
                           colorMatrix2: r([9272, -3571, -775, -3640, 10686, 2547, -1061, 1956, 6004]),
                           forwardMatrix1: r([6166, 3369, 107, 1405, 10561, -1966, 148, -3497, 11597]),
                           forwardMatrix2: r([5737, 4791, -887, 1903, 11562, -3466, 269, -2126, 10107]),
                           defaultBlackRender: 1)
        return [
            "X-T1": xt1,
            "X-E2": xt1,
            "X-E1": Matrices(illuminants: (21, 0),
                             colorMatrix1: r([9255, -2989, -855, -3875, 10429, 2989, -411, 803, 5310]), colorMatrix2: [],
                             forwardMatrix1: r([6317, 4019, -694, 2341, 11329, -3670, 78, -942, 9113]), forwardMatrix2: [],
                             defaultBlackRender: 1),
            "X-T4": Matrices(illuminants: (21, 0),
                             colorMatrix1: r([8172, -2707, -558, -4662, 10918, 3226, -1314, 1345, 5808]), colorMatrix2: [],
                             forwardMatrix1: r([6631, 4114, -1104, 2591, 11252, -3842, 628, -1206, 8828]), forwardMatrix2: [],
                             defaultBlackRender: 1),
        ]
        func r(_ v: [Int32]) -> [(Int32, Int32)] { v.map { ($0, 10000) } }
    }()

    /// Probe only (`ColorMatrixFitProbeTests`): matrices to use in place of `builtIn`.
    nonisolated(unsafe) static var fitted: [String: Matrices] = [:]
    nonisolated(unsafe) static var useFitted = false

    /// The built-in matrices for `model` (e.g. "X-T1"), nil if there are none.
    public init?(model: String) {
        guard let m = Self.useFitted ? Self.fitted[model] : Self.builtIn[model] else { return nil }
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
        let two = !m.colorMatrix2.isEmpty
        entries = [srational(50721, m.colorMatrix1), short(50778, m.illuminants.0), srational(50964, m.forwardMatrix1)]
            + (two ? [srational(50722, m.colorMatrix2), short(50779, m.illuminants.1), srational(50965, m.forwardMatrix2)] : [])
            + [long(51110, m.defaultBlackRender)]
    }
}
