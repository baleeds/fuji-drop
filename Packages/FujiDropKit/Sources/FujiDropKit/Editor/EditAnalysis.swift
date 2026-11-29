import Accelerate
import CoreImage
import Foundation
import simd

/// Measurements of a photo that smart contrast, dehaze and local highlights/shadows depend on,
/// taken from a small decode (`longEdge` px) with the edit's exposure and white balance.
///
/// Always measured at the same size, whatever is being rendered, so the 1500 px preview, a
/// zoomed-in region and the 16 MP output use identical maps and curves: no preview/final
/// mismatch. The maps are small and laid over the full image with edge-preserving upsampling
/// (guided by the image itself), which keeps their soft transitions from bleeding over edges.
public struct EditAnalysis: @unchecked Sendable {
    /// Size of the maps and histogram.
    public static let longEdge = 512.0
    /// Size of the decode they're measured from. The editor's preview decodes at this size too,
    /// so it can measure from its own decode instead of decoding again.
    public static let decodeLongEdge = 1500.0

    /// Luminance histogram, 1024 bins over sRGB-encoded 0…`ToneCurve.maxValue`, summing to 1.
    public let histogram: [Double]
    /// Atmospheric light (linear RGB): the colour of the haze.
    public let airlight: SIMD3<Double>
    /// The brightest linear value (99.95th percentile of each pixel's brightest channel): where
    /// the exposure shoulder meets white.
    public let peak: Double
    /// Haze map: per-pixel min over channels of colour / airlight, eroded. 1 = all haze.
    public let darkChannel: CIImage
    /// Local brightness: linear luminance blurred in the log domain (a "base layer").
    public let base: CIImage
    /// The decode settings it was measured with.
    let exposure: Double, temperature: Double?, tint: Double?
    /// People and skin, attached when the People tool is used (measured separately: it doesn't
    /// depend on exposure or white balance).
    public var people: PeopleMask?

    func matches(_ s: EditSettings) -> Bool {
        exposure == s.baseExposure + s.exposure && temperature == s.temperature && tint == s.tint
    }

    /// Whether `settings` uses anything that needs an analysis.
    public static func isNeeded(for s: EditSettings) -> Bool {
        s.smartContrast > 0.001 || abs(s.dehaze) > 0.001 || s.exposure > 0.001 || s.usesPeople
            || (s.usesLocalTone && (abs(s.highlights) > 0.001 || abs(s.shadows) > 0.001))
    }

    /// Decodes at `decodeLongEdge` and measures.
    public static func analyze(_ source: EditRenderer.Source, settings s: EditSettings) throws -> EditAnalysis {
        let scale = decodeLongEdge / max(source.size.width, source.size.height)
        return analyze(decoded: try EditRenderer.decode(source, settings: s, scale: scale), settings: s)
    }

