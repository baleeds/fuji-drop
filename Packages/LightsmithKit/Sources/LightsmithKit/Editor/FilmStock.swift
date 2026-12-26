import Accelerate
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import os
import simd

/// A film stock: a 3D table from scene light to the picture, baked by `tools/film-stocks`
/// (`docs/FILM-PLAN.md`). A film (negative printed on paper, or slide scanned directly) from
/// spektrafilm, or Standard: Core Image's default RAW render, measured.
///
/// The table's input is log-encoded scene light (`Header.Input`): code c in 0…1 is linear sRGB
/// light `middleGrey · 2^(minStops + (maxStops − minStops) · c)`, per channel. Its output is
/// display sRGB, gamma-encoded: 0…1 for films; Standard keeps Core Image's values outside it
/// (headroom over white, colours outside sRGB), mirrored for negatives as extended sRGB is.
///
/// File format (`<id>.stock`): "STOK", the header's length (UInt32, little-endian), the header
/// as JSON (padded with spaces to 4 bytes), then `size`³ RGB colours as little-endian half
/// floats, red fastest, then green, then blue. Header keys this app doesn't know are ignored;
/// `format` goes up only when a field it reads changes meaning.
public struct FilmStock: Sendable, Identifiable {
    public struct Header: Decodable, Sendable {
        public struct Input: Decodable, Equatable, Sendable {
            public let encoding: String
            public let primaries: String
            /// Light the stock prints as mid-grey: 0.18 for Standard; lower for a film that needs
            /// more exposure to look as bright, so every stock looks about as bright at one exposure.
            public let middleGrey: Double
            public let minStops: Double
            public let maxStops: Double

            /// The code (0…1) for scene-linear light, one channel.
            public func code(_ linear: Double) -> Double {
                let stops = log2(max(linear, 1e-12) / middleGrey)
                return min(max((stops - minStops) / (maxStops - minStops), 0), 1)
            }
        }

        public let format: Int
        public let id: String
        public let name: String
        /// One line for the stock picker.
        public let description: String
        /// "film" (spektrafilm; the default) or "standard" (Core Image's render: Standard, shown
        /// as Neutral, and Classic, a softer, warmer, more colourful take on it).
        public let kind: String?
        /// spektrafilm's profile name; nil for Standard.
        public let film: String?
        /// The paper a negative is printed on; nil for a slide (scanned directly) and Standard.
        public let print: String?
        public let input: Input
        /// The table's output space: "sRGB" (display, gamma-encoded).
        public let output: String
        /// Where it comes from: for films, the credit the licence asks for (CC BY-SA 4.0).
        public let attribution: String
        /// Standard only: stops of exposure, over the film engine's linear decode with no DR
        /// push, that put a photo where the camera's JPEG has it (median over the sample RAFs, on
        /// the brighter half of the frame; `FilmPathProbeTests`). Where film edits start.
        public let exposureConstant: Double?
        /// Linear light taken off before the log encode, times 2^(the decode's exposure): Core
        /// Image's black offset (`shadowBias`) for Standard, which scales with exposure as the
        /// old render's does. Nil (none) for films.
        public let blackOffset: Double?
        /// Points along each side of the table.
        public let size: Int
        /// The grain and halation a stock starts with when picked (all adjustable); nil: none
        /// (Standard).
        public let effects: Effects?

        public typealias Effects = FilmEffects

