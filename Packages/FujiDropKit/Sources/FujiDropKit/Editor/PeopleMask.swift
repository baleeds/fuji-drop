import CoreImage
import Foundation
import Vision

/// Where the people and their skin are, for the People tool.
///
/// People come from Vision's person segmentation; skin is that mask narrowed to skin colours
/// (hue near the vectorscope's skin-tone line, moderate chroma, not too dark), so clothes and
/// hair are left alone. Measured from a decode at fixed settings (the base exposure match, as
/// shot white balance) at `EditAnalysis.decodeLongEdge`, so it doesn't move while exposure or
/// white balance are dragged, and the saved photo gets the same mask as the preview. Masks are
/// kept at the decode's size (1500 px; Vision's accurate mask is finer still) and laid over the
/// image along its edges, so adjustments don't spill past a person's outline.
public struct PeopleMask: @unchecked Sendable {
    /// 0…1 per pixel, grey, small.
    public let person: CIImage
    public let skin: CIImage
    /// Share of the picture that's people / skin.
    public let personCoverage: Double
    public let skinCoverage: Double
    /// Median sRGB-encoded luminance of the people (in the fixed decode): the pivot for
    /// People Contrast.
    public let personMidtone: Double
    let baseExposure: Double

    /// Nil when there are no people (or Vision fails).
    public static func measure(_ source: EditRenderer.Source, baseExposure: Double) throws -> PeopleMask? {
        var fixed = EditSettings()
        fixed.baseExposure = baseExposure
        let scale = EditAnalysis.decodeLongEdge / max(source.size.width, source.size.height)
        let decoded = try EditRenderer.decode(source, settings: fixed, scale: scale)
        guard let cg = EditRenderer.context.createCGImage(decoded, from: decoded.extent, format: .RGBA8,
                                                          colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { return nil }

        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        guard let buffer = request.results?.first?.pixelBuffer else { return nil }

        // Mask and colours at the decode's size.
        let w = Int(decoded.extent.width.rounded()), h = Int(decoded.extent.height.rounded())
        guard w > 0, h > 0 else { return nil }
        let maskImage = CIImage(cvPixelBuffer: buffer)
        let mask = maskImage.transformed(by: CGAffineTransform(scaleX: Double(w) / maskImage.extent.width,
                                                               y: Double(h) / maskImage.extent.height))
        var maskPixels = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(mask, toBitmap: &maskPixels, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                    format: .RGBAf, colorSpace: nil)
        let colour = decoded.transformed(by: CGAffineTransform(translationX: -decoded.extent.minX, y: -decoded.extent.minY))
        var rgb = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(colour, toBitmap: &rgb, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                    format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)

        let n = w * h
        var person = [Float](repeating: 0, count: n), skin = [Float](repeating: 0, count: n)
        var lumas: [Double] = []
        for i in 0..<n {
            let p = min(max(maskPixels[i * 4], 0), 1)
            person[i] = p
            let r = Double(rgb[i * 4]), g = Double(rgb[i * 4 + 1]), b = Double(rgb[i * 4 + 2])
            skin[i] = p * Float(skinLikelihood(r, g, b))
            if p > 0.5 { lumas.append(0.2126 * r + 0.7152 * g + 0.0722 * b) }
        }
        let personCoverage = Double(person.reduce(0, +)) / Double(n)
        guard personCoverage > 0.002 else { return nil }
        // Soften speckle in the skin mask.
        skin = EditAnalysis.blur(skin, width: w, height: h, sigma: 2.5)
        lumas.sort()
        return PeopleMask(person: Self.lumaImage(person, width: w, height: h),
                          skin: Self.lumaImage(skin, width: w, height: h),
                          personCoverage: personCoverage,
                          skinCoverage: Double(skin.reduce(0, +)) / Double(n),
                          personMidtone: lumas.isEmpty ? 0.45 : min(max(lumas[lumas.count / 2], 0.1), 0.9),
                          baseExposure: baseExposure)
    }

    /// A one-channel (luminance) float image, row 0 at the top: a quarter of the memory of RGBA.
    static func lumaImage(_ values: [Float], width w: Int, height h: Int) -> CIImage {
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .Lf, colorSpace: nil)
    }

    /// How skin-like an sRGB-encoded colour is, 0…1: hue within about ±25° of the skin-tone
    /// line (fading out by ±45°), chroma between faint and vivid, luma not near black or white.
    public static func skinLikelihood(_ r: Double, _ g: Double, _ b: Double) -> Double {
        let c = Scopes.ycbcr(r, g, b)
        let chroma = hypot(c.cb, c.cr)
        var off = abs(atan2(c.cr, c.cb) * 180 / .pi - Scopes.skinToneAngle)
        if off > 180 { off = 360 - off }
        func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double { min(max((x - a) / (b - a), 0), 1) }
        let hue = 1 - ramp(off, 25, 45)
        let saturation = ramp(chroma, 0.015, 0.04) * (1 - ramp(chroma, 0.18, 0.27))
        let light = ramp(c.y, 0.12, 0.24) * (1 - ramp(c.y, 0.92, 0.98))
        return hue * saturation * light
    }

    /// People Contrast's curve over sRGB-encoded 0…`ToneCurve.maxValue`: steeper (or flatter)
    /// around `pivot`, with black, the pivot and white held. Identity above white.
    public static func contrastSamples(amount c: Double, pivot p: Double, count: Int = 1024) -> [Float] {
        let e = 1 + 0.6 * min(max(c, -1), 1)
        let p = min(max(p, 0.05), 0.95)
        return (0..<count).flatMap { i -> [Float] in
            let v = Double(i) / Double(count - 1) * ToneCurve.maxValue
            let y: Double
            if v <= 0 { y = 0 } else if v < p { y = p * pow(v / p, e) } else if v < 1 { y = 1 - (1 - p) * pow((1 - v) / (1 - p), e) } else { y = v }
            return [Float(y), Float(y), Float(y)]
        }
    }
}
