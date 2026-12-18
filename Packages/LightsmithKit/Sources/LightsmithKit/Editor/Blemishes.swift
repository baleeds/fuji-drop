import CoreGraphics
import CoreImage
import Foundation

/// Face Enhance's Blemishes and Smooth Skin's colour model (prototyped in tools/skin-smoothing).
/// Shares of the face's width (`fw`, its outline across the eyes).
enum BlemishTuning {
    /// Each face is searched on a grid where it's at most this wide (pixels): a spot of 0.5 % of
    /// it is 2 pixels across.
    static let gridFaceWidth = 400.0
    /// Faces narrower than this in the picture (pixels) are left alone: their spots are a pixel.
    static let minFaceWidth = 100.0

    /// Brightness, as shares of the face's bright skin (its `brightPercentile`): the log toe (6
    /// stops under it) and the floor under which skin is too dark to trust (3.6 stops under it).
    /// Relative, so an under- or overexposed picture finds the same spots (tools/skin-smoothing,
    /// dark_test.py). The bright skin, not the median: on a face half in shadow the median sits in
    /// the shadow, and its noise reads as spots.
    static let brightPercentile = 0.85
    static let toeShare: Float = 0.015625, floorShare: Float = 0.08

    /// A spot is redder (haemoglobin) than the skin round it (`near` × fw) by `minRedder`, at a
    /// little above pore size (`detail` × fw); its strongest point stands out by `peakSpreads`
    /// times the face's own spread of redness above its median, and by `minPeak` at least.
    static let near = 0.02, detail = 0.003
    static let minRedder: Float = 0.1, minPeak: Float = 0.16, peakSpreads: Float = 5
    /// Not much darker than the skin round it (stops): hair, holes.
    static let maxDarker: Float = 0.75
    /// Its longest side, × fw: smaller is a pore, larger a flush or the light (Smooth Skin's).
    static let minSize = 0.005, maxSize = 0.05
    /// Long and thin is a crease: longer than `creaseLength` × fw with an area under
    /// `creaseFill` × its length squared.
    static let creaseLength = 0.015, creaseFill = 0.2
    /// Grown by this (× fw) so the heal covers the spot's halo, then softened by `detail`.
    static let grow = 0.005

    /// Where spots may be: this far (× fw) inside the skin's edge; where the light (blurred at
    /// `lightReach` × fw) changes by less than `maxSlope` stops over that reach, and is within
    /// `maxOffLight` stops of the skin's average at `averageReach` × fw.
    static let inset = 0.02, lightReach = 0.03, maxSlope: Float = 0.5, maxOffLight: Float = 0.5, averageReach = 0.08
    /// Holes (nostrils, a mouth's corner): skin more than `holeDepth` stops darker than its
    /// average, with a margin of `holeMargin` × fw, never heals from or is healed.
    static let holeDepth: Float = 1.3, holeMargin = 0.01
    /// A spot must stand out by this many times the noise's spread carried to its size.
    static let noiseTimes: Float = 8
    /// The eyes, brows and lips cut out, grown by this × fw.
    static let partsMargin = 0.015
    /// Nose tip and wings (landmark, radius × fw): round, redder bumps of the face's own form.
    static let nose: [(Int, Double)] = [(1, 0.08), (4, 0.06), (2, 0.06), (94, 0.05), (98, 0.06), (327, 0.06),
                                        (129, 0.06), (358, 0.06), (64, 0.05), (294, 0.05)]

    /// The heal: the clean skin round a spot (`ring` × fw, at least 2 pixels) fills it, with
    /// texture finer than `texture` × fw (pores) put back.
    static let ring = 0.02, texture = 0.003

    /// Smooth Skin: redness against the skin's average at `evenWide` × fw, finer than `evenFine`
    /// × fw (pores) kept. Raised redness from `evenFrom` stops, all of it by `evenTo`, taken
    /// away by `evenShare`; paler than average, `paleShare` of it.
    static let evenFine = 0.008, evenWide = 0.06
    static let evenFrom = 0.03, evenTo = 0.15, evenShare = 0.85, paleShare = 0.2
}

