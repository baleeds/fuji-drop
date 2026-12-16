import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// The sRGB transfer function (with its linear toe), for the editor's encoded-domain curves.
public enum SRGB {
    public static func encode(_ x: Double) -> Double {
        x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
    }

    /// A linear colour encoded, negatives clamped to 0.
    public static func encode(_ linear: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(encode(max(linear.x, 0)), encode(max(linear.y, 0)), encode(max(linear.z, 0)))
    }

    public static func decode(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    /// Rec.709 luma (also the luminance of linear sRGB).
    public static func luma(_ r: Double, _ g: Double, _ b: Double) -> Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// CIE L*a*b* (D65) of an encoded sRGB colour (each 0…1).
    public static func lab(_ r: Double, _ g: Double, _ b: Double) -> SIMD3<Double> {
        let (lr, lg, lb) = (decode(r), decode(g), decode(b))
        let x = (0.4124 * lr + 0.3576 * lg + 0.1805 * lb) / 0.95047
        let y = luma(lr, lg, lb)
        let z = (0.0193 * lr + 0.1192 * lg + 0.9505 * lb) / 1.08883
        func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
        let (fx, fy, fz) = (f(x), f(y), f(z))
        return SIMD3(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    public static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    public static let extended = CGColorSpace(name: CGColorSpace.extendedSRGB)!
}

extension CGRect {
    /// This rect, normalized (0…1, top-left origin), in pixels of `extent` (Core Image's
    /// bottom-left origin).
    public func denormalized(in extent: CGRect) -> CGRect {
        CGRect(x: extent.minX + minX * extent.width, y: extent.minY + (1 - maxY) * extent.height,
               width: width * extent.width, height: height * extent.height)
    }

    /// The inverse of `denormalized(in:)`.
    public func normalized(in extent: CGRect) -> CGRect {
        CGRect(x: (minX - extent.minX) / extent.width, y: 1 - (maxY - extent.minY) / extent.height,
               width: width / extent.width, height: height / extent.height)
    }
}

extension EditRenderer.Source {
    /// The decode scale that gives a long edge of `pixels`.
    public func scale(forLongEdge pixels: Double) -> Double {
        pixels / max(size.width, size.height)
    }

    /// Whether an analysis' decode (`EditAnalysis.decodeLongEdge`) is too small for our noise
    /// reduction and RAW Sharpening (`LibRawBacking.detail`, a RAF on LibRaw at half size or less),
    /// so a change to those alone measures the same: it isn't measured again for them.
    public var analysisSkipsDetail: Bool {
        LibRawBacking.uses(url) && scale(forLongEdge: EditAnalysis.decodeLongEdge) <= LibRawBacking.fullDetailScale
    }

    /// A preview's long edge while zoomed in: just over the size where a decode gets our noise
    /// reduction and RAW Sharpening (`LibRawBacking.fullDetailScale`), in steps of 256 px, so
    /// what shows enlarged until the sharp area comes looks like it, only softer. Never under
    /// `EditAnalysis.decodeLongEdge` or over full size.
    public var zoomedPreviewLongEdge: Double {
        let full = Double(max(size.width, size.height))
        let edge = ((full * LibRawBacking.fullDetailScale + 1) / 256).rounded(.up) * 256
        return min(max(edge, EditAnalysis.decodeLongEdge), full)
    }
}

extension EditRenderer {
    /// `f` sampled `count` times over 0…`domain`, as grey RGB triplets for `CIColorCurves`.
    static func curveSamples(count: Int = 1024, domain: Double = ToneCurve.maxValue, _ f: (Double) -> Double) -> [Float] {
        [Float](unsafeUninitializedCapacity: count * 3) { buffer, initialized in
            for i in 0..<count {
                let v = Float(f(Double(i) / Double(count - 1) * domain))
                buffer[i * 3] = v
                buffer[i * 3 + 1] = v
                buffer[i * 3 + 2] = v
            }
            initialized = count * 3
        }
    }

    /// Per-channel curve; by default over sRGB-encoded 0…`ToneCurve.maxValue` (extended range).
    static func applyCurve(_ samples: [Float], to image: CIImage, domain: Double = ToneCurve.maxValue,
                           colorSpace: CGColorSpace = SRGB.extended) -> CIImage {
        applyCurve(samples.withUnsafeBufferPointer { Data(buffer: $0) }, to: image, domain: domain, colorSpace: colorSpace)
    }

    /// As above, with the samples already as `CIColorCurves` data (built once, for curves used
    /// every frame).
    static func applyCurve(_ data: Data, to image: CIImage, domain: Double, colorSpace: CGColorSpace) -> CIImage {
        let f = CIFilter.colorCurves()
        f.inputImage = image
        f.curvesData = data
        f.curvesDomain = CIVector(x: 0, y: CGFloat(domain))
        f.colorSpace = colorSpace
        return f.outputImage ?? image
    }

    /// Every channel set to the weighted sum of the three (`weights`; by default Rec. 709 luma).
    static func grey(_ image: CIImage, weights w: SIMD3<Double> = SIMD3(0.2126, 0.7152, 0.0722)) -> CIImage {
        let v = CIVector(x: w.x, y: w.y, z: w.z, w: 0)
        return image.applyingFilter("CIColorMatrix", parameters: ["inputRVector": v, "inputGVector": v, "inputBVector": v])
    }

    /// A mask grown (`radius` > 0) or shrunk (< 0) by |`radius`| pixels, at its own extent (outside
    /// it counts as more of its edge).
    static func morphed(_ mask: CIImage, by radius: Double) -> CIImage {
        mask.clampedToExtent()
            .applyingFilter(radius > 0 ? "CIMorphologyMaximum" : "CIMorphologyMinimum", parameters: [kCIInputRadiusKey: abs(radius)])
            .cropped(to: mask.extent)
    }

    /// out = in · scale + bias, per channel (alpha kept).
    static func channelMatrix(_ image: CIImage, scale s: SIMD3<Double>, bias b: SIMD3<Double> = .zero) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: s.x, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: s.y, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: s.z, w: 0),
            "inputBiasVector": CIVector(x: b.x, y: b.y, z: b.z, w: 0),
        ])
    }

    /// a · wa + b · wb + bias, per channel, alpha 1 over `a`'s extent: mixing pictures (Intensity)
    /// or adding table lookups, on whatever the values are.
    static func weightedSum(_ a: CIImage, _ wa: Double, _ b: CIImage, _ wb: Double, bias: Double = 0) -> CIImage {
        let e = a.extent
        return channelMatrix(a, scale: SIMD3(repeating: wa), bias: SIMD3(repeating: bias))
            .applyingFilter("CIAdditionCompositing", parameters: [
                kCIInputBackgroundImageKey: channelMatrix(b, scale: SIMD3(repeating: wb)),
            ]).cropped(to: e).settingAlphaOne(in: e)
    }

    /// `image`'s mean over its extent, its red, green and blue averaged (a mask's: the share
    /// of it covered, 0…1).
    static func mean(_ image: CIImage) -> Double {
        var px = [Float](repeating: 0, count: 4)
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        context.render(average, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        return Double(px[0] + px[1] + px[2]) / 3
    }

    /// `image` rendered over `bounds` as interleaved RGBA floats (row 0 at the top).
    static func rgbaFloats(_ image: CIImage, bounds: CGRect, colorSpace: CGColorSpace?) -> [Float] {
        let w = Int(bounds.width), h = Int(bounds.height)
        var px = [Float](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &px, rowBytes: w * 16, bounds: bounds, format: .RGBAf, colorSpace: colorSpace)
        return px
    }

    /// An RGBA8 picture's bytes (row stride `cg.bytesPerRow`), e.g. from `createCGImage(format: .RGBA8)`.
    static func rgba8Bytes(_ cg: CGImage) -> UnsafeBufferPointer<UInt8>? {
        guard cg.bitsPerPixel == 32, let data = cg.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return nil }
        return UnsafeBufferPointer(start: ptr, count: cg.bytesPerRow * cg.height)
    }

    /// A one-channel (luminance) float image in memory, row 0 at the top: for masks and maps.
    static func lumaImage(_ values: [Float], width w: Int, height h: Int) -> CIImage {
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .Lf, colorSpace: nil)
    }

    /// A mask (0…1 per pixel, rows top first) as an 8-bit one-channel image: what masks are kept
    /// as (`docs/MASKS-PLAN.md`), a quarter of `lumaImage`'s memory; a level is 1/255 of a blend.
    static func maskImage(_ values: [Float], width w: Int, height h: Int) -> CIImage {
        var bytes = Data(count: values.count)
        bytes.withUnsafeMutableBytes { out in
            for i in values.indices { out[i] = maskLevel(values[i]) }
        }
        return maskImage(bytes, width: w, height: h)
    }

    /// 8-bit mask levels (rows top first) as a one-channel image.
    static func maskImage(_ bytes: Data, width w: Int, height h: Int) -> CIImage {
        CIImage(bitmapData: bytes, bytesPerRow: w, size: CGSize(width: w, height: h), format: .L8, colorSpace: nil)
    }

    /// A mask value 0…1 as its 8-bit level: how every mask is kept and saved.
    static func maskLevel(_ value: Float) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }
}