    /// Measures a decode made with `s`'s exposure and white balance at `decodeLongEdge`.
    public static func analyze(decoded full: CIImage, settings s: EditSettings) -> EditAnalysis {
        var laps = Laps()
        let k = longEdge / max(full.extent.width, full.extent.height)
        let decoded = full.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        let extent = decoded.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        var rgba = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(decoded, toBitmap: &rgba, rowBytes: w * 16, bounds: extent, format: .RGBAf,
                                    colorSpace: EditRenderer.linearSRGB)
        laps.lap("decode+render")
        let n = w * h
        var lum = [Float](repeating: 0, count: n), dark = [Float](repeating: 0, count: n)
        var histogram = [Double](repeating: 0, count: 1024)
        let top = ToneCurve.maxValue
        for i in 0..<n {
            let r = max(rgba[i * 4], 0), g = max(rgba[i * 4 + 1], 0), b = max(rgba[i * 4 + 2], 0)
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            lum[i] = y
            dark[i] = min(r, g, b)
            let v = Self.encode(Double(y))
            histogram[min(1023, max(0, Int(v / top * 1023)))] += 1
        }
        histogram = histogram.map { $0 / Double(max(n, 1)) }
        var brightest = (0..<n).map { max(rgba[$0 * 4], rgba[$0 * 4 + 1], rgba[$0 * 4 + 2]) }
        brightest.sort()
        let peak = Double(brightest[min(n - 1, n * 9995 / 10000)])

        laps.lap("lum/hist")
        // Atmospheric light: the brightest 0.1 % of the eroded dark channel (haze is bright and
        // colourless there), averaged in the original colours.
        let radius = max(2, Int((Double(max(w, h)) * 0.012).rounded()))
        let eroded = erode(dark, width: w, height: h, radius: radius)
        let count = max(1, n / 1000)
        let threshold = eroded.sorted(by: >)[min(n - 1, count - 1)]
        var sum = SIMD3<Double>(repeating: 0)
        var picked = 0.0
        for i in 0..<n where eroded[i] >= threshold {
            sum += SIMD3(Double(rgba[i * 4]), Double(rgba[i * 4 + 1]), Double(rgba[i * 4 + 2]))
            picked += 1
        }
        let airlight = simd_max(sum / max(picked, 1), SIMD3(repeating: 0.05))

        laps.lap("airlight")
        // Haze map on colour normalised by the airlight.
        var normDark = [Float](repeating: 0, count: n)
        let a = SIMD3<Float>(Float(airlight.x), Float(airlight.y), Float(airlight.z))
        for i in 0..<n {
            normDark[i] = min(max(rgba[i * 4], 0) / a.x, max(rgba[i * 4 + 1], 0) / a.y, max(rgba[i * 4 + 2], 0) / a.z, 1)
        }
        let hazeMap = erode(normDark, width: w, height: h, radius: radius)

        laps.lap("haze map")
        // Base layer: log luminance smoothed by a self-guided filter (~2.5 % of the long edge),
        // which flattens texture but stops at edges, so local tone doesn't halo round them.
        var logLum = lum.map { log(max($0, 1e-4)) }
        logLum = guidedSmooth(logLum, width: w, height: h, radius: max(2, Int(Double(max(w, h)) * 0.025)), epsilon: 0.06)
        let baseLum = logLum.map { exp($0) }
        laps.lap("base")
        if ProcessInfo.processInfo.environment["EDIT_TIMING"] != nil { print(laps.lines.joined(separator: ", ")) }

        return EditAnalysis(histogram: histogram, airlight: airlight, peak: peak,
                            darkChannel: greyImage(hazeMap, width: w, height: h),
                            base: greyImage(baseLum, width: w, height: h),
                            exposure: s.baseExposure + s.exposure, temperature: s.temperature, tint: s.tint)
    }

    static func encode(_ x: Double) -> Double {
        x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
    }

