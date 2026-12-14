import CoreImage
import CryptoKit
import Foundation

/// A 3D colour table read from a `.cube` file (the Adobe/Resolve format most LUTs ship in), for
/// gamma-encoded sRGB / Rec.709 pictures: the kind made for photos and graded video, not ones
/// that expect log footage.
public struct CubeLUT: Sendable {
    public enum ParseError: LocalizedError, Equatable {
        case notACube
        case oneDimensional
        case unsupportedDomain
        case badSize(Int)
        case wrongCount(expected: Int, found: Int)
        case badLine(Int)

        public var errorDescription: String? {
            switch self {
            case .notACube: return "This isn't a .cube colour table"
            case .oneDimensional: return "This is a 1D table; only 3D .cube tables are supported"
            case .unsupportedDomain: return "This table expects input outside 0–1 (probably log footage)"
            case .badSize(let n): return "Unsupported table size \(n)"
            case .wrongCount(let e, let f): return "The table should have \(e) entries but has \(f)"
            case .badLine(let n): return "Couldn't read line \(n)"
            }
        }
    }

    /// Core Image's largest colour cube; bigger tables (65 is common) are resampled to `resampledSize`.
    static let maxSize = 64
    static let resampledSize = 33

    public let title: String?
    public let size: Int
    /// `size`³ colours, red fastest.
    let colours: [SIMD3<Float>]
    /// The table, ready to apply (gamma-encoded sRGB).
    public let table: ColorTable

    public init(contentsOf url: URL) throws {
        try self.init(text: String(decoding: try Data(contentsOf: url), as: UTF8.self))
    }

    public init(text: String) throws {
        func numbers(_ parts: [Substring]) -> [Double] { parts.dropFirst().compactMap { Double($0) } }
        var title: String?
        var size: Int?
        var values: [SIMD3<Float>] = []
        var lineNumber = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            lineNumber += 1
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let key = parts.first else { continue }
            if let first = key.first, first.isNumber || first == "-" || first == "." || first == "+" {
                guard parts.count >= 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else {
                    throw ParseError.badLine(lineNumber)
                }
                values.append(SIMD3(r, g, b))
                continue
            }
            switch key.uppercased() {
            case "TITLE":
                title = line.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
            case "LUT_3D_SIZE":
                guard parts.count >= 2, let n = Int(parts[1]) else { throw ParseError.badLine(lineNumber) }
                size = n
            case "LUT_1D_SIZE":
                throw ParseError.oneDimensional
            case "DOMAIN_MIN":
                guard numbers(parts).allSatisfy({ abs($0) < 1e-6 }) else { throw ParseError.unsupportedDomain }
            case "DOMAIN_MAX":
                guard numbers(parts).allSatisfy({ abs($0 - 1) < 1e-6 }) else { throw ParseError.unsupportedDomain }
            case "LUT_3D_INPUT_RANGE":
                let n = numbers(parts)
                guard n.count == 2, abs(n[0]) < 1e-6, abs(n[1] - 1) < 1e-6 else { throw ParseError.unsupportedDomain }
            default:
                // Other keywords are ignored.
                continue
            }
        }
        guard let n = size else { throw ParseError.notACube }
        guard (2...256).contains(n) else { throw ParseError.badSize(n) }
        guard values.count == n * n * n else { throw ParseError.wrongCount(expected: n * n * n, found: values.count) }
        self.title = title?.isEmpty == false ? title : nil
        if n > Self.maxSize {
            self.size = Self.resampledSize
            colours = Self.resample(values, from: n, to: Self.resampledSize)
        } else {
            self.size = n
            colours = values
        }
        table = ColorTable(colours, size: self.size, colorSpace: SRGB.space)
    }

    /// Trilinear resampling to a smaller table.
    static func resample(_ t: [SIMD3<Float>], from n: Int, to m: Int) -> [SIMD3<Float>] {
        func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Float> { t[(b * n + g) * n + r] }
        return ColorTable.cells(m).map { cell in
            let p = SIMD3<Float>(Float(cell.x), Float(cell.y), Float(cell.z)) * Float(n - 1)
            let i0 = SIMD3<Int>(Int(p.x), Int(p.y), Int(p.z))
            let i1 = SIMD3<Int>(min(i0.x + 1, n - 1), min(i0.y + 1, n - 1), min(i0.z + 1, n - 1))
            let f = p - SIMD3<Float>(Float(i0.x), Float(i0.y), Float(i0.z))
            let c00 = at(i0.x, i0.y, i0.z) * (1 - f.x) + at(i1.x, i0.y, i0.z) * f.x
            let c10 = at(i0.x, i1.y, i0.z) * (1 - f.x) + at(i1.x, i1.y, i0.z) * f.x
            let c01 = at(i0.x, i0.y, i1.z) * (1 - f.x) + at(i1.x, i0.y, i1.z) * f.x
            let c11 = at(i0.x, i1.y, i1.z) * (1 - f.x) + at(i1.x, i1.y, i1.z) * f.x
            let c0 = c00 * (1 - f.y) + c10 * f.y, c1 = c01 * (1 - f.y) + c11 * f.y
            return c0 * (1 - f.z) + c1 * f.z
        }
    }

    /// `image` through the table at `amount` (0…1), with the same highlight shoulder as the
    /// built-in looks (`ColorTable.apply`).
    public func apply(to image: CIImage, amount: Double, white: Double = 1) -> CIImage {
        table.apply(to: image, amount: amount, white: white)
    }
}

