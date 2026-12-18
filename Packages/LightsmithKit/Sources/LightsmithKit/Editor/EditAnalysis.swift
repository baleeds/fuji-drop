import Accelerate
import CoreImage
import Foundation
import simd

/// Measurements of a photo that dehaze and the local part of Highlights/Shadows depend on,
/// taken from a small decode (`longEdge` px) with the edit's exposure and white balance.
///
/// Always measured at the same size, whatever is being rendered, so the 1500 px preview, a
/// zoomed-in region and the 16 MP output use identical maps and curves: no preview/final
/// mismatch. The maps are small and laid over the full image with edge-preserving upsampling
/// (guided by the image itself), which keeps their soft transitions from bleeding over edges.
public struct EditAnalysis: @unchecked Sendable {
    /// Size of the maps.
    public static let longEdge = 512.0
    /// Size of the decode they're measured from. The editor's preview decodes at this size too,
    /// so it can measure from its own decode instead of decoding again.
    public static let decodeLongEdge = 1500.0

    /// Atmospheric light (linear RGB): the colour of the haze.
    public let airlight: SIMD3<Double>
    /// Haze map: per-pixel min over channels of colour / airlight, eroded. 1 = all haze.
    public let darkChannel: CIImage
    /// Local brightness: linear luminance blurred in the log domain (a "base layer"). Film edits
    /// use their own radius and smoothing (`FilmTuning`), as prototyped on the linear decode.
    public let base: CIImage
    /// The photo's own black: the base layer's 1st percentile, in stops from 0.18 (film edits'
    /// black protection, `FilmLight`).
    public let blackStops: Double
    /// The settings it was measured with: valid for any settings with the same decode.
    let decodedWith: EditSettings
    /// Measured from a decode our noise reduction and RAW Sharpening don't reach
    /// (`EditRenderer.Source.analysisSkipsDetail`): it fits settings that differ only in those.
    let skipsDetail: Bool

    /// Whether it can be used for `s` (measured from the same decode, or one that differs only in
    /// what didn't reach it).
    public func matches(_ s: EditSettings) -> Bool {
        guard skipsDetail, let noise = s.noise, var measured = decodedWith.noise else { return decodedWith.sameDecode(as: s) }
        // Of the noise settings, only colour noise reduction reaches such a decode.
        measured.color = noise.color
        var t = s
        t.noise = measured
        return decodedWith.sameDecode(as: t)
    }

    /// Whether `settings` uses anything that needs an analysis: Dehaze, Highlights and Shadows,
    /// and a mask's Highlights or Shadows, which measure each pixel's region from its base layer (without it,
    /// the pixel alone: the skin's texture flattens, and the look would change with whether some
    /// other slider happened to ask for the analysis).
    public static func isNeeded(for s: EditSettings) -> Bool {
        if abs(s.dehaze) > 0.001 || s.usesMaskDehaze || s.usesMaskBase { return true }
        return abs(s.highlights) > 0.001 || abs(s.shadows) > 0.001
    }