        public var isStandard: Bool { kind == "standard" }
        public var isSlide: Bool { !isStandard && print == nil }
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
    let encoding: Encoding
    /// The table as two `CIColorCube` tables, `size`³ RGBA floats each (alpha 1), red fastest:
    /// value = `coarse + fine / 255`. Core Image keeps a cube at 8 bits per channel, clamped to
    /// 0…1, so each holds 8 of the value's bits; trilinear lookup is linear, so the two lookups
    /// add up to the full table's to about 1/65000. Input: the log code. Output: display sRGB
    /// (encoded), mapped into 0…1 by `outputRange` (Standard's go outside it).
    let coarse: Data
    let fine: Data
    /// The table's values: `lowerBound + (upperBound − lowerBound) · v` for a cube value v. 0…1
    /// unless the file holds values outside it.
    public let outputRange: ClosedRange<Float>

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
              input.maxStops > input.minStops, Self.sizes.contains(header.size),
              header.blackOffset.map({ $0.isFinite && $0 >= 0 }) ?? true,
              header.exposureConstant.map({ $0.isFinite && abs($0) < 8 }) ?? true else {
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
        var lo: Float = 0, hi: Float = 1
        for i in 0..<(cells * 4) where i % 4 != 3 {
            guard rgba[i].isFinite else { throw LoadError.badTable }
            lo = min(lo, rgba[i])
            hi = max(hi, rgba[i])
        }
        var fine = rgba
        for i in 0..<(cells * 4) where i % 4 != 3 {
            let level = (rgba[i] - lo) / (hi - lo) * 255, whole = level.rounded(.down)
            rgba[i] = whole / 255
            fine[i] = level - whole
        }
        self.header = header
        encoding = Encoding(input)
        outputRange = lo...hi
        coarse = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        self.fine = fine.withUnsafeBufferPointer { Data(buffer: $0) }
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

    /// Display sRGB (encoded) for scene-linear sRGB light from a decode at `exposure` (nil: no
    /// black offset, the table alone), with `contrast`, mixed with `standard` by `amount` (as
    /// `render(_:amount:standard:…)` does): the reference for what the GPU does (black offset,
    /// log encode, contrast, then trilinear lookup).
    public func render(linear: SIMD3<Float>, amount: Double = 1, standard: FilmStock? = nil, exposure: Double? = nil,
                       contrast: Double = 0, tone: FilmTone = FilmTone()) -> SIMD3<Float> {
        let mine = alone(linear: linear, exposure: exposure, contrast: contrast, tone: tone)
        let k = Float(min(max(amount, 0), 1))
        guard let standard, standard.id != id, k < 0.999 else { return mine }
        return standard.alone(linear: linear, exposure: exposure, contrast: contrast, tone: tone) * (1 - k) + mine * k
    }

    /// This stock's table alone (`render(linear:…)`, unmixed).
    private func alone(linear: SIMD3<Float>, exposure: Double?, contrast: Double, tone: FilmTone) -> SIMD3<Float> {
        let input = header.input, black = Float(blackOffset(exposure))
        let (scale, bias) = codeStep(contrast: contrast, tone: tone)
        func code(_ v: Float) -> Float { Float(scale * input.code(Double(v - black)) + bias) }
        return lookup(SIMD3(code(linear.x), code(linear.y), code(linear.z)))
    }

    /// The affine step on the log codes, `code × scale + bias`: a refined stock's film tone
    /// Contrast about its pivot, then the photo's Contrast about mid-grey.
    func codeStep(contrast: Double, tone: FilmTone) -> (scale: Double, bias: Double) {
        let input = header.input, span = input.maxStops - input.minStops, mid = -input.minStops / span
        let k = 1 + FilmTuning.contrastStrength * contrast.clamped(to: -1...1)
        let (a, p) = tone.codeStep(span: span, mid: mid)
        return (k * a, k * p * (1 - a) + mid * (1 - k))
    }

    /// The linear light taken off before the log encode for a decode at `exposure`.
    func blackOffset(_ exposure: Double?) -> Double {
        guard let k = header.blackOffset, let exposure else { return 0 }
        return k * pow(2, exposure)
    }

    /// Trilinear lookup of a code triple (each 0…1).
    public func lookup(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let n = size
        let p = simd_clamp(c, .zero, SIMD3(repeating: 1)) * Float(n - 1)
        let i = SIMD3<Int>(min(Int(p.x), n - 2), min(Int(p.y), n - 2), min(Int(p.z), n - 2))
        let t = p - SIMD3<Float>(Float(i.x), Float(i.y), Float(i.z))
        func interpolate(_ table: Data) -> SIMD3<Float> {
            table.withUnsafeBytes { raw in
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
        let v = interpolate(coarse) + interpolate(fine) / 255
        return outputRange.lowerBound + (outputRange.upperBound - outputRange.lowerBound) * v
    }
}

// MARK: Rendering

extension FilmStock {
    /// The log encoding for `CIColorCurves`, applied in extended sRGB: samples over sRGB-encoded
    /// light (dense near black, where the log is steep) from 0 to the top of the stock's range,
    /// each the code.
    struct Encoding: Sendable {
        static let count = 8192
        /// The samples as `CIColorCurves` data, built once.
        let curve: Data
        let domain: Double

        init(_ input: Header.Input) {
            domain = SRGB.encode(input.middleGrey * pow(2, input.maxStops))
            let samples = EditRenderer.curveSamples(count: Self.count, domain: domain) { input.code(SRGB.decode($0)) }
            curve = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        }
    }

    /// Scene-linear light (the film engine's decode, made at `exposure`, the edit's total) through
    /// the stock, mixed with `standard` by `amount` (Intensity; 1 = this stock alone): the
    /// picture, in the working space. `exposure` nil: no black offset (the tables alone).
    ///
    /// From the log codes to the end the values are numbers in extended sRGB, not light: the
    /// curve's output is taken out of the working space as such, the tables applied with no
    /// colour matching, and the result brought back as display sRGB. Standard sees the light
    /// with its own input (mid-grey, black offset); stocks whose inputs match share their codes.
    /// The two are mixed as their values are: exactly what one table faded toward the other
    /// would give, without rebuilding it while Intensity is dragged.
    ///
    /// `contrast` (−1…1): stops from mid-grey × (1 + 0.6·c) (`FilmTuning.contrastStrength`),
    /// steepening or flattening the stock's curve: on the log codes, an affine step about
    /// mid-grey's code.
    ///
    /// `tone`: a refined stock's film tone (faded by the photo's Intensity), whose Contrast turns
    /// the codes about its pivot first; on Standard's codes too when mixed with it.
    public func render(_ linear: CIImage, amount: Double = 1, standard: FilmStock? = nil,
                       exposure: Double? = nil, contrast: Double = 0, tone: FilmTone = FilmTone()) -> CIImage {
        let e = linear.extent
        let mine = codes(linear, exposure: exposure, contrast: contrast, tone: tone)
        let k = min(max(amount, 0), 1)
        var picture: CIImage?
        if let standard, standard.id != id, k < 0.999 {
            let same = standard.header.input == header.input && standard.blackOffset(exposure) == blackOffset(exposure)
            let base = (same ? mine : standard.codes(linear, exposure: exposure, contrast: contrast, tone: tone)).map(standard.table)
            picture = k <= 0.001 ? base : base.flatMap { b in mine.map { EditRenderer.weightedSum(b, 1 - k, table($0), k) } } ?? base
        } else {
            picture = mine.map(table)
        }
        // Never untoned light as a picture: if this stock's step failed, Standard's, if it can.
        if picture == nil, let standard, standard.id != id {
            picture = standard.codes(linear, exposure: exposure, contrast: contrast, tone: tone).map(standard.table)
        }
        guard let out = picture?.matchedToWorkingSpace(from: SRGB.extended)?.cropped(to: e) else {
            StockLibrary.log.error("Film stock \(self.id, privacy: .public) couldn't render; showing the linear decode")
            return linear
        }
        return out
    }

    /// Linear light as this stock's input codes, as extended-sRGB numbers (not light).
    private func codes(_ linear: CIImage, exposure: Double?, contrast: Double, tone: FilmTone) -> CIImage? {
        let e = linear.extent
        let black = blackOffset(exposure)
        let light = black > 0 ? EditRenderer.channelMatrix(linear, scale: SIMD3(repeating: 1), bias: SIMD3(repeating: -black)) : linear
        guard let codes = EditRenderer.applyCurve(encoding.curve, to: light, domain: encoding.domain, colorSpace: SRGB.extended)
            .matchedFromWorkingSpace(to: SRGB.extended) else { return nil }
        let (scale, bias) = codeStep(contrast: contrast, tone: tone)
        guard abs(scale - 1) > 0.0001 || abs(bias) > 0.0001 else { return codes.cropped(to: e) }
        return EditRenderer.channelMatrix(codes, scale: SIMD3(repeating: scale), bias: SIMD3(repeating: bias)).cropped(to: e)
    }

    /// The table on log codes (numbers, not light): display sRGB values.
    private func table(_ codes: CIImage) -> CIImage {
        func lookup(_ data: Data) -> CIImage {
            let f = CIFilter.colorCube()
            f.inputImage = codes
            f.cubeDimension = Float(size)
            f.cubeData = data
            return f.outputImage ?? codes
        }
        let lo = Double(outputRange.lowerBound), span = Double(outputRange.upperBound) - lo
        return EditRenderer.weightedSum(lookup(coarse), span, lookup(fine), span / 255, bias: lo)
    }
}

/// The grain, its size and halation a stock starts a photo with (each adjustable): a built-in
/// stock's header's, or a refined stock's own (`StockVersion.effects`).
public struct FilmEffects: Codable, Equatable, Sendable {
    public var grain: Double
    public var grainSize: Double
    public var halation: Double

    /// None: no grain or halation, the default size.
    public static let none = FilmEffects(grain: 0, grainSize: EditSettings.defaultGrainSize, halation: 0)

    /// Each 0…1 (not a number: none, or the default size).
    public init(grain: Double, grainSize: Double, halation: Double) {
        (self.grain, self.grainSize, self.halation) = (grain, grainSize, halation)
        self = clamped
    }

    private enum CodingKeys: String, CodingKey { case grain, grainSize, halation }

    /// Brought into range as read: a stock's header or a synced version can't break the render.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(grain: try c.decode(Double.self, forKey: .grain), grainSize: try c.decode(Double.self, forKey: .grainSize),
                  halation: try c.decode(Double.self, forKey: .halation))
    }

    /// Each 0…1 (not a number: none, or the default size).
    public var clamped: FilmEffects {
        var e = self
        func c(_ v: Double, _ fallback: Double) -> Double { v.isFinite ? v.clamped(to: 0...1) : fallback }
        (e.grain, e.grainSize, e.halation) = (c(grain, 0), c(grainSize, EditSettings.defaultGrainSize), c(halation, 0))
        return e
    }
}

extension EditSettings {
    /// Grain, its size and halation as a stock starts them (nil: none).
    public mutating func startEffects(_ effects: FilmEffects?) {
        let e = effects ?? .none
        (grain, grainSize, halation) = (e.grain, e.grainSize, e.halation)
    }
}

/// The stocks shipped with the app, loaded once: Standard (shown as Neutral) first, then its
/// variations (Classic), then the films by name.
public enum StockLibrary {
    /// Standard: Core Image's render, named Neutral in the picker. The id stays "standard", as
    /// saved edits have it.
    public static let standardID = "standard"
    /// What a new edit opens on (owner, Dec 2): Classic, a tasteful default over Neutral, the
    /// plain base that Intensity and imported tables fade toward. Neutral if Classic is missing.
    public static var defaultID: String { stock("classic") != nil ? "classic" : standardID }
    /// Intensity a new edit starts at (kept when the stock is changed, so every stock is first
    /// seen at it).
    public static let defaultAmount = 0.7