enum Blemishes {
    /// One face's blemishes: how much each pixel heals at full amount (0…1), on its grid (rows
    /// top first), laid as `EyeShadows.Grid` is.
    struct Grid: Sendable {
        let width: Int, height: Int
        let origin: CGPoint
        let scale: Double
        let heal: [Float]
        let face: Int
    }

    // MARK: Skin colour

    /// Skin's colour in stops (each channel's departure from their mean): melanin and
    /// haemoglobin, each a direction in it, from their optical densities (red, green, blue),
    /// absorbing more being fewer stops.
    static let haemoglobin = SIMD3<Double>(0.516667, -0.383333, -0.133333)
    static let melanin = SIMD3<Double>(0.283333, 0.033333, -0.316667)
    /// How much of each there is, from a pixel's stops (least squares; each row sums to 0, so the
    /// channels' mean, light, doesn't count).
    static let haemoglobinRow = SIMD3<Double>(0.927152, -1.589404, 0.662252)
    static let melaninRow = SIMD3<Double>(0.662252, 1.721854, -2.384106)

    // MARK: Measuring

    /// Every face's blemishes, found on `guide` (the decode at the base exposure, sRGB-encoded)
    /// and the faces' skin.
    static func measure(_ faces: FaceParts, guide: CIImage, picture: CGRect) -> [Grid] {
        guard let skin = faces.mask(.skin) else { return [] }
        let linear = guide.applyingFilter("CISRGBToneCurveToLinear")
        let perPixel = guide.extent.width / picture.width
        return faces.faces.indices.compactMap {
            measure(faces.faces[$0], index: $0, linear: linear, skin: skin, picture: picture, perPixel: perPixel)
        }
    }

    static func measure(_ face: FaceParts.Face, index: Int, linear: CIImage, skin: CIImage, picture: CGRect,
                        perPixel: Double) -> Grid? {
        let T = BlemishTuning.self, M = FaceMeshTopology.self
        let P = face.points
        guard P.count >= 478 else { return nil }
        let axes = EyeShadows.FaceAxes(P)
        guard axes.faceWidth >= T.minFaceWidth else { return nil }
        let scale = perPixel * min(1, T.gridFaceWidth / (axes.faceWidth * perPixel))
        let fw = axes.faceWidth * scale
        // The face's outline, carried up a quarter of its height to the hairline, with room for
        // the averages' reach.
        let oval = M.faceOval.map { P[$0] }
        let top = oval.map(\.y).min()!, bottom = oval.map(\.y).max()!
        let m = 0.1 * axes.faceWidth
        let x0 = oval.map(\.x).min()! - m, y0 = top - 0.25 * (bottom - top) - m
        let box = CGRect(x: x0, y: y0, width: oval.map(\.x).max()! + m - x0, height: bottom + m - y0)
            .intersection(CGRect(origin: .zero, size: picture.size)).integral
        let w = Int((box.width * scale).rounded()), h = Int((box.height * scale).rounded())
        guard w > 16, h > 16 else { return nil }
        func onGrid(_ image: CIImage) -> [Float] {
            let place = EyeShadows.placement(origin: box.origin, scale: scale, width: w, height: h, picture: picture,
                                             render: image.extent)
            return EyeShadows.sample(image, place.transform.inverted(), width: w, height: h)
        }
        let px = onGrid(linear), skinPx = onGrid(skin)
        let n = w * h
        var rgb = [Float](repeating: 0, count: n * 3)
        for i in 0..<n { for c in 0..<3 { rgb[i * 3 + c] = px[i * 4 + c] } }
        // Landmarks onto the grid: the eyes, brows and lips out of the skin; the nose avoided.
        let G = P.map { CGPoint(x: ($0.x - box.minX) * scale, y: ($0.y - box.minY) * scale) }
        func pts(_ idx: [Int]) -> [CGPoint] { idx.map { G[$0] } }
        let fill = EyeShadows.fill
        var parts = [Float](repeating: 0, count: n)
        for poly in [pts(M.rightEye), pts(M.leftEye), pts(M.lipsOuter),
                     pts(M.rightBrowUpper) + pts(M.rightBrowLower).reversed(),
                     pts(M.leftBrowUpper) + pts(M.leftBrowLower).reversed()] {
            for (i, v) in fill(poly, w, h).enumerated() where v > parts[i] { parts[i] = v }
        }
        parts = EditAnalysis.dilate(parts, width: w, height: h, radius: max(1, Int((T.partsMargin * fw).rounded())))
        let skinGrid = (0..<n).map { skinPx[$0 * 4] * (1 - parts[$0]) }
        let avoid = discs(T.nose.map { (G[$0.0], $0.1 * fw) }, w, h)
        let heal = find(rgb: rgb, skin: skinGrid, avoid: avoid, width: w, height: h, faceWidth: fw)
        guard heal.contains(where: { $0 > 0.01 }) else { return nil }
        return Grid(width: w, height: h, origin: box.origin, scale: scale, heal: heal, face: index)
    }

