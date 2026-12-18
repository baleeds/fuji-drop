import CoreImage
import Foundation
import Vision

/// Where the people and their skin are, for the People tool.
///
/// People come from Vision's person segmentation, run again on a crop around anyone a
/// whole-frame pass misses (`segmentEveryone`). With faces, skin comes from the face models and
/// is matched to their colour elsewhere (`refiningSkin`); without, skin is that mask narrowed to
/// skin colours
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
    /// Each person's pose and instance mask, for splitting the people between the faces
    /// (`PeopleSplit`). Only when just measured: not saved.
    var found: PeopleFound? = nil

    /// Measures an RGBA8 sRGB picture (`EditMasks`' fixed decode). Nil when there are no people
    /// (or Vision fails).
    static func measure(_ cg: CGImage) throws -> PeopleMask? {
        guard let bytes = EditRenderer.rgba8Bytes(cg) else { return nil }

        let w = cg.width, h = cg.height, row = cg.bytesPerRow
        guard w > 0, h > 0 else { return nil }
        let (maskValues, found) = try segmentEveryone(cg)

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
        return PeopleMask(person: EditRenderer.maskImage(person, width: w, height: h),
                          skin: EditRenderer.maskImage(skin, width: w, height: h),
                          personCoverage: personCoverage,
                          skinCoverage: Double(skin.reduce(0, +)) / Double(n),
                          personTones: RegionTones(lumas: lumas, weights: weights), found: found)
    }

    /// The person mask, 0…1 per pixel at `cg`'s size, rows top-down.
    ///
    /// Vision's segmentation is made for portraits: in a group of more than a few people it
    /// keeps some and drops the rest. So after the whole-frame pass, every face (and body) it
    /// missed gets its own pass on a crop around that person, where they're one of a few, and
    /// the crops are laid in with feathered edges (the larger value wins). A portrait costs one
    /// pass, as before; a family group of 19 about 20.
    ///
    /// Also what tells the people apart (`PeopleFound`): the body poses, and Vision's person
    /// instances (at most four a pass), again on a crop round each face the whole frame's don't
    /// hold.
    static func segmentEveryone(_ cg: CGImage) throws -> (mask: [Float], found: PeopleFound) {
        let w = cg.width, h = cg.height, picture = CGRect(x: 0, y: 0, width: w, height: h)
        let faces = VNDetectFaceRectanglesRequest()
        let bodies = VNDetectHumanRectanglesRequest()
        bodies.upperBodyOnly = false
        let whole = try segment(cg, also: [faces, bodies])
        var mask = whole.mask

        func pixels(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX * Double(w), y: (1 - box.maxY) * Double(h), width: box.width * Double(w), height: box.height * Double(h))
        }
        /// Mean mask inside a rectangle (pixels, top-left origin).
        func covered(_ r: CGRect) -> Float {
            let r = r.integral.intersection(picture)
            guard r.width >= 1, r.height >= 1 else { return 1 }
            var sum: Float = 0
            for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX)..<Int(r.maxX) { sum += mask[y * w + x] } }
            return sum / Float(r.width * r.height)
        }

        let found = PeopleFound.find(in: cg, handler: whole.handler, faces: (faces.results ?? []).map { pixels($0.boundingBox) })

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
        for crop in crops.sorted(by: { $0.size > $1.size }).prefix(maxCrops) {
            let r = crop.rect.integral.intersection(picture)
            guard r.width >= 32, r.height >= 32, let image = cg.cropping(to: r) else { continue }
            let part = try segment(image, also: []).mask
            let cw = image.width, ch = image.height, x0 = Int(r.minX), y0 = Int(r.minY)
            // Feather the edges that fall inside the picture, so a crop never ends in a line.
            let fx = Float(cw) * 0.12, fy = Float(ch) * 0.08
            let left = r.minX > 0, right = r.maxX < picture.maxX, top = r.minY > 0, bottom = r.maxY < picture.maxY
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
        return (mask, found)
    }

    /// At most this many extra passes (a big group's faces, largest first).
    static let maxCrops = 40

    /// One pass of Vision's accurate person segmentation, 0…1 per pixel at `cg`'s size, rows
    /// top-down, and the handler it ran on; `also` runs in the same request.
    private static func segment(_ cg: CGImage, also: [VNRequest]) throws -> (mask: [Float], handler: VNImageRequestHandler) {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try VisionGate.perform([request] + also, on: handler)
        let w = cg.width, h = cg.height
        guard let buffer = request.results?.first?.pixelBuffer else { return ([Float](repeating: 0, count: w * h), handler) }
        let vision = CIImage(cvPixelBuffer: buffer)
        let mask = vision.transformed(by: CGAffineTransform(scaleX: Double(w) / vision.extent.width,
                                                            y: Double(h) / vision.extent.height))
        let rgba = EditRenderer.rgbaFloats(mask, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: nil)
        return ((0..<(w * h)).map { rgba[$0 * 4] }, handler)
    }

    /// Skin made exact on faces, and matched to them elsewhere. Inside each face outline, the
    /// face models' skin (the outline minus eyes, brows, lips and hair). Elsewhere in the people,
    /// pixels whose colour matches one of those faces' skin: each face's skin chromaticity (r, g
    /// share of r + g + b, so shading doesn't matter) as a mean and spread, a pixel matching
    /// within ~2 spreads, fading out by 3.5; brighter than the face's middle, part of the way along
    /// the line toward white too (highlights). Round the head (forehead up to the hair, which the face outline
    /// stops short of; ears) a looser match counts, since with hair, eyes, brows and lips out
    /// what's left is nearly all skin, some lit differently (a forehead facing a cool sky); below
    /// the chin (neck) a strict match is enough; further away the fixed skin-tone rule must agree,
    /// since flat light's pale skin matches beige, grey and white clothes. That follows the light
    /// and each person's skin tone, where the fixed rule alone (still used without faces) took in
    /// lips and blond or grey hair and found no skin at dusk. `picture` is the RGBA8 sRGB decode
    /// both were measured from.
    ///
    /// Returns the refined people, and the heads' and necks' skin alone (no arms or hands) for
    /// the face tools (`FaceParts.with(skin:)`); nil without usable faces.
    func refiningSkin(with faces: FaceParts, picture: CGImage) -> (people: PeopleMask, headSkin: CIImage?) {
        guard let faceSkin = faces.mask(.skin), let bytes = EditRenderer.rgba8Bytes(picture) else { return (self, nil) }
        let w = picture.width, h = picture.height, row = picture.bytesPerRow, n = w * h
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        func plane(_ image: CIImage?) -> [Float] {
            guard let image else { return [Float](repeating: 0, count: n) }
            var b = [UInt8](repeating: 0, count: n)
            EditRenderer.context.render(image, toBitmap: &b, rowBytes: w, bounds: extent, format: .L8, colorSpace: nil)
            return b.map { Float($0) / 255 }
        }
        let fs = plane(faceSkin), people = plane(person)
        let hair = plane(faces.mask(.hair)).map(FaceParts.sureHair)
        // Lips, teeth, eyes, brows and accessories are never skin, even where a turned face's lips
        // pass its outline (tinted lenses are skin coloured: 9228767335.raf).
        var features = [Float](repeating: 0, count: n)
        for part in FaceParts.Part.allCases where part != .skin && part != .hair {
            guard let m = faces.mask(part) else { continue }
            for (i, v) in plane(m).enumerated() where v > features[i] { features[i] = v }
        }
        func chroma(_ i: Int) -> (Float, Float, Float) {
            let o = (i / w) * row + (i % w) * 4
            let r = Float(bytes[o]), g = Float(bytes[o + 1]), b = Float(bytes[o + 2]), sum = max(r + g + b, 1)
            return (r / sum, g / sum, sum / 765)
        }

        // Each face's skin colour: mean and inverse covariance of (r, g) chromaticity, its
        // brightness range, the line from it toward white, and its zones (reciprocal radii).
        struct Model {
            var mr: Float, mg: Float, irr: Float, irg: Float, igg: Float, low: Float, high: Float, median: Float
            var wr: Float, wg: Float, wLen: Float
            var cx: Float, cy: Float, neckX: Float, neckY: Float, hx: Float, hy: Float, headX: Float, headY: Float
        }
        var models: [Model] = []
        for face in faces.faces {
            let b = face.bounds.intersection(extent).integral
            guard b.width >= 4, b.height >= 4 else { continue }
            var rs: [Float] = [], gs: [Float] = [], ls: [Float] = []
            for y in Int(b.minY)..<Int(b.maxY) {
                for x in Int(b.minX)..<Int(b.maxX) where fs[y * w + x] > 0.9 {
                    let c = chroma(y * w + x); rs.append(c.0); gs.append(c.1); ls.append(c.2)
                }
            }
            guard rs.count >= 30 else { continue }
            let k = Float(rs.count)
            let mr = rs.reduce(0, +) / k, mg = gs.reduce(0, +) / k
            var crr: Float = 0, crg: Float = 0, cgg: Float = 0
            for (r, g) in zip(rs, gs) { crr += (r - mr) * (r - mr); crg += (r - mr) * (g - mg); cgg += (g - mg) * (g - mg) }
            // A floor on the spread: small, evenly lit faces would otherwise match almost nothing.
            crr = crr / k + 1.5e-5; cgg = cgg / k + 1.5e-5; crg /= k
            let det = crr * cgg - crg * crg
            guard det > 0 else { continue }
            // The neck zone hangs from the chin (the outline's lowest point): 1.3 face widths down,
            // 0.9 to each side. The head zone: 0.8 widths across, 1.05 up and down from its middle.
            let chin = face.points[152], fw = Float(face.width)
            let wr = 1 / 3 - mr, wg = 1 / 3 - mg
            models.append(Model(mr: mr, mg: mg, irr: cgg / det, irg: -crg / det, igg: crr / det,
                                low: percentile(ls, 0.05) * 0.5, high: min(percentile(ls, 0.95) * 1.5, 1), median: percentile(ls, 0.5),
                                wr: wr, wg: wg, wLen: wr * wr + wg * wg,
                                cx: Float(chin.x), cy: Float(chin.y), neckX: 1 / (0.9 * fw), neckY: 1 / (1.3 * fw),
                                hx: Float(face.bounds.midX), hy: Float(face.bounds.midY), headX: 1 / (0.8 * fw), headY: 1 / (1.05 * fw)))
        }
        guard !models.isEmpty else { return (self, nil) }

        // `skinOut` adds arms, hands and legs where the skin-tone rule agrees (a missed arm is
        // better than a tinted shirt); `headOut` is heads and necks alone.
        var skinOut = [Float](repeating: 0, count: n), headOut = skinOut
        for i in 0..<n {
            let p = people[i] * (1 - hair[i]) * (1 - features[i])
            var elsewhere: Float = 0, nearHead: Float = 0
            if p > 0.05 {
                let c = chroma(i), x = Float(i % w), y = Float(i / w)
                var tone: Float?
                for m in models where c.2 >= m.low && c.2 <= m.high {
                    var dr = c.0 - m.mr, dg = c.1 - m.mg
                    // A highlight's colour slides from the skin's toward white, but only part of
                    // the way, and only as far as it's brighter than the face: at the face's
                    // brightest, half way. (All the way would match grey and white clothes.)
                    if c.2 > m.median, m.wLen > 0 {
                        let reach = 0.5 * ramp(c.2, m.median, m.high)
                        let t = min(max((dr * m.wr + dg * m.wg) / m.wLen, 0), reach)
                        dr -= t * m.wr; dg -= t * m.wg
                    }
                    let d = (dr * dr * m.irr + 2 * dr * dg * m.irg + dg * dg * m.igg).squareRoot()
                    let ex = (x - m.cx) * m.neckX, ey = (y - m.cy) * m.neckY
                    let neck = (ex * ex + (y < m.cy ? ey * ey * 4 : ey * ey)).squareRoot()
                    let hx = (x - m.hx) * m.headX, hy = (y - m.hy) * m.headY
                    let head = (hx * hx + hy * hy).squareRoot()
                    let inHead = 1 - ramp(head, 0.7, 1)
                    let match = max(1 - ramp(d, 2, 3.5), (1 - ramp(d, 3.5, 6.5)) * inHead)
                    guard match > 0 else { continue }
                    var near = 1 - ramp(min(neck, head), 0.7, 1)
                    nearHead = max(nearHead, match * near)
                    if near < 1 {
                        if tone == nil {
                            let o = (i / w) * row + (i % w) * 4
                            tone = Float(Self.skinLikelihood(Double(bytes[o]) / 255, Double(bytes[o + 1]) / 255, Double(bytes[o + 2]) / 255))
                        }
                        near = max(near, tone!)
                    }
                    elsewhere = max(elsewhere, match * near)
                    if elsewhere >= 1 { break }
                }
            }
            // The larger of the face skin and the match (it also fills the face's own shadows,
            // never eyes, lips or hair): no seam where the face outline ends.
            skinOut[i] = max(fs[i], elsewhere * p)
            headOut[i] = max(fs[i], nearHead * p)
        }
        /// Speckle softened (as the colour rule's skin is), face skin kept, features out.
        func finished(_ plane: [Float]) -> [Float] {
            let soft = EditAnalysis.blur(plane, width: w, height: h, sigma: 1.5)
            return (0..<n).map { max(soft[$0], fs[$0]) * (1 - features[$0]) }
        }
        skinOut = finished(skinOut)
        let refined = PeopleMask(person: person, skin: EditRenderer.maskImage(skinOut, width: w, height: h),
                                 personCoverage: personCoverage, skinCoverage: Double(skinOut.reduce(0, +)) / Double(n),
                                 personTones: personTones, found: found)
        return (refined, EditRenderer.maskImage(finished(headOut), width: w, height: h))
    }

    /// How skin-like an sRGB-encoded colour is, 0…1: hue within about ±25° of the skin-tone
    /// line (fading out by ±45°), chroma between faint and vivid, luma not near black or white.
    public static func skinLikelihood(_ r: Double, _ g: Double, _ b: Double) -> Double {
        let c = Scopes.ycbcr(r, g, b)
        let chroma = hypot(c.cb, c.cr)
        var off = abs(atan2(c.cr, c.cb) * 180 / .pi - Scopes.skinToneAngle)
        if off > 180 { off = 360 - off }
        let hue = 1 - ramp(off, 25, 45)
        let saturation = ramp(chroma, 0.015, 0.04) * (1 - ramp(chroma, 0.18, 0.27))
        let light = ramp(c.y, 0.12, 0.24) * (1 - ramp(c.y, 0.92, 0.98))
        return hue * saturation * light
    }
}