/// A mask region's mid-tone in `EditMasks`' fixed decode (Apple's render), the pivot for its
/// Contrast (`EditRenderer.filmMidtone`).
public struct RegionTones: Sendable {
    /// Median sRGB-encoded luminance, kept within 0.1…0.9 (0.45 when empty).
    public let midtone: Double

    static let empty = RegionTones(lumas: [], weights: [])

    /// Tones already measured (a saved measurement, `MeasurementSnapshot`).
    init(midtone: Double) { self.midtone = midtone }

    /// `lumas` (sRGB-encoded) of the region's pixels; `weights` how much each is in it (empty:
    /// all 1). The median counts pixels at least half in.
    init(lumas: [Float], weights: [Float]) {
        var inside: [Float] = []
        for (i, luma) in lumas.enumerated() where (weights.isEmpty ? 1 : weights[i]) > 0.5 { inside.append(luma) }
        midtone = inside.isEmpty ? 0.45 : min(max(Double(percentile(inside, 0.5)), 0.1), 0.9)
    }
}

/// 0 below `a`, 1 above `b`, linear between.
func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double { min(max((x - a) / (b - a), 0), 1) }
func ramp(_ x: Float, _ a: Float, _ b: Float) -> Float { min(max((x - a) / (b - a), 0), 1) }
/// `ramp`, eased: 0 below `a`, 1 above `b`, smooth between (smoothstep).
func smoothstep(_ x: Double, _ a: Double, _ b: Double) -> Double {
    let t = ramp(x, a, b)
    return t * t * (3 - 2 * t)
}