    /// Loaded on first use (the editor warms it off the main thread). A stock that doesn't load
    /// is left out and logged; Standard missing is a build error (`StockTests`).
    public static let all: [FilmStock] = {
        let stocks = files.compactMap { url -> FilmStock? in
            do { return try FilmStock(contentsOf: url) } catch {
                log.error("Film stock \(url.lastPathComponent, privacy: .public) didn't load: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
        // Standard itself, then the other Core Image stocks, then films; by name within each.
        let rank = { (s: FilmStock) in s.id == standardID ? 0 : s.header.isStandard ? 1 : 2 }
        return stocks.sorted { a, b in rank(a) != rank(b) ? rank(a) < rank(b) : a.name < b.name }
    }()

    /// The bundled stock files.
    static var files: [URL] { Bundle.module.urls(forResourcesWithExtension: "stock", subdirectory: "Stocks") ?? [] }

    private static let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

    public static func stock(_ id: String) -> FilmStock? { byID[id] }

    public static let standard: FilmStock? = stock(standardID)

    /// Where film edits start, before the frame's DR stops: Standard's exposure constant.
    public static var startExposure: Double { standard?.header.exposureConstant ?? 0 }

    /// Standard's brightest output (display sRGB, encoded; over 1: headroom), where an imported
    /// table's shoulder meets white.
    static let standardWhite: Double = standard.map { Double($0.lookup(SIMD3(repeating: 1)).y) } ?? 1

    static let log = Logger(subsystem: "LightsmithKit", category: "FilmStock")
}

/// One choice in the stock picker: a bundled stock, a refined stock's version (the Refinery's,
/// `RefinedStocks`), or a custom stock (an imported `.cube` table after Standard, kept in
/// `EditSettings.look`).
public enum StockChoice: Hashable, Identifiable, Sendable {
    case stock(String)
    /// A refined stock's version, by its id (`StockVersion.id`).
    case refined(String)
    case custom(CustomLookRef)

    public var id: String {
        switch self {
        case .stock(let id): return id
        case .refined(let version): return RefinedStocks.stockID(forVersion: version)
        case .custom(let ref): return "custom:" + ref.id
        }
    }

    /// What `s` has chosen.
    public init(_ s: EditSettings) {
        if let ref = s.look {
            self = .custom(ref)
        } else if let version = s.refinedVersion {
            self = .refined(version)
        } else {
            self = .stock(s.stock)
        }
    }

    /// `s` on this choice, its other settings kept (Intensity too, so choices compare at the same
    /// strength, except that a refined stock starts at full: its base's own Intensity is part of
    /// it); grain and halation start at the stock's own (a refined stock's, else its base's; none on
    /// Standard and custom stocks: `FilmStock.Header.effects`), unless it's the choice `s`
    /// already has.
    public func applied(to s: EditSettings) -> EditSettings {
        guard StockChoice(s) != self else { return s }
        var s = s
        let wasRefined = s.refinedVersion != nil
        switch self {
        case .stock(let id):
            s.stock = id
            s.look = nil
        case .refined(let version):
            s.stock = RefinedStocks.stockID(forVersion: version)
            s.look = nil
            if !wasRefined { s.stockAmount = defaultIntensity }
        case .custom(let ref):
            s.stock = StockLibrary.standardID
            s.look = ref
        }
        let effects: FilmEffects? = {
            switch self {
            case .stock(let id): return StockLibrary.stock(id)?.header.effects
            case .refined(let version): return RefinedStocks.shared.version(version)?.startingEffects
            case .custom: return nil
            }
        }()
        s.startEffects(effects)
        return s
    }

    /// Intensity's setting for this choice: the stock's mix with Standard (a refined stock's
    /// whole look), or the imported table's amount. Nil for Standard (nothing to mix).
    public var intensity: WritableKeyPath<EditSettings, Double>? {
        switch self {
        case .stock(let id): return id == StockLibrary.standardID ? nil : \.stockAmount
        case .refined: return \.stockAmount
        case .custom: return \.lookAmount
        }
    }

    /// Its name: the stock's ("Neutral" for Standard), the refined stock's, or the imported
    /// table's; nil for a stock or refined version this device doesn't have.
    public var name: String? {
        switch self {
        case .stock(let id): return StockLibrary.stock(id)?.name
        case .refined(let version): return RefinedStocks.shared.name(ofVersion: version)
        case .custom(let ref): return ref.name
        }
    }

    /// Where Intensity starts, and what double-clicking it goes back to.
    public var defaultIntensity: Double {
        if case .stock = self { return StockLibrary.defaultAmount }
        return 1
    }
}
