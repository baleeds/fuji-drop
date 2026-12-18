import CoreGraphics
import CoreImage
import Foundation

/// Brow Shadow and Under Eyes (docs/EYE-SHADOWS-PLAN.md). Shares of the face's width (`fw`, its
/// outline across the eyes) or of the eye line's distance to the top of the upper lip (`D`).
enum EyeShadowTuning {
    /// Each face is measured on a grid where it's this wide (picture pixels when it's narrower).
    static let gridFaceWidth = 160.0
    /// Faces narrower than this on their grid (pixels) are left alone: too small to show it.
    static let minFaceWidth = 40.0
    /// Margin round the face's outline on its grid, × fw: room for the reference's reach.
    static let margin = 0.3

    /// The region: the lower lid dropped by `depth` × D (the owner's "less than halfway"); past the
    /// outer corner by `outerReach` × the eye's width; the inner end of its lower edge `innerDrop`
    /// × D below the inner corner, beside the nose; a notch over the bridge `bridgeDrop` × D
    /// below the eye line.
    static let depth = 0.33, outerReach = 0.30, innerDrop = 0.30, bridgeDrop = 0.08
    /// Feather of the region, × fw.
    static let feather = 0.035
    /// The eyes grown by this (× fw, radius) for the lashes, then softened by `eyeSoften`.
    static let eyeGrow = 0.015, eyeSoften = 0.012
    /// Above the eye line is Brow Shadow's, below Under Eyes', over this × D.
    static let split = 0.2
    /// The reference: the region's outline blurred out this far (× fw).
    static let ringReach = 0.10

    /// Thin dark features (lashes, the lid crease, fine lines) closed away this wide (× fw).
    static let closing = 0.03
    /// The region's own light (σ × fw), and the reference stretched over it (σ × fw).
    static let ownSigma = 0.035, expectedSigma = 0.09
    /// The reference's light is clipped at this quantile: shine doesn't set the target.
    static let referenceClip = 0.75

    /// How strongly a face is lifted is decided once for the face, from how deep its shadow is
    /// overall; every pixel then loses the same share of its shortfall, so the light keeps its
    /// shape, only shallower (owner, Dec 16: the pixels keep their relationship to each other).
    /// A per-pixel strength took more off the dark core than the light edges, or the reverse,
    /// and reshaped the shadow.
    ///
    /// Stops of median shortfall any face has in good light (above the eye line: the upper lid
    /// faces down into the socket). At it nothing lifts; at `1 + gateRise` × it the full `share`,
    /// smoothly between; the face takes the stronger of above and below. From nine faces and
    /// three painted shadows: evenly lit faces get none, painted and real raccoon eyes all.
    static let browAllowance = 0.45, underAllowance = 0.15
    static let gateRise = 1.0
    /// How much of each pixel's shortfall a full slider takes away: some depth always stays.
    static let share = 0.85
    /// The lift soft-limited to this (stops): beyond, the target is likely wrong.
    static let maxLift = 3.0
    /// Under Eyes' colour: this share of the difference, in full where `colourFollows` stops lift.
    static let colourShare = 0.75, colourFollows = 0.225

    /// Creases below the eye (owner, Dec 16: skin lifted round creases left dark reads drawn on).
    /// Measured at the rendering's own size, as a retoucher heals lines on a layer of their own:
    /// pores closed away (`poreRadius` × fw), then lines up to twice `creaseRadius` × fw wide (a
    /// closing along a line in eight directions: a crease survives the one along it and goes in
    /// the one across; a freckle goes in every one). Faces whose creases come out under
    /// `minCreaseFaceWidth` wide in the picture (the reference decode, 1500 px: about 330 at an
    /// X-T1's full size) are left alone, judged there so the preview and the full-size save agree.
    static let creaseRadius = 0.02, poreRadius = 0.004
    static let minCreaseFaceWidth = 100.0
    /// Creases are measured where the face is at most this wide (pixels), and laid over larger
    /// renderings scaled: full size took up to 4.7 s a photo on the Mac (a 1200-px face).
    static let creaseFaceWidth = 400.0
    /// Clear of the lower lid's rim and lashes (lines too): the eyes grown by this × fw.
    static let rimClear = 0.03
    /// Only what stands out of the skin's own texture and noise: the region's median line depth
    /// × `floorTimes` (at least `minFloor` stops) comes off every pixel, softly.
    static let floorTimes: Float = 2, minFloor: Float = 0.03
    /// A crease's lift soft-limited to this (stops).
    static let creaseMaxLift: Float = 1.5
}