/// The value at `fraction` (0…1) of `values` in ascending order, without sorting them all
/// (quickselect, average O(n)).
func percentile(_ values: [Float], _ fraction: Double) -> Float {
    guard !values.isEmpty else { return 0 }
    var a = values
    let k = min(a.count - 1, max(0, Int(Double(a.count) * fraction)))
    var lo = 0, hi = a.count - 1
    while lo < hi {
        let pivot = a[(lo + hi) / 2]
        var i = lo, j = hi
        while i <= j {
            while a[i] < pivot { i += 1 }
            while a[j] > pivot { j -= 1 }
            if i <= j {
                a.swapAt(i, j)
                i += 1
                j -= 1
            }
        }
        if k <= j { hi = j } else if k >= i { lo = i } else { break }
    }
    return a[k]
}

/// The value at `q` (0…1) of `values` weighted by `weights` (values with no weight left out).
func weightedPercentile(_ values: [Double], _ weights: [Double], _ q: Double) -> Double {
    let pairs = zip(values, weights).filter { $0.1 > 1e-6 }.sorted { $0.0 < $1.0 }
    let total = pairs.reduce(0) { $0 + $1.1 }
    var acc = 0.0
    for (v, w) in pairs {
        acc += w
        if acc >= q * total { return v }
    }
    return pairs.last?.0 ?? 0
}

