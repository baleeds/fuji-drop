import CoreImage
import Foundation
import Vision

/// Where the people and their skin are, for the People tool.
///
/// People come from Vision's person segmentation, run again on a crop around anyone a
/// whole-frame pass misses (`segmentEveryone`); skin is that mask narrowed to skin colours
/// (hue near the vectorscope's skin-tone line, moderate chroma, not too dark), so clothes and
/// hair are left alone. Measured from `EditMasks`' fixed decode, so it doesn't move while
/// exposure or white balance are dragged, and the saved photo gets the same mask as the preview. Masks are
/// kept at the decode's size (1500 px; Vision's accurate mask is finer still) and laid over the
/// image along its edges, so adjustments don't spill past a person's outline.
public struct PeopleMask: @unchecked Sendable {
    /// 0…1 per pixel, one-channel, at the decode's size.
    public let person: CIImage
    public let skin: CIImage
    /// Share of the picture that's people / skin.
    public let personCoverage: Double
    public let skinCoverage: Double
    /// The people's tones (in the fixed decode), for People Contrast.
    public let personTones: RegionTones

    /// Measures an RGBA8 sRGB picture (`EditMasks`' fixed decode). Nil when there are no people
    /// (or Vision fails).
    static func measure(_ cg: CGImage) throws -> PeopleMask? {
        guard let bytes = EditRenderer.rgba8Bytes(cg) else { return nil }

        let w = cg.width, h = cg.height, row = cg.bytesPerRow
        guard w > 0, h > 0 else { return nil }
        let maskValues = try segmentEveryone(cg)

        let n = w * h
        var person = [Float](repeating: 0, count: n), skin = person
        var lumas: [Float] = [], weights: [Float] = []
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x, o = y * row + x * 4
                let p = min(max(maskValues[i], 0), 1)
                person[i] = p
                let r = Double(bytes[o]) / 255, g = Double(bytes[o + 1]) / 255, b = Double(bytes[o + 2]) / 255
                skin[i] = p * Float(skinLikelihood(r, g, b))
                if p > 0.05 {
                    lumas.append(Float(SRGB.luma(r, g, b)))
                    weights.append(p)
                }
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
                          personTones: RegionTones(lumas: lumas, weights: weights))
    }

    /// The person mask, 0…1 per pixel at `cg`'s size, rows top-down.
    ///
    /// Vision's segmentation is made for portraits: in a group of more than a few people it
    /// keeps some and drops the rest. So after the whole-frame pass, every face (and body) it
    /// missed gets its own pass on a crop around that person, where they're one of a few, and
    /// the crops are laid in with feathered edges (the larger value wins). A portrait costs one
    /// pass, as before; a family group of 19 about 20.
    static func segmentEveryone(_ cg: CGImage) throws -> [Float] {
        let w = cg.width, h = cg.height
        let faces = VNDetectFaceRectanglesRequest()
        let bodies = VNDetectHumanRectanglesRequest()
        bodies.upperBodyOnly = false
        var mask = try segment(cg, also: [faces, bodies])

        func pixels(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX * Double(w), y: (1 - box.maxY) * Double(h), width: box.width * Double(w), height: box.height * Double(h))
        }
        /// Mean mask inside a rectangle (pixels, top-left origin).
        func covered(_ r: CGRect) -> Float {
            let r = r.integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
            guard r.width >= 1, r.height >= 1 else { return 1 }
            var sum: Float = 0
            for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX)..<Int(r.maxX) { sum += mask[y * w + x] } }
            return sum / Float(r.width * r.height)
        }

        // Crops for the people the whole-frame pass missed, biggest first. A face's crop
        // reaches down for the body; a body's crop has room around it.
        var crops: [(size: Double, rect: CGRect)] = []
        for face in faces.results ?? [] {
            let f = pixels(face.boundingBox)
            guard f.width >= 8, covered(f.insetBy(dx: f.width * 0.2, dy: f.height * 0.2)) < 0.5 else { continue }
            crops.append((f.width, CGRect(x: f.midX - f.width * 3, y: f.minY - f.height * 1.5, width: f.width * 6, height: f.height * 10)))
        }
        for body in bodies.results ?? [] {
            let b = pixels(body.boundingBox)
            guard covered(b.insetBy(dx: b.width * 0.3, dy: b.height * 0.1)) < 0.5 else { continue }
            crops.append((b.width / 3, b.insetBy(dx: -b.width * 0.4, dy: -b.height * 0.25)))
        }
        let whole = CGRect(x: 0, y: 0, width: w, height: h)
        for crop in crops.sorted(by: { $0.size > $1.size }).prefix(maxCrops) {
            let r = crop.rect.integral.intersection(whole)
            guard r.width >= 32, r.height >= 32, let image = cg.cropping(to: r) else { continue }
            let part = try segment(image, also: [])
            let cw = image.width, ch = image.height, x0 = Int(r.minX), y0 = Int(r.minY)
            // Feather the edges that fall inside the picture, so a crop never ends in a line.
            let fx = Float(cw) * 0.12, fy = Float(ch) * 0.08
            let left = r.minX > 0, right = r.maxX < whole.maxX, top = r.minY > 0, bottom = r.maxY < whole.maxY
            for y in 0..<ch {
                var wy: Float = 1
                if top { wy = min(wy, Float(y) / fy) }
                if bottom { wy = min(wy, Float(ch - 1 - y) / fy) }
                for x in 0..<cw {
                    var weight = wy
                    if left { weight = min(weight, Float(x) / fx) }
                    if right { weight = min(weight, Float(cw - 1 - x) / fx) }
                    let i = (y0 + y) * w + x0 + x
                    mask[i] = max(mask[i], part[y * cw + x] * min(max(weight, 0), 1))
                }
            }
        }
        return mask
    }

    /// At most this many extra passes (a big group's faces, largest first).
    static let maxCrops = 40

    /// One pass of Vision's accurate person segmentation, 0…1 per pixel at `cg`'s size, rows
    /// top-down; `also` runs in the same request.
    private static func segment(_ cg: CGImage, also: [VNRequest]) throws -> [Float] {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request] + also)
        let w = cg.width, h = cg.height
        guard let buffer = request.results?.first?.pixelBuffer else { return [Float](repeating: 0, count: w * h) }
        let vision = CIImage(cvPixelBuffer: buffer)
        let mask = vision.transformed(by: CGAffineTransform(scaleX: Double(w) / vision.extent.width,
                                                            y: Double(h) / vision.extent.height))
        let rgba = EditRenderer.rgbaFloats(mask, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: nil)
        return (0..<(w * h)).map { rgba[$0 * 4] }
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