enum EyeShadows {
    /// One face's lifts at full amount, on its grid (rows top first).
    struct Grid: Sendable {
        let width: Int, height: Int
        /// The grid's top-left in the picture (pixels, top-left origin), and grid pixels per
        /// picture pixel.
        let origin: CGPoint
        let scale: Double
        /// Brow Shadow's lift, stops.
        let upper: [Float]
        /// Under Eyes' lift, stops.
        let lower: [Float]
        /// Under Eyes' colour, stops per channel (red, green, blue interleaved).
        let colour: [Float]
        /// The face's strength: the share of each pixel's shortfall a full slider takes away.
        let strength: Float
        /// The face's index in its `FaceParts`.
        let face: Int
    }

    /// One face's creases below the eye: Under Eyes' lift of them at full amount (stops), on a
    /// grid laid like `Grid`'s. Each loses the share its skin does (the face's strength; owner,
    /// Dec 16), soft-limited, so the slider scales it as it does `Grid.lower`.
    struct Creases: Sendable {
        let width: Int, height: Int
        let origin: CGPoint
        let scale: Double
        let lift: [Float]
        /// The face's index in its `FaceParts`.
        let face: Int
    }

    // MARK: Rendering

    /// `image` with the faces' Brow Shadow (`brow`) and Under Eyes (`under`), 0…1. `guide` is the
    /// decode at the base exposure (sRGB-encoded) the lifts are measured on; held with it.
    /// `each`: each face's own amounts (by its index), where people have their own
    /// (docs/PER-PERSON-PLAN.md); else `brow` and `under` for every face.
    static func apply(_ image: CIImage, guide: CIImage, faces: FaceParts, brow: Double, under: Double,
                      each: ((Int) -> (brow: Double, under: Double))? = nil) -> CIImage {
        func amounts(_ face: Int) -> (brow: Float, under: Float) {
            let a: (brow: Double, under: Double) = each?(face) ?? (brow, under)
            return (Float(min(max(a.brow, 0), 1)), Float(min(max(a.under, 0), 1)))
        }
        let all = faces.faces.indices.map(amounts)
        guard all.contains(where: { $0.brow + $0.under > 0.001 }), let skin = faces.mask(.skin) else { return image }
        let picture = skin.extent
        // Each face's strength comes from the skin round its eyes, so it's measured over the
        // whole frame and kept with the faces; a zoomed view's decode is the area it shows,
        // stretched past it (`HeldMaps`), and measures for itself only until then.
        let wholeFrame = EditRenderer.heldMaps.map { $0.rect.contains(guide.extent.insetBy(dx: 1, dy: 1)) } ?? true
        let grids = faces.kept.eyeShadows(wholeFrame: wholeFrame) {
            EditRenderer.heldObject("eye shadows", from: [skin]) { measure(faces, guide: guide, picture: picture) }
        }
        var out = image
        for grid in grids {
            let (b, u) = amounts(grid.face)
            guard b + u > 0.001 else { continue }
            let n = grid.width * grid.height
            var gain = [Float](repeating: 1, count: n * 4)
            for i in 0..<n {
                let light = b * grid.upper[i] + u * grid.lower[i]
                gain[i * 4] = exp2(light + u * grid.colour[i * 3])
                gain[i * 4 + 1] = exp2(light + u * grid.colour[i * 3 + 1])
                gain[i * 4 + 2] = exp2(light + u * grid.colour[i * 3 + 2])
            }
            let data = gain.withUnsafeBufferPointer { Data(buffer: $0) }
            let small = CIImage(bitmapData: data, bytesPerRow: grid.width * 16,
                                size: CGSize(width: grid.width, height: grid.height), format: .RGBAf, colorSpace: nil)
            out = multiply(out, by: small, at: placement(of: grid, picture: picture, render: guide.extent), within: image.extent)
        }
        guard all.contains(where: { $0.under > 0.001 }), grids.contains(where: { $0.strength > 0 }) else { return out }
        let creases = EditRenderer.heldObject("eye creases", from: [skin]) {
            measureCreases(faces, guide: guide, picture: picture, grids: grids)
        }
        for c in creases {
            let u = amounts(c.face).under
            guard u > 0.001 else { continue }
            let gain = EditRenderer.lumaImage(c.lift.map { exp2(u * $0) }, width: c.width, height: c.height)
            let place = placement(origin: c.origin, scale: c.scale, width: c.width, height: c.height, picture: picture, render: guide.extent)
            out = multiply(out, by: gain, at: place, within: image.extent)
        }
        return out
    }