extension Comparable {
    /// The value held within `limits`.
    public func clamped(to limits: ClosedRange<Self>) -> Self { min(max(self, limits.lowerBound), limits.upperBound) }
}

extension ClosedRange where Bound == Double {
    /// Where `v` lies across the range, 0…1 (0 for an empty range): a slider's fill or marker.
    public func fraction(of v: Double) -> Double {
        let span = upperBound - lowerBound
        return span > 0 ? ((v - lowerBound) / span).clamped(to: 0...1) : 0
    }
}

/// What a slider's bar shows under its value: only colour settings in colour (Temperature blue to
/// amber, Tint green to magenta, Saturation grey to vivid, a mask's Hue red to yellow); every
/// other a capped grey, lighter toward the way the picture brightens (`reversed` the other way,
/// as Dehaze). Never black or white: it shows a direction, not the result.
public enum SliderTrack: Sendable, CaseIterable, Hashable {
    case plain, reversed, temperature, tint, saturation, hue

    /// The bar's colours, left to right, as encoded sRGB.
    public var stops: [SIMD3<Double>] {
        let grey = [SIMD3(0x55, 0x55, 0x55), SIMD3(0x99, 0x99, 0x99)]
        let hex: [SIMD3<Int>]
        switch self {
        case .plain: hex = grey
        case .reversed: hex = grey.reversed()
        case .temperature: hex = [SIMD3(0x3F, 0x78, 0xD0), SIMD3(0xB8, 0xB8, 0xB8), SIMD3(0xE1, 0xA2, 0x3A)]
        case .tint: hex = [SIMD3(0x3F, 0xAE, 0x5A), SIMD3(0xB8, 0xB8, 0xB8), SIMD3(0xC0, 0x50, 0xB8)]
        case .saturation: hex = [SIMD3(0x80, 0x80, 0x80), SIMD3(0xA6, 0x7D, 0x6A), SIMD3(0xE8, 0x56, 0x2E)]
        case .hue: hex = [SIMD3(0xD0, 0x50, 0x3A), SIMD3(0xB8, 0xB8, 0xB8), SIMD3(0xD8, 0xC2, 0x3A)]
        }
        return hex.map { SIMD3<Double>($0) / 255 }
    }
}

/// A slider dragged from anywhere on its row, never jumping to the press: the value it had, moved
/// by how far the pointer has gone, `width` points being the whole range at `speed` 1 (a change
/// of speed carries on from where the value is). The Mac's Option-drag is speed 0.2; on the
/// phone, half speed once the finger has gone well down from the row (`speed(forDistance:)`).
public struct ScrubDrag: Sendable, Equatable {
    public private(set) var value: Double, x: Double, speed: Double

    public init(value: Double, x: Double, speed: Double = 1) { (self.value, self.x, self.speed) = (value, x, speed) }

    public mutating func value(at x: Double, speed: Double = 1, current: Double, width: Double,
                               range: ClosedRange<Double>) -> Double {
        if speed != self.speed { self = ScrubDrag(value: current, x: x, speed: speed) }
        let span = range.upperBound - range.lowerBound
        return (value + (x - self.x) / max(width, 1) * span * speed).clamped(to: range)
    }

    /// The speed for a finger `distance` points below where it pressed (negative: above): half
    /// once it's 90 points down, else full.
    public static func speed(forDistance distance: Double) -> Double { distance >= 90 ? 0.5 : 1 }
}