    /// Filled discs (centre, radius in grid pixels) on a `w` × `h` grid.
    static func discs(_ discs: [(CGPoint, Double)], _ w: Int, _ h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        for (c, r) in discs {
            let r2 = r * r
            let y0 = max(0, Int(c.y - r)), y1 = min(h - 1, Int(c.y + r))
            let x0 = max(0, Int(c.x - r)), x1 = min(w - 1, Int(c.x + r))
            guard y0 <= y1, x0 <= x1 else { continue }
            for y in y0...y1 { for x in x0...x1 {
                let dx = Double(x) + 0.5 - c.x, dy = Double(y) + 0.5 - c.y
                if dx * dx + dy * dy <= r2 { out[y * w + x] = 1 }
            } }
        }
        return out
    }

    /// How much each pixel heals (0…1): patches clearly redder than the skin round them, any
    /// shape, as long as they're small. `rgb`: linear light, three per pixel, rows top first;
    /// `skin` 0…1; `avoid`: where never to look (the nose); `faceWidth` in grid pixels.
    static func find(rgb: [Float], skin: [Float], avoid: [Float], width w: Int, height h: Int, faceWidth fw: Double) -> [Float] {
        let T = BlemishTuning.self
        let n = w * h
        let zero = [Float](repeating: 0, count: n)
        func blur(_ v: [Float], _ sigma: Double) -> [Float] { EyeShadows.blur(v, w, h, sigma) }
        /// blur(x · weight) / blur(weight): the skin's own average round each pixel.
        func average(_ x: [Float], _ weight: [Float], _ sigma: Double) -> [Float] {
            let num = blur(zip(x, weight).map { $0 * $1 }, sigma), den = blur(weight, sigma)
            return zip(num, den).map { $0 / ($1 + 1e-4) }
        }
        // Brightness relative to the face's bright skin.
        var lit: [Float] = []
        for i in 0..<n where skin[i] > 0.5 { lit.append((rgb[i * 3] + rgb[i * 3 + 1] + rgb[i * 3 + 2]) / 3) }
        guard lit.count > 100 else { return zero }
        let bright = percentile(lit, T.brightPercentile)
        guard bright > 0 else { return zero }
        let toe = T.toeShare * bright, floor = log2(T.floorShare * bright)
        var shade = zero, hb = zero, mel = zero
        let hr = SIMD3<Float>(haemoglobinRow), mr = SIMD3<Float>(melaninRow)
        for i in 0..<n {
            let s = SIMD3<Float>(log2(max(rgb[i * 3], 0) + toe), log2(max(rgb[i * 3 + 1], 0) + toe), log2(max(rgb[i * 3 + 2], 0) + toe))
            shade[i] = (s.x + s.y + s.z) / 3
            hb[i] = (s * hr).sum(); mel[i] = (s * mr).sum()
        }
        // The skin without holes, so nothing heals from them.
        let around = average(shade, skin, T.averageReach * fw)
        var holes = zero
        for i in 0..<n where shade[i] < around[i] - T.holeDepth { holes[i] = 1 }
        holes = EditAnalysis.dilate(holes, width: w, height: h, radius: max(1, Int(T.holeMargin * fw)))
        let m = (0..<n).map { skin[$0] * (1 - holes[$0]) }

        // Where a spot may be: well inside the skin (a mask's edge makes bumps of its own), lit
        // (deep shadow's colour is mostly noise), not across the light's own edges.
        let inside = EditAnalysis.erode(skin.map { $0 > 0.5 ? Float(1) : 0 }, width: w, height: h,
                                        radius: max(1, Int(T.inset * fw)))
        let light = blur(shade, T.lightReach * fw)
        let lightAverage = average(shade, m, T.averageReach * fw)
        var allowed = [Bool](repeating: false, count: n)
        let reach = Float(T.lightReach * fw)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                guard inside[i] > 0.5, avoid[i] < 0.5, shade[i] > floor else { continue }
                let gx = (light[y * w + min(x + 1, w - 1)] - light[y * w + max(x - 1, 0)]) / Float(min(x + 1, w - 1) - max(x - 1, 0))
                let gy = (light[min(y + 1, h - 1) * w + x] - light[max(y - 1, 0) * w + x]) / Float(min(y + 1, h - 1) - max(y - 1, 0))
                allowed[i] = (gx * gx + gy * gy).squareRoot() * reach < T.maxSlope && abs(light[i] - lightAverage[i]) < T.maxOffLight
            }
        }

        // Redder than the skin round it, not browner (a mole, a freckle, stubble), not much
        // darker (hair, holes), and out of the noise.
        let near = T.near * fw, d = T.detail * fw
        let hbAround = average(hb, m, near)
        let hOut = zip(blur(hb, d), hbAround).map { $0 - $1 }
        let melOut = zip(blur(mel, d), average(mel, m, near)).map { $0 - $1 }
        let darker = zip(average(shade, m, near), blur(shade, d)).map { $0 - $1 }
        let noise = average(zip(hb, blur(hb, 1)).map { ($0 - $1) * ($0 - $1) }, m, 0.03 * fw).map { $0.squareRoot() }
        let sig = Float(max(d, 0.5))
        let noiseScale = T.noiseTimes / (4 * Float.pi * sig * sig).squareRoot()
        var core = [Bool](repeating: false, count: n)
        for i in 0..<n where allowed[i] {
            core[i] = hOut[i] > T.minRedder && hOut[i] > max(melOut[i], 0) && darker[i] < T.maxDarker
                && hOut[i] > noise[i] * noiseScale
        }
        // How much this face's redness varies anyway.
        var spread: [Float] = []
        for i in 0..<n where allowed[i] && m[i] > 0.5 { spread.append(hOut[i]) }
        guard !spread.isEmpty else { return zero }
        let median = percentile(spread, 0.5)
        let mad = 1.4826 * percentile(spread.map { abs($0 - median) }, 0.5)
        let peakNeeded = max(T.minPeak, median + T.peakSpreads * mad)

        // Each patch (8-connected) kept when small, not a crease, and strong enough somewhere.
        var spots = zero
        var label = [Int32](repeating: 0, count: n)
        var stack: [Int] = [], members: [Int] = []
        let lo = T.minSize * fw, hi = T.maxSize * fw
        var next: Int32 = 0
        for start in 0..<n where core[start] && label[start] == 0 {
            next += 1
            label[start] = next
            stack = [start]; members = []
            var minX = w, maxX = 0, minY = h, maxY = 0
            var peak: Float = -.infinity
            while let i = stack.popLast() {
                members.append(i)
                let x = i % w, y = i / w
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                peak = max(peak, hOut[i])
                for dy in -1...1 { for dx in -1...1 where dx != 0 || dy != 0 {
                    let xx = x + dx, yy = y + dy
                    guard xx >= 0, xx < w, yy >= 0, yy < h else { continue }
                    let j = yy * w + xx
                    if core[j] && label[j] == 0 { label[j] = next; stack.append(j) }
                } }
            }
            let long = Double(max(maxX - minX + 1, maxY - minY + 1))
            guard long >= lo, long <= hi, peak >= peakNeeded else { continue }
            if Double(members.count) < T.creaseFill * long * long && long > T.creaseLength * fw { continue }
            for i in members { spots[i] = 1 }
        }
        guard spots.contains(1) else { return zero }
        let grown = EyeShadows.grow(spots, w, h, radius: max(1, Int((T.grow * fw).rounded())))
        return blur(grown, max(1, d)).map { min($0, 1) }
    }
}