    /// Decodes at `decodeLongEdge` and measures.
    public static func analyze(_ source: EditRenderer.Source, settings s: EditSettings) throws -> EditAnalysis {
        analyze(decoded: try EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: decodeLongEdge)),
                settings: s, skipsDetail: source.analysisSkipsDetail)
    }

    /// Measures a decode made with `s`'s exposure and white balance at `decodeLongEdge`.
    /// `skipsDetail`: the decode's source's `analysisSkipsDetail`.
    public static func analyze(decoded full: CIImage, settings s: EditSettings, skipsDetail: Bool = false) -> EditAnalysis {
        let k = longEdge / max(full.extent.width, full.extent.height)
        let decoded = shrunk(full, by: k)
        let extent = decoded.extent
        let w = Int(extent.width), h = Int(extent.height)
        let rgba = EditRenderer.rgbaFloats(decoded, bounds: extent, colorSpace: EditRenderer.linearSRGB)
        let n = w * h
        var lum = [Float](repeating: 0, count: n), dark = lum
        for i in 0..<n {
            let r = max(rgba[i * 4], 0), g = max(rgba[i * 4 + 1], 0), b = max(rgba[i * 4 + 2], 0)
            let y = Float(SRGB.luma(Double(r), Double(g), Double(b)))
            lum[i] = y
            dark[i] = min(r, g, b)
        }

        // Atmospheric light: the brightest 0.1 % of the eroded dark channel (haze is bright and
        // colourless there), averaged in the original colours.
        let radius = max(2, Int((Double(max(w, h)) * 0.012).rounded()))
        let eroded = erode(dark, width: w, height: h, radius: radius)
        let threshold = percentile(eroded, 0.999)
        var sum = SIMD3<Double>(repeating: 0)
        var picked = 0.0
        for i in 0..<n where eroded[i] >= threshold {
            sum += SIMD3(Double(rgba[i * 4]), Double(rgba[i * 4 + 1]), Double(rgba[i * 4 + 2]))
            picked += 1
        }
        let airlight = simd_max(sum / max(picked, 1), SIMD3(repeating: 0.05))

        let hazeMap = Self.hazeMap(full, airlight: airlight)

        // Base layer: log luminance smoothed by a self-guided filter (`FilmTuning`: 2 % of the
        // long edge), which flattens texture but stops at edges, so local tone doesn't halo
        // round them. ε in (natural log)².
        let reach = FilmTuning.localRadius, epsilon = Float(FilmTuning.localEpsilon * M_LN2 * M_LN2)
        var logLum = lum.map { log(max($0, 1e-4)) }
        logLum = guidedSmooth(logLum, width: w, height: h, radius: max(2, Int(Double(max(w, h)) * reach)), epsilon: epsilon)
        let baseLum = logLum.map { exp($0) }
        let blackStops = Double(percentile(logLum, 0.01)) / M_LN2 - log2(0.18)

        return EditAnalysis(airlight: airlight, darkChannel: hazeMap,
                            base: EditRenderer.lumaImage(baseLum, width: w, height: h),
                            blackStops: blackStops, decodedWith: s, skipsDetail: skipsDetail)
    }

    /// The haze map: per pixel, the min over channels of colour / airlight, opened (eroded,
    /// then dilated as far) over about 1.2 % of the long edge. Measured at `decodeLongEdge`, not
    /// the other maps' 512 px: laid over the picture from 512 px, it blurred a face's haze
    /// across dark hair onto a dark wall (the upsampling can't tell hair from wall), and dehaze
    /// darkened a ring round every head.
    ///
    /// Opened, not just eroded: erosion alone spreads every dark thing (hair, a dark coat) a
    /// patch outward, so the wall round a head read as haze-free. Dilating takes edges back to
    /// the object's own outline; textured areas, dark pixels everywhere, stay low.
    static func hazeMap(_ full: CIImage, airlight: SIMD3<Double>) -> CIImage {
        var image = full
        let longest = max(full.extent.width, full.extent.height)
        if longest > decodeLongEdge + 1 {
            image = shrunk(full, by: decodeLongEdge / longest)
        }
        let extent = image.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        let rgba = EditRenderer.rgbaFloats(image, bounds: extent, colorSpace: EditRenderer.linearSRGB)
        let a = SIMD3<Float>(Float(airlight.x), Float(airlight.y), Float(airlight.z))
        var dark = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            dark[i] = min(max(rgba[i * 4], 0) / a.x, max(rgba[i * 4 + 1], 0) / a.y, max(rgba[i * 4 + 2], 0) / a.z, 1)
        }
        let radius = max(2, Int((Double(max(w, h)) * 0.012).rounded()))
        let opened = dilate(erode(dark, width: w, height: h, radius: radius), width: w, height: h, radius: radius)
        return EditRenderer.lumaImage(opened, width: w, height: h)
    }

    /// `image` scaled by `k` (Lanczos) over whole pixels, sampling only the picture. Unclamped, a
    /// size that isn't whole (1500 × 1000 to 512 × 341.33) left a part-covered row that Core Image
    /// filled from whatever was in GPU memory: zeros in a fresh process, old pictures after other
    /// renders, so the base layer and Shadows near that edge changed with what was rendered before
    /// (Dec 18).
    static func shrunk(_ image: CIImage, by k: Double) -> CIImage {
        let e = image.extent
        let x = (e.minX * k).rounded(), y = (e.minY * k).rounded()
        let rect = CGRect(x: x, y: y, width: max((e.maxX * k).rounded() - x, 1), height: max((e.maxY * k).rounded() - y, 1))
        return image.clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            .cropped(to: rect)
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

    /// Maximum over a (2r+1)² square.
    static func dilate(_ src: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        var out = [Float](repeating: 0, count: src.count)
        var input = src
        input.withUnsafeMutableBufferPointer { sp in
            out.withUnsafeMutableBufferPointer { dp in
                var s = vImage_Buffer(data: sp.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var d = vImage_Buffer(data: dp.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                _ = vImageMax_PlanarF(&s, &d, nil, 0, 0, vImagePixelCount(2 * r + 1), vImagePixelCount(2 * r + 1),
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
}
