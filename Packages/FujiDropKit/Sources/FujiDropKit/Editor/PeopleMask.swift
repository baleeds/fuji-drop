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
    /// 0…1 per pixel, one-channel, at the decode's size.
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
        let decoded = try EditRenderer.decode(source, settings: fixed, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
        // Rendered once: Vision reads it, and so does the skin-colour pass.
        guard let cg = EditRenderer.context.createCGImage(decoded, from: decoded.extent, format: .RGBA8, colorSpace: SRGB.space),
              let bytes = cg.dataProvider?.data.flatMap({ CFDataGetBytePtr($0) }).map({ UnsafeBufferPointer(start: $0, count: cg.bytesPerRow * cg.height) })
        else { return nil }

        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        guard let buffer = request.results?.first?.pixelBuffer else { return nil }

        // Mask at the decode's size.
        let w = cg.width, h = cg.height, row = cg.bytesPerRow
        guard w > 0, h > 0 else { return nil }
        let vision = CIImage(cvPixelBuffer: buffer)
        let mask = vision.transformed(by: CGAffineTransform(scaleX: Double(w) / vision.extent.width,
                                                            y: Double(h) / vision.extent.height))
        let maskPixels = EditRenderer.rgbaFloats(mask, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: nil)

        let n = w * h
        var person = [Float](repeating: 0, count: n), skin = person
        var lumas: [Float] = []
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x, o = y * row + x * 4
                let p = min(max(maskPixels[i * 4], 0), 1)
                person[i] = p
                let r = Double(bytes[o]) / 255, g = Double(bytes[o + 1]) / 255, b = Double(bytes[o + 2]) / 255
                skin[i] = p * Float(skinLikelihood(r, g, b))
                if p > 0.5 { lumas.append(Float(SRGB.luma(r, g, b))) }
            }
        }
        let personCoverage = Double(person.reduce(0, +)) / Double(n)
        guard personCoverage > 0.002 else { return nil }
        // Soften speckle in the skin mask.
        skin = EditAnalysis.blur(skin, width: w, height: h, sigma: 2.5)
        return PeopleMask(person: EditRenderer.lumaImage(person, width: w, height: h),
                          skin: EditRenderer.lumaImage(skin, width: w, height: h),
                          personCoverage: personCoverage,
                          skinCoverage: Double(skin.reduce(0, +)) / Double(n),
                          personMidtone: lumas.isEmpty ? 0.45 : min(max(Double(percentile(lumas, 0.5)), 0.1), 0.9),
                          baseExposure: baseExposure)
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
        return EditRenderer.curveSamples(count: count) { v in
            if v <= 0 { return 0 }
            if v < p { return p * pow(v / p, e) }
            if v < 1 { return 1 - (1 - p) * pow((1 - v) / (1 - p), e) }
            return v
        }
    }
}