/// An imported look as an edit stores it: the table's content hash (its file name in
/// `CustomLooks`) and the name it was imported under. Two refs are the same look when their
/// tables are (the same file imported under another name, on another device).
public struct CustomLookRef: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public static func == (a: CustomLookRef, b: CustomLookRef) -> Bool { a.id == b.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The user's imported `.cube` looks, copied into the app's own storage so edits that use one
/// still render after the original file is gone. Files are named by content hash, so importing
/// the same table twice keeps one copy.
public final class CustomLooks: @unchecked Sendable {
    public static let shared = CustomLooks(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Looks", isDirectory: true))

    public let directory: URL
    /// Tables read so far; nil for ones that aren't here (removed, or imported elsewhere), so a
    /// render doesn't go back to disk for them every frame.
    private var cache: [String: CubeLUT?] = [:]
    private let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
    }

    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    /// Imported looks, oldest first.
    public func list() -> [CustomLookRef] {
        lock.lock()
        defer { lock.unlock() }
        return readIndex()
    }

    private func readIndex() -> [CustomLookRef] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return (try? JSONDecoder().decode([CustomLookRef].self, from: data)) ?? []
    }

    private func writeIndex(_ looks: [CustomLookRef]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(looks).write(to: indexURL, options: .atomic)
    }

    /// Reads and checks `url`, then keeps a copy. Named after the table's TITLE, else the file.
    @discardableResult
    public func importCube(from url: URL) throws -> CustomLookRef {
        let data = try Data(contentsOf: url)
        let text = String(decoding: data, as: UTF8.self)
        let lut = try CubeLUT(text: text)
        let id = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        let name = lut.title ?? url.deletingPathExtension().lastPathComponent
        lock.lock()
        defer { lock.unlock() }
        var looks = readIndex()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let existing = looks.first(where: { $0.id == id }) {
            // Already imported; put the file back if it went missing.
            if !FileManager.default.fileExists(atPath: fileURL(id).path) { try data.write(to: fileURL(id), options: .atomic) }
            cache[id] = lut
            return existing
        }
        try data.write(to: fileURL(id), options: .atomic)
        let ref = CustomLookRef(id: id, name: name)
        looks.append(ref)
        try writeIndex(looks)
        cache[id] = lut
        return ref
    }

    /// Forgets an imported look. Edits already saved with it keep their rendered photo, but
    /// can't render it again.
    public func remove(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL(id))
        try? writeIndex(readIndex().filter { $0.id != id })
        cache[id] = .some(nil)
    }

    /// The table for `id`, read once (outside the lock: a big table takes a moment to parse).
    /// Nil when it was removed (or imported on another device).
    public func lut(_ id: String) -> CubeLUT? {
        if let known = lock.withLock({ cache[id] }) { return known }
        let lut = try? CubeLUT(contentsOf: fileURL(id))
        // Only if nothing filled it meanwhile: an import or remove during the parse wins.
        return lock.withLock {
            if let known = cache[id] { return known }
            cache[id] = .some(lut)
            return lut
        }
    }

    private func fileURL(_ id: String) -> URL {
        directory.appendingPathComponent("\(id).cube")
    }
}