    static func decode(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    // MARK: Planar helpers (Accelerate)

    /// Minimum over a (2r+1)² square.
    static func erode(_ src: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        var out = [Float](repeating: 0, count: src.count)
        var input = src
        input.withUnsafeMutableBufferPointer { sp in
            out.withUnsafeMutableBufferPointer { dp in
                var s = vImage_Buffer(data: sp.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var d = vImage_Buffer(data: dp.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                _ = vImageMin_PlanarF(&s, &d, nil, 0, 0, vImagePixelCount(2 * r + 1), vImagePixelCount(2 * r + 1),
                                      vImage_Flags(kvImageEdgeExtend))
            }
        }
        return out
    }

    /// Self-guided filter (He et al.): edge-preserving smoothing. `epsilon` is the variance
    /// (here of log luminance) below which detail is flattened; stronger edges survive.
    static func guidedSmooth(_ p: [Float], width w: Int, height h: Int, radius r: Int, epsilon: Float) -> [Float] {
        let meanP = boxMean(p, width: w, height: h, radius: r)
        let meanPP = boxMean(p.map { $0 * $0 }, width: w, height: h, radius: r)
        var a = [Float](repeating: 0, count: p.count), b = a
        for i in 0..<p.count {
            let variance = max(meanPP[i] - meanP[i] * meanP[i], 0)
            a[i] = variance / (variance + epsilon)
            b[i] = meanP[i] - a[i] * meanP[i]
        }
        let meanA = boxMean(a, width: w, height: h, radius: r), meanB = boxMean(b, width: w, height: h, radius: r)
        return (0..<p.count).map { meanA[$0] * p[$0] + meanB[$0] }
    }

    /// Mean over a (2r+1)² window, clamped at the borders (summed-area table).
    static func boxMean(_ v: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        var sat = [Double](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            var row = 0.0
            for x in 0..<w {
                row += Double(v[y * w + x])
                sat[(y + 1) * (w + 1) + x + 1] = sat[y * (w + 1) + x + 1] + row
            }
        }
        var out = [Float](repeating: 0, count: v.count)
        for y in 0..<h {
            let y0 = max(0, y - r), y1 = min(h, y + r + 1)
            for x in 0..<w {
                let x0 = max(0, x - r), x1 = min(w, x + r + 1)
                let sum = sat[y1 * (w + 1) + x1] - sat[y0 * (w + 1) + x1] - sat[y1 * (w + 1) + x0] + sat[y0 * (w + 1) + x0]
                out[y * w + x] = Float(sum / Double((y1 - y0) * (x1 - x0)))
            }
        }
        return out
    }

    /// Separable Gaussian blur.
    static func blur(_ src: [Float], width w: Int, height h: Int, sigma: Double) -> [Float] {
        let r = max(1, Int((sigma * 3).rounded()))
        var kernel = (-r...r).map { Float(exp(-Double($0 * $0) / (2 * sigma * sigma))) }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        var a = src, b = [Float](repeating: 0, count: src.count)
        let size = vImagePixelCount(2 * r + 1)
        a.withUnsafeMutableBufferPointer { ap in
            b.withUnsafeMutableBufferPointer { bp in
                var bufA = vImage_Buffer(data: ap.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var bufB = vImage_Buffer(data: bp.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                _ = vImageConvolve_PlanarF(&bufA, &bufB, nil, 0, 0, kernel, 1, UInt32(size), 0, vImage_Flags(kvImageEdgeExtend))
                _ = vImageConvolve_PlanarF(&bufB, &bufA, nil, 0, 0, kernel, UInt32(size), 1, 0, vImage_Flags(kvImageEdgeExtend))
            }
        }
        return a
    }

    /// A grey linear CIImage (row 0 at the top) held in memory.
    static func greyImage(_ values: [Float], width w: Int, height h: Int) -> CIImage {
        var rgba = [Float](repeating: 1, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[i * 4] = values[i]
            rgba[i * 4 + 1] = values[i]
            rgba[i * 4 + 2] = values[i]
        }
        let data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf,
                       colorSpace: EditRenderer.linearSRGB)
    }

    // MARK: Smart contrast

    /// Smart contrast at `amount` (0…1) after the global tone curve `tone`: a clip-limited
    /// histogram equalisation, so tones crowded into clusters ("globs") spread apart and sparse
    /// ranges give up room, blended with the identity. White and black stay put; above white is
    /// untouched. Samples over 0…`ToneCurve.maxValue` for `CIColorCurves`.
    public func smartContrastSamples(amount: Double, tone: ToneCurve, count: Int = 1024) -> [Float] {
        let bins = 256
        let top = ToneCurve.maxValue
        // The histogram as it is after the tone curve, over 0…1.
        var hist = [Double](repeating: 0, count: bins)
        for (i, weight) in histogram.enumerated() where weight > 0 {
            let v = tone.value(at: (Double(i) + 0.5) / Double(histogram.count) * top)
            hist[min(bins - 1, max(0, Int(v * Double(bins))))] += weight
        }
        // Smooth, then clip peaks at 2.2× the mean and give every bin a floor of 0.35× the mean,
        // which bounds the curve's slope between about 0.3 and 2.
        hist = Self.smooth(hist, sigma: 3)
        let mean = hist.reduce(0, +) / Double(bins)
        guard mean > 0 else { return ToneCurve(highlights: 0, shadows: 0, whites: 0, blacks: 0).samples(count: count) }
        let limit = 2.2 * mean
        var excess = 0.0
        hist = hist.map { v in
            if v > limit { excess += v - limit; return limit }
            return v
        }
        hist = hist.map { $0 + excess / Double(bins) + 0.35 * mean }
        var cdf = [Double](repeating: 0, count: bins + 1)
        for i in 0..<bins { cdf[i + 1] = cdf[i] + hist[i] }
        let total = cdf[bins]
        let a = min(max(amount, 0), 1) * 0.75
        var out = [Float]()
        out.reserveCapacity(count * 3)
        for k in 0..<count {
            let v = Double(k) / Double(count - 1) * top
            var y = v
            if v < 1 {
                let x = v * Double(bins), i = min(bins - 1, Int(x)), f = x - Double(i)
                let e = (cdf[i] + f * (cdf[i + 1] - cdf[i])) / total
                y = v + a * (e - v)
            }
            out += [Float(y), Float(y), Float(y)]
        }
        return out
    }

    static func smooth(_ v: [Double], sigma: Double) -> [Double] {
        let r = Int(sigma * 3)
        let k = (-r...r).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        return v.indices.map { i in
            var s = 0.0, wsum = 0.0
            for (j, kv) in k.enumerated() {
                let idx = i + j - r
                guard idx >= 0, idx < v.count else { continue }
                s += v[idx] * kv
                wsum += kv
            }
            return s / wsum
        }
    }
}