    /// `image` × `gain` (a grid) laid at `place`; the rest as it was.
    private static func multiply(_ image: CIImage, by gain: CIImage, at place: (rect: CGRect, transform: CGAffineTransform),
                                 within extent: CGRect) -> CIImage {
        // The lifts are smooth (their finest blur is a few grid pixels), so scaled plainly.
        let map = gain.clampedToExtent().transformed(by: place.transform).cropped(to: place.rect)
        let lifted = image.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: map])
        return lifted.cropped(to: place.rect).composited(over: image).cropped(to: extent)
    }

    // MARK: Creases

    /// The creases below the eye of every face `grids` lifts, at `guide`'s size (the decode at
    /// the base exposure, sRGB-encoded) up to `creaseFaceWidth`.
    static func measureCreases(_ faces: FaceParts, guide: CIImage, picture: CGRect, grids: [Grid]) -> [Creases] {
        let T = EyeShadowTuning.self
        guard let skin = faces.mask(.skin) else { return [] }
        let linear = guide.applyingFilter("CISRGBToneCurveToLinear")
        let perPixel = guide.extent.width / picture.width
        return grids.compactMap { grid -> Creases? in
            guard grid.strength > 0 else { return nil }
            let P = faces.faces[grid.face].points
            let axes = FaceAxes(P)
            let scale = perPixel * min(1, T.creaseFaceWidth / (axes.faceWidth * perPixel))
            let fw = axes.faceWidth * scale
            guard axes.faceWidth >= T.minCreaseFaceWidth else { return nil }
            // The box: the eyes and well below them, with room for the region's outer reach.
            let eyes = (FaceMeshTopology.rightEye + FaceMeshTopology.leftEye).map { P[$0] }
            let all = eyes + eyes.map { CGPoint(x: $0.x + 0.7 * axes.D * axes.down.x, y: $0.y + 0.7 * axes.D * axes.down.y) }
            let m = 0.15 * axes.faceWidth
            let x0 = all.map(\.x).min()! - m, y0 = all.map(\.y).min()! - m
            let box = CGRect(x: x0, y: y0, width: all.map(\.x).max()! + m - x0, height: all.map(\.y).max()! + m - y0)
                .intersection(CGRect(origin: .zero, size: picture.size)).integral
            let w = Int((box.width * scale).rounded()), h = Int((box.height * scale).rounded())
            guard w > 8, h > 8 else { return nil }
            func onGrid(_ image: CIImage) -> [Float] {
                let place = placement(origin: box.origin, scale: scale, width: w, height: h, picture: picture, render: image.extent)
                return sample(image, place.transform.inverted(), width: w, height: h)
            }
            let skinPx = onGrid(skin), px = onGrid(linear)
            let B = P.map { CGPoint(x: ($0.x - box.minX) * scale, y: ($0.y - box.minY) * scale) }
            guard let masks = regionMasks(B, width: w, height: h, skin: (0..<(w * h)).map { skinPx[$0 * 4] }, ring: false)
            else { return nil }
            let rim = blur(EditAnalysis.dilate(masks.eyesHard, width: w, height: h, radius: Int((T.rimClear * fw).rounded())),
                           w, h, T.eyeSoften * fw)
            let reach = (0..<(w * h)).map { masks.region[$0] * (1 - masks.upper[$0]) * (1 - rim[$0]) }
            guard reach.contains(where: { $0 > 0.05 }) else { return nil }
            let toe = Float(pow(2.0, -10.0))
            let L = (0..<(w * h)).map { i in
                log2(max(0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2], 0) + toe)
            }
            let maxLift = T.creaseMaxLift
            let lift = creaseDepth(L, width: w, height: h, faceWidth: fw, reach: reach).map {
                maxLift * tanh(grid.strength * $0 / maxLift)
            }
            return Creases(width: w, height: h, origin: box.origin, scale: scale, lift: lift, face: grid.face)
        }
    }

    /// Line-shaped dark features' depth (stops) in `L` (log₂ luminance, rows top first), past
    /// the skin's own texture, × `reach` (where they may be lifted).
    static func creaseDepth(_ L: [Float], width w: Int, height h: Int, faceWidth fw: Double, reach: [Float]) -> [Float] {
        let T = EyeShadowTuning.self
        let n = w * h
        let rc = max(Int((T.creaseRadius * fw).rounded()), 1), rp = max(Int((T.poreRadius * fw).rounded()), 1)
        let pores = EditAnalysis.erode(EditAnalysis.dilate(L, width: w, height: h, radius: rp), width: w, height: h, radius: rp)
        var most = [Float](repeating: 0, count: n), least = [Float](repeating: .infinity, count: n)
        for k in 0..<8 {
            let closed = lineClose(pores, w, h, radius: rc, angle: Double(k) * .pi / 8)
            for i in 0..<n {
                let d = closed[i] - pores[i]
                most[i] = max(most[i], d); least[i] = min(least[i], d)
            }
        }
        let raw = blur(zip(most, least).map { max($0 - $1, 0) }, w, h, max(0.003 * fw, 0.5))
        var inside: [Float] = []
        for i in 0..<n where reach[i] > 0.5 { inside.append(raw[i]) }
        guard !inside.isEmpty else { return [Float](repeating: 0, count: n) }
        let floor = max(T.floorTimes * percentile(inside, 0.5), T.minFloor)
        return (0..<n).map { i in
            let d = raw[i] - floor
            return d <= 0 ? 0 : d * min(d / floor, 1) * reach[i]
        }
    }

    /// Grey closing (largest, then smallest) along a line `2 radius + 1` long at `angle` (radians).
    static func lineClose(_ v: [Float], _ w: Int, _ h: Int, radius r: Int, angle: Double) -> [Float] {
        var line: [(Int, Int)] = []
        for t in -r...r {
            let o = (Int((Double(t) * cos(angle)).rounded()), Int((Double(t) * sin(angle)).rounded()))
            if !line.contains(where: { $0 == o }) { line.append(o) }
        }
        return morph(morph(v, w, h, line, max), w, h, line, min)
    }

    /// Where a grid lies in a rendering of `render`'s extent (the picture, `picture`'s extent, at
    /// another size): its rect there, and grid coordinates (Core Image's, bottom-left origin) →
    /// the rendering's.
    static func placement(of grid: Grid, picture: CGRect, render: CGRect) -> (rect: CGRect, transform: CGAffineTransform) {
        placement(origin: grid.origin, scale: grid.scale, width: grid.width, height: grid.height, picture: picture, render: render)
    }

    /// `placement` of a `width` × `height` grid whose top-left is `origin` in the picture (pixels,
    /// top-left origin), `scale` grid pixels per picture pixel.
    static func placement(origin: CGPoint, scale: Double, width: Int, height: Int, picture: CGRect,
                          render: CGRect) -> (rect: CGRect, transform: CGAffineTransform) {
        let sx = render.width / picture.width, sy = render.height / picture.height
        let gw = Double(width) / scale, gh = Double(height) / scale
        // The grid's bottom-left in the picture (Core Image coordinates), then in the rendering.
        let px = picture.minX + origin.x, py = picture.minY + picture.height - origin.y - gh
        let rect = CGRect(x: render.minX + (px - picture.minX) * sx, y: render.minY + (py - picture.minY) * sy,
                          width: gw * sx, height: gh * sy)
        let transform = CGAffineTransform(scaleX: sx / scale, y: sy / scale)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        return (rect, transform)
    }

    /// `image` onto a `width` × `height` grid by `toGrid` (Core Image coordinates), RGBA per
    /// pixel, rows top first; reduced with Lanczos.
    static func sample(_ image: CIImage, _ toGrid: CGAffineTransform, width w: Int, height h: Int) -> [Float] {
        let s = abs(toGrid.a)
        let fitted = s < 0.99
            ? image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: s, kCIInputAspectRatioKey: abs(toGrid.d) / s,
            ]).transformed(by: CGAffineTransform(translationX: toGrid.tx, y: toGrid.ty))
            : image.clampedToExtent().transformed(by: toGrid)
        return EditRenderer.rgbaFloats(fitted, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: nil)
    }

    // MARK: Measuring

    /// Every face's grid, measured on `guide` (sRGB-encoded) and the faces' skin.
    static func measure(_ faces: FaceParts, guide: CIImage, picture: CGRect) -> [Grid] {
        guard let skin = faces.mask(.skin) else { return [] }
        let linear = guide.applyingFilter("CISRGBToneCurveToLinear")
        return faces.faces.indices.compactMap { measure(faces.faces[$0], index: $0, linear: linear, skin: skin, picture: picture) }
    }

    /// One face's grid; nil when it's too small or its landmarks don't make a region.
    static func measure(_ face: FaceParts.Face, index: Int, linear: CIImage, skin: CIImage, picture: CGRect) -> Grid? {
        let T = EyeShadowTuning.self
        let P = face.points
        guard P.count >= 478 else { return nil }
        let axes = FaceAxes(P)
        guard axes.D > 1, axes.faceWidth > 1 else { return nil }
        let scale = min(1, T.gridFaceWidth / axes.faceWidth)
        guard axes.faceWidth * scale >= T.minFaceWidth else { return nil }
        // The face's outline with a margin, within the picture (pixels, top-left origin).
        let oval = FaceMeshTopology.faceOval.map { P[$0] }
        let m = T.margin * axes.faceWidth
        let box = CGRect(x: oval.map(\.x).min()! - m, y: oval.map(\.y).min()! - m,
                         width: oval.map(\.x).max()! - oval.map(\.x).min()! + 2 * m,
                         height: oval.map(\.y).max()! - oval.map(\.y).min()! + 2 * m)
            .intersection(CGRect(origin: .zero, size: picture.size)).integral
        guard box.width > 8, box.height > 8 else { return nil }
        let w = Int((box.width * scale).rounded(.up)), h = Int((box.height * scale).rounded(.up))
        let origin = box.origin
        // Picture and skin onto the grid.
        func onGrid(_ image: CIImage) -> [Float] {
            let place = placement(origin: origin, scale: scale, width: w, height: h, picture: picture, render: image.extent)
            return sample(image, place.transform.inverted(), width: w, height: h)
        }
        let rgba = onGrid(linear), skinGrid = onGrid(skin)
        var rgb = [Float](repeating: 0, count: w * h * 3), partsSkin = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            rgb[i * 3] = rgba[i * 4]; rgb[i * 3 + 1] = rgba[i * 4 + 1]; rgb[i * 3 + 2] = rgba[i * 4 + 2]
            partsSkin[i] = skinGrid[i * 4]
        }
        // Landmarks onto the grid.
        let G = P.map { CGPoint(x: ($0.x - origin.x) * scale, y: ($0.y - origin.y) * scale) }
        guard let masks = regionMasks(G, width: w, height: h, skin: partsSkin) else { return nil }
        let l = lifts(rgb: rgb, width: w, height: h, masks: masks)
        return Grid(width: w, height: h, origin: origin, scale: scale, upper: l.upper, lower: l.lower, colour: l.colour,
                    strength: l.strength, face: index)
    }

    /// A face's directions in its landmarks' coordinates: across (its right eye → its left),
    /// down (toward the mouth), the eye line's middle, D and the face's width.
    struct FaceAxes {
        let across: SIMD2<Double>, down: SIMD2<Double>, middle: SIMD2<Double>
        let D: Double, faceWidth: Double

        init(_ P: [CGPoint]) {
            func v(_ p: CGPoint) -> SIMD2<Double> { SIMD2(Double(p.x), Double(p.y)) }
            let right = v(P[FaceMeshTopology.rightIrisCentre]), left = v(P[FaceMeshTopology.leftIrisCentre])
            let d = left - right, len = max((d * d).sum().squareRoot(), 1e-6)
            let across = d / len, middle = (right + left) / 2
            var down = SIMD2(-across.y, across.x)
            let lip = v(P[FaceMeshTopology.upperLipTop]) - middle
            if (lip * down).sum() < 0 { down = -down }
            let xs = FaceMeshTopology.faceOval.map { (v(P[$0]) * across).sum() }
            (self.across, self.down, self.middle) = (across, down, middle)
            D = (lip * down).sum()
            faceWidth = (xs.max() ?? 0) - (xs.min() ?? 0)
        }
    }

    /// The masks the lifts are measured with, on a grid.
    struct Masks {
        let width: Int, height: Int
        /// Face width on the grid, pixels.
        let faceWidth: Double
        /// The region (0…1): where lifts land.
        let region: [Float]
        /// Skin the light is measured on: the face parts' skin, inside the outline, no eyes (with
        /// room for lashes) or brows.
        let skin: [Float]
        /// 1 above the eye line (Brow Shadow's), 0 below (Under Eyes').
        let upper: [Float]
        /// The reference: skin round the region.
        let ring: [Float]
        /// The region's outline (grid pixels), for drawing.
        let outline: [CGPoint]
        /// The eyes' outlines filled, unsoftened.
        var eyesHard: [Float] = []
    }

    /// The region and its reference from a face's landmarks on a `width` × `height` grid (pixels,
    /// top-left origin), and the face parts' skin there.
    static func regionMasks(_ P: [CGPoint], width w: Int, height h: Int, skin partsSkin: [Float], ring wantsRing: Bool = true) -> Masks? {
        let T = EyeShadowTuning.self, M = FaceMeshTopology.self
        let axes = FaceAxes(P)
        let fw = axes.faceWidth, D = axes.D
        guard fw > 4, D > 1 else { return nil }
        func v(_ p: CGPoint) -> SIMD2<Double> { SIMD2(Double(p.x), Double(p.y)) }
        func pt(_ s: SIMD2<Double>) -> CGPoint { CGPoint(x: s.x, y: s.y) }
        let down = axes.down

        /// One eye's part of the outline: its lower edge inner → outer, then up its outer side.
        func side(lid: [Int], brow: [Int], outer: Int, inner: Int, outward: SIMD2<Double>) -> [SIMD2<Double>] {
            let eyeWidth = ((v(P[outer]) - v(P[inner])) * (v(P[outer]) - v(P[inner]))).sum().squareRoot()
            let drop = T.depth * D * down
            let lower = lid.map { v(P[$0]) + drop }
            let pad = outward * (T.outerReach * eyeWidth)
            let outerLow = lower[0] + pad, outerMid = v(P[outer]) + pad * 1.15, outerTop = v(P[brow[0]]) + pad * 0.5
            let innerLow = v(P[inner]) + (T.innerDrop * D) * down - outward * (0.12 * eyeWidth)
            // `lid` runs outer → inner; its inner corner itself is left out (innerLow stands for it).
            var edge = [innerLow]
            edge.append(contentsOf: lower.reversed().dropFirst())
            edge.append(contentsOf: [outerLow, outerMid, outerTop])
            return edge
        }
        let right = side(lid: M.rightLowerLid, brow: M.rightBrowLower, outer: M.rightEyeOuter, inner: M.rightEyeInner,
                         outward: -axes.across)
        let left = side(lid: M.leftLowerLid, brow: M.leftBrowLower, outer: M.leftEyeOuter, inner: M.leftEyeInner,
                        outward: axes.across)
        let browsInner = v(P[M.rightBrowLower.last!]) + v(P[M.leftBrowLower.last!])
        let bridgeTop = v(P[M.noseBridgeTop]) * 0.5 + browsInner / 4
        let notch = axes.middle + (T.bridgeDrop * D) * down
        // Right brow (outer → inner), between the brows, left brow (inner → outer), left outer
        // side down and lower edge (outer → inner), the notch, right lower edge (inner → outer)
        // and outer side up.
        var outline: [SIMD2<Double>] = M.rightBrowLower.map { v(P[$0]) }
        outline.append(bridgeTop)
        outline.append(contentsOf: M.leftBrowLower.reversed().map { v(P[$0]) })
        outline.append(contentsOf: left.reversed())
        outline.append(notch)
        outline.append(contentsOf: right)
        let poly = outline.map(pt)

        func pts(_ idx: [Int]) -> [CGPoint] { idx.map { P[$0] } }
        let hard = fill(poly, w, h)
        let area = blur(hard, w, h, T.feather * fw)
        let eyesHard = zip(fill(pts(M.rightEye), w, h), fill(pts(M.leftEye), w, h)).map { max($0, $1) }
        let eyes = blur(grow(eyesHard, w, h, radius: Int((T.eyeGrow * fw).rounded())), w, h, T.eyeSoften * fw)
        let brows = zip(blur(fill(pts(M.rightBrowUpper) + pts(M.rightBrowLower).reversed(), w, h), w, h, 0.006 * fw),
                        blur(fill(pts(M.leftBrowUpper) + pts(M.leftBrowLower).reversed(), w, h), w, h, 0.006 * fw)).map { max($0, $1) }
        let oval = blur(fill(pts(M.faceOval), w, h), w, h, 0.01 * fw)
        // The reference's parts (`ring`), when wanted.
        let none = [Float](repeating: 0, count: wantsRing ? 0 : w * h)
        let lips = wantsRing ? blur(fill(pts(M.lipsOuter), w, h), w, h, 0.01 * fw) : none
        let near = wantsRing ? blur(hard, w, h, 0.01 * fw) : none
        let reach = wantsRing ? blur(hard, w, h, T.ringReach * fw) : none

        var skin = [Float](repeating: 0, count: w * h), region = skin, upper = skin, ring = skin
        let split = Float(T.split * D)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                skin[i] = partsSkin[i] * oval[i] * (1 - eyes[i]) * (1 - brows[i])
                region[i] = area[i] * skin[i]
                let offset = SIMD2(Double(x) + 0.5, Double(y) + 0.5) - axes.middle
                let along = Float((offset * down).sum())
                upper[i] = min(max(0.5 - along / split, 0), 1)
                if wantsRing { ring[i] = min(reach[i] * 3, 1) * (1 - near[i]) * skin[i] * (1 - lips[i]) }
            }
        }
        return Masks(width: w, height: h, faceWidth: fw, region: region, skin: skin, upper: upper, ring: ring, outline: poly,
                     eyesHard: eyesHard)
    }

    /// The lifts at full amount (stops): Brow Shadow's, Under Eyes' light and colour (three per
    /// pixel). `rgb`: linear light, three per pixel, rows top first.
    static func lifts(rgb: [Float], width w: Int, height h: Int, masks: Masks) -> (upper: [Float], lower: [Float], colour: [Float], strength: Float) {
        let T = EyeShadowTuning.self
        let n = w * h, fw = masks.faceWidth
        let toe = Float(pow(2.0, -8.0))
        var L = [Float](repeating: 0, count: n)
        var chroma = [[Float]](repeating: [Float](repeating: 0, count: n), count: 3)
        for i in 0..<n {
            let r = max(rgb[i * 3], 0), g = max(rgb[i * 3 + 1], 0), b = max(rgb[i * 3 + 2], 0)
            let l = log2(0.2126 * r + 0.7152 * g + 0.0722 * b + toe)
            L[i] = l
            chroma[0][i] = log2(r + toe) - l; chroma[1][i] = log2(g + toe) - l; chroma[2][i] = log2(b + toe) - l
        }
        let zero = [Float](repeating: 0, count: n)
        let sk = masks.skin, ring = masks.ring, m = masks.region, upper = masks.upper
        guard ring.contains(where: { $0 > 0.5 }), m.contains(where: { $0 > 0.05 }) else { return (zero, zero, zero + zero + zero, 0) }
        /// blur(x · weight) / blur(weight): `x` where `weight` is, stretched over where it isn't.
        func nconv(_ x: [Float], _ weight: [Float], _ sigma: Double) -> [Float] {
            let num = blur(zip(x, weight).map { $0 * $1 }, w, h, sigma), den = blur(weight, w, h, sigma)
            return zip(num, den).map { $0 / max($1, 1e-4) }
        }
        // Thin dark features out: non-skin filled from the skin round it, then a grey closing.
        let around = nconv(L, sk, T.closing * fw)
        var filled = zero
        for i in 0..<n { filled[i] = sk[i] * L[i] + (1 - sk[i]) * around[i] }
        let radius = max(Int(T.closing * fw) | 1, 1) / 2
        let closed = shrink(grow(filled, w, h, radius: radius), w, h, radius: radius)
        // Expected (the reference, its shine clipped, stretched over the region) and own light.
        var reference: [Float] = []
        for i in 0..<n where ring[i] > 0.5 { reference.append(closed[i]) }
        let high = percentile(reference, T.referenceClip)
        let expected = nconv(closed.map { min($0, high) }, ring, T.expectedSigma * fw)
        let own = nconv(closed, sk, T.ownSigma * fw)
        var upperLift = zero, lowerLift = zero, colour = [Float](repeating: 0, count: n * 3)
        let ringChroma = chroma.map { nconv($0, ring, T.expectedSigma * fw) }
        let ownChroma = chroma.map { nconv($0, sk, T.ownSigma * fw) }
        let maxLift = Float(T.maxLift)
        let colourShare = Float(T.colourShare), follow = Float(T.colourFollows)
        var shortfall = zero
        for i in 0..<n { shortfall[i] = max(expected[i] - own[i], 0) }
        // The face's strength: each zone's median shortfall against its allowance.
        func strength(above: Bool, allowance: Double) -> Float {
            var zone: [Float] = []
            for i in 0..<n where m[i] > 0.3 && (upper[i] > 0.5) == above { zone.append(shortfall[i]) }
            guard zone.count > 20 else { return 0 }
            let t = min(max((Double(percentile(zone, 0.5)) - allowance) / (T.gateRise * allowance), 0), 1)
            return Float(T.share * t * t * (3 - 2 * t))
        }
        let k = max(strength(above: true, allowance: T.browAllowance), strength(above: false, allowance: T.underAllowance))
        guard k > 0 else { return (zero, zero, zero + zero + zero, 0) }
        for i in 0..<n where m[i] > 0.001 {
            let lift = maxLift * tanh(shortfall[i] * k / maxLift) * m[i]
            upperLift[i] = lift * upper[i]
            lowerLift[i] = lift * (1 - upper[i])
            let follows = min(lift / follow, 1) * (1 - upper[i])
            for c in 0..<3 { colour[i * 3 + c] = (ringChroma[c][i] - ownChroma[c][i]) * colourShare * m[i] * follows }
        }
        return (upperLift, lowerLift, colour, k)
    }

    // MARK: Grid helpers

    static func blur(_ v: [Float], _ w: Int, _ h: Int, _ sigma: Double) -> [Float] {
        sigma >= 0.3 ? EditAnalysis.blur(v, width: w, height: h, sigma: sigma) : v
    }

    /// A polygon (grid pixels, top-left origin) filled into a `w` × `h` grid, rows top first.
    static func fill(_ points: [CGPoint], _ w: Int, _ h: Int) -> [Float] {
        var bytes = [UInt8](repeating: 0, count: w * h)
        guard points.count > 2,
              let c = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return [Float](repeating: 0, count: w * h) }
        c.setFillColor(gray: 1, alpha: 1)
        // The context's origin is bottom-left; its first row in memory is the top.
        c.move(to: CGPoint(x: points[0].x, y: CGFloat(h) - points[0].y))
        for p in points.dropFirst() { c.addLine(to: CGPoint(x: p.x, y: CGFloat(h) - p.y)) }
        c.closePath()
        c.fillPath()
        return bytes.map { Float($0) / 255 }
    }

    /// The largest (`grow`) or smallest (`shrink`) value within a disc of `radius` grid pixels.
    static func grow(_ v: [Float], _ w: Int, _ h: Int, radius: Int) -> [Float] { morph(v, w, h, disc(radius), max) }
    static func shrink(_ v: [Float], _ w: Int, _ h: Int, radius: Int) -> [Float] { morph(v, w, h, disc(radius), min) }

    private static func disc(_ r: Int) -> [(Int, Int)] {
        guard r > 0 else { return [] }
        var offsets: [(Int, Int)] = []
        for dy in -r...r { for dx in -r...r where dx * dx + dy * dy <= r * r { offsets.append((dx, dy)) } }
        return offsets
    }

    /// The `pick` of each pixel and those at `offsets` from it (clamped at the edges).
    private static func morph(_ v: [Float], _ w: Int, _ h: Int, _ offsets: [(Int, Int)], _ pick: (Float, Float) -> Float) -> [Float] {
        guard !offsets.isEmpty else { return v }
        var out = v
        for y in 0..<h {
            for x in 0..<w {
                var best = v[y * w + x]
                for (dx, dy) in offsets {
                    let xx = min(max(x + dx, 0), w - 1), yy = min(max(y + dy, 0), h - 1)
                    best = pick(best, v[yy * w + xx])
                }
                out[y * w + x] = best
            }
        }
        return out
    }
}

/// Landmarks the eye region is drawn from, beyond the outlines `convert.py` writes into
/// `FaceMeshTopology` (MediaPipe Face Mesh V2's indices; "right" is the subject's right).
extension FaceMeshTopology {
    static let rightIrisCentre = 468, leftIrisCentre = 473
    static let rightEyeOuter = 33, rightEyeInner = 133, leftEyeOuter = 263, leftEyeInner = 362
    /// Lower lids, outer corner → inner corner.
    static let rightLowerLid = [33, 7, 163, 144, 145, 153, 154, 155, 133]
    static let leftLowerLid = [263, 249, 390, 373, 374, 380, 381, 382, 362]
    /// The top of the upper lip's middle, and the nose bridge between the eyes.
    static let upperLipTop = 0, noseBridgeTop = 168
}
