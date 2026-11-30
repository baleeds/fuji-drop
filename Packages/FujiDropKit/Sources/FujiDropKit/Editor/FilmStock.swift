import Accelerate
import Foundation
import simd

/// A film stock: a film (negative printed on paper, or slide scanned directly) baked into a 3D
/// table from scene light to the picture, by `tools/film-stocks` from spektrafilm
/// (`docs/FILM-PLAN.md`).
///
/// The table's input is log-encoded scene light (`Header.Input`): code c in 0…1 is linear sRGB
/// light `middleGrey · 2^(minStops + (maxStops − minStops) · c)`, per channel. Its output is
/// display sRGB, gamma-encoded, 0…1.
///
/// File format (`<id>.stock`): "STOK", the header's length (UInt32, little-endian), the header
/// as JSON (padded with spaces to 4 bytes), then `size`³ RGB colours as little-endian half
/// floats, red fastest, then green, then blue. Header keys this app doesn't know are ignored;
/// `format` goes up only when a field it reads changes meaning.
public struct FilmStock: Sendable, Identifiable {
    public struct Header: Decodable, Sendable {
        public struct Input: Decodable, Sendable {
            public let encoding: String
            public let primaries: String
            public let middleGrey: Double
            public let minStops: Double
            public let maxStops: Double
        }

        public let format: Int
        public let id: String
        public let name: String
        /// One line for the stock picker.
        public let description: String
        /// spektrafilm's profile names.
        public let film: String
        /// The paper a negative is printed on; nil for a slide (scanned directly).
        public let print: String?
        public let input: Input
        /// The table's output space: "sRGB" (display, gamma-encoded).
        public let output: String
        /// The credit the licence asks for (CC BY-SA 4.0).
        public let attribution: String
        /// Points along each side of the table.
        public let size: Int

        public var isSlide: Bool { print == nil }
    }

    public enum LoadError: Error, Equatable {
        case notAStock
        case badHeader
        case unsupportedFormat(Int)
        case unsupportedInput
        case wrongTableSize(expected: Int, found: Int)
        case badTable
        case notBundled(String)
    }

    /// The newest file format this app reads.
    static let format = 1
    /// Table sizes this app takes: Core Image's cube limit (128) at most.
    static let sizes = 2...128
    static let magic = Data("STOK".utf8)

    public let header: Header
    /// The table as `CIColorCube` data: `size`³ RGBA floats (alpha 1), red fastest. Its input is
    /// the log code, its output display sRGB (encoded), so it's applied with no colour matching.
    public let cubeData: Data

    public var id: String { header.id }
    public var name: String { header.name }
    public var size: Int { header.size }

    public init(data: Data) throws {
        guard data.count >= 8, data.prefix(4) == Self.magic else { throw LoadError.notAStock }
        let length = Int(UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }))
        guard data.count >= 8 + length else { throw LoadError.notAStock }
        let start = data.startIndex + 8
        let json = data[start..<(start + length)]
        // The format first, so a newer file reads as "newer", never as damaged.
        guard let format = try? JSONDecoder().decode(FormatOnly.self, from: json).format else { throw LoadError.badHeader }
        guard (1...Self.format).contains(format) else { throw LoadError.unsupportedFormat(format) }
        guard let header = try? JSONDecoder().decode(Header.self, from: json) else { throw LoadError.badHeader }
        let input = header.input
        guard input.encoding == "log2", input.primaries == "sRGB", header.output == "sRGB",
              input.middleGrey.isFinite, input.middleGrey > 0, input.minStops.isFinite, input.maxStops.isFinite,
              input.maxStops > input.minStops, Self.sizes.contains(header.size) else {
            throw LoadError.unsupportedInput
        }
        let cells = header.size * header.size * header.size
        let table = data[(start + length)...]
        guard table.count == cells * 6 else { throw LoadError.wrongTableSize(expected: cells * 6, found: table.count) }

        // Half floats → RGBA floats in one pass: each cell a row of 3 pixels, written into a
        // 4-float row whose alpha stays 1. (The file is little-endian, as every Apple device is.)
        var rgba = [Float](repeating: 1, count: cells * 4)
        let aligned = table.withUnsafeBytes { Int(bitPattern: $0.baseAddress) % 2 == 0 } ? table : Data(table)
        let status = aligned.withUnsafeBytes { src in
            rgba.withUnsafeMutableBytes { dst in
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress), height: vImagePixelCount(cells),
                                      width: 3, rowBytes: 6)
                var d = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(cells), width: 3, rowBytes: 16)
                return vImageConvert_Planar16FtoPlanarF(&s, &d, vImage_Flags(kvImageNoFlags))
            }
        }
        guard status == kvImageNoError else { throw LoadError.badTable }
        self.header = header
        cubeData = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// A stock shipped with the app (`Resources/Stocks/<id>.stock`).
    public static func bundled(_ id: String) throws -> FilmStock {
        guard let url = bundledFile(id, extension: "stock") else { throw LoadError.notBundled(id) }
        return try FilmStock(contentsOf: url)
    }

    /// A file in the app's `Stocks` folder (stocks, their licence and changelog).
    static func bundledFile(_ name: String, extension ext: String) -> URL? {
        Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Stocks")
    }

    private struct FormatOnly: Decodable { let format: Int }

    // MARK: Evaluating

    /// The table's input code (0…1) for scene-linear light, one channel.
    public func code(_ linear: Float) -> Float {
        let i = header.input
        let stops = log2(max(Double(linear), 1e-12) / i.middleGrey)
        return Float(min(max((stops - i.minStops) / (i.maxStops - i.minStops), 0), 1))
    }

    /// Display sRGB (encoded) for scene-linear sRGB light: the reference for what the GPU does
    /// (log encode, then trilinear lookup).
    public func render(linear: SIMD3<Float>) -> SIMD3<Float> {
        lookup(SIMD3(code(linear.x), code(linear.y), code(linear.z)))
    }

    /// Trilinear lookup of a code triple (each 0…1).
    public func lookup(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let n = size
        let p = simd_clamp(c, .zero, SIMD3(repeating: 1)) * Float(n - 1)
        let i = SIMD3<Int>(min(Int(p.x), n - 2), min(Int(p.y), n - 2), min(Int(p.z), n - 2))
        let t = p - SIMD3<Float>(Float(i.x), Float(i.y), Float(i.z))
        return cubeData.withUnsafeBytes { raw in
            let cells = raw.bindMemory(to: SIMD4<Float>.self)
            var out = SIMD3<Float>.zero
            for corner in 0..<8 {
                let d = SIMD3<Int>(corner & 1, (corner >> 1) & 1, corner >> 2)
                let side = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                let w = (1 - side) * (1 - t) + side * t
                let v = cells[((i.z + d.z) * n + i.y + d.y) * n + i.x + d.x]
                out += w.x * w.y * w.z * SIMD3(v.x, v.y, v.z)
            }
            return out
        }
    }
}
