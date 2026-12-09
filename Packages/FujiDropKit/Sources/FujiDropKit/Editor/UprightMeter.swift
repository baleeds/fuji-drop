import CoreGraphics
import CoreImage
import Foundation
import simd

/// Measures how the camera was turned from the picture's straight lines (docs/AUTO-PLAN.md,
/// Straightening): the roll (Straighten) from level lines (a horizon, a shoreline, a roofline) and
/// from upright ones (tree trunks, posts, door frames), and the tip (Vertical) from where the
/// upright ones meet. Reads nothing when the lines don't agree: a portrait against a soft
/// background has none, and is left alone. Level lines along the sky's edge count in full (a
/// horizon, a ridge, a shoreline under the sky); others at half, so they must run twice as far (a
/// deck board or a step far from the sky is rarely level); in a picture without sky, where it says
/// nothing, at `withoutSky`.
///
/// Segments are found as in LSD (von Gioi et al., "LSD: a Line Segment Detector", 2012), simply:
/// pixels whose gradients point the same way grown into regions, each region a segment if it's
/// long and thin.
public enum UprightMeter {
    /// A straight edge in the picture, in pixels (y down).
    public struct Segment: Sendable, Hashable, Codable {
        public var a: SIMD2<Double>
        public var b: SIMD2<Double>
        public var length: Double { simd_distance(a, b) }
        /// Degrees from level, −90…90; positive runs down to the right.
        public var angle: Double {
            let d = b - a
            var t = atan2(d.y, d.x) * 180 / .pi
            if t > 90 { t -= 180 } else if t <= -90 { t += 180 }
            return t
        }
        /// Degrees from upright, −90…90; positive leans its top to the right (y down).
        public var lean: Double {
            var d = b - a
            if d.y < 0 { d = -d }
            return -atan2(d.x, d.y) * 180 / .pi
        }
    }

    /// What the lines say.
    public struct Reading: Sendable, Codable {
        /// Straighten that levels the picture (degrees, positive counter-clockwise), from the level
        /// lines; nil when they don't agree.
        public var level: Double?
        /// The same, from the upright lines (their meeting point); nil when they don't agree.
        public var upright: Double?
        /// The level lines' angle counted without the sky's weight (`skyWeight`): too weak to level
        /// the picture alone, but enough to doubt the upright lines when it disagrees (a level
        /// roofline over posts that lean).
        public var levelHint: Double?
        /// Vertical: the degrees the camera was tipped up, from where the upright lines meet; nil
        /// without them.
        public var vertical: Double?
        /// The level and upright lines that agree, for showing.
        public var levelLines: [Segment] = []
        public var uprightLines: [Segment] = []
        /// Every segment found (long enough), for showing.
        public var segments: [Segment] = []

        /// Straighten from both: their length-weighted mean when they agree, none when they don't.
        public var straighten: Double? {
            switch (level, upright) {
            case let (l?, u?):
                guard abs(l - u) <= UprightMeter.agreement * 2 else { return nil }
                let (wl, wu) = (levelLines.reduce(0) { $0 + $1.length }, uprightLines.reduce(0) { $0 + $1.length })
                return (l * wl + u * wu) / (wl + wu)
            case let (l?, nil): return l
            case let (nil, u?):
                if let hint = levelHint, abs(hint - u) > UprightMeter.agreement * 2 { return nil }
                return u
            default: return nil
            }
        }
    }

    /// Upright lines count once per column of the width, this many columns (`upright`).
    static let columns = 8
    /// Lines this far from level or upright (degrees) count as such.
    static let near = 6.0
    /// Lines agreeing to within this (degrees) count as one reading.
    static let agreement = 0.3
    /// The least a segment can be, as a fraction of the picture's long edge.
    static let shortest = 0.03

    /// `image` (any size; best around 1000 px) read for its lines. `focal35`: the lens's 35 mm
    /// equivalent (0: `Upright.defaultFocal35`). `sky`: the Sky map (`EditMasks.scene`), any size,
    /// over the same frame.
    public static func measure(_ image: CIImage, focal35: Double = 0, sky: CIImage? = nil) -> Reading {
        // Whole pixels only: a part-covered row or column at the edge would read as a level line.
        let x = image.extent
        let e = CGRect(x: ceil(x.minX), y: ceil(x.minY), width: floor(x.maxX) - ceil(x.minX),
                       height: floor(x.maxY) - ceil(x.minY))
        let (w, h) = (Int(e.width), Int(e.height))
        guard w > 8, h > 8 else { return Reading() }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8,
                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var luma = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            luma[i] = 0.299 * Float(px[i * 4]) + 0.587 * Float(px[i * 4 + 1]) + 0.114 * Float(px[i * 4 + 2])
        }
        var skyMask: [Float]?
        if let sky {
            var m = [Float](repeating: 0, count: w * h)
            EditRenderer.context.render(sky.fitted(to: e), toBitmap: &m, rowBytes: w * 4, bounds: e, format: .Rf, colorSpace: nil)
            skyMask = m
        }
        return measure(luma: luma, width: w, height: h, focal35: focal35, sky: skyMask)
    }

    /// `luma` (0…255, row 0 at the top) read for its lines; `sky` (0…1, the same size) where the
    /// sky is.
    public static func measure(luma: [Float], width w: Int, height h: Int, focal35: Double = 0, sky: [Float]? = nil) -> Reading {
        let long = Double(max(w, h))
        // Not the picture's own border: a segment running along one side (a horizon may run from
        // side to side).
        func alongSide(_ s: Segment) -> Bool {
            let (lo, hiX, hiY) = (3.0, Double(w) - 3, Double(h) - 3)
            return (s.a.x < lo && s.b.x < lo) || (s.a.y < lo && s.b.y < lo)
                || (s.a.x > hiX && s.b.x > hiX) || (s.a.y > hiY && s.b.y > hiY)
        }
        let segments = self.segments(luma: luma, width: w, height: h)
            .filter { $0.length >= shortest * long && !alongSide($0) }
        var reading = Reading(segments: segments)
        let weigh = skyWeight(sky, width: w, height: h)
        if let (angle, lines) = level(segments, width: Double(w), weight: weigh) {
            (reading.level, reading.levelLines) = (angle, lines)
        }
        reading.levelHint = level(segments, width: Double(w))?.0
        let f = Upright.focalPixels(focal35, extent: CGRect(x: 0, y: 0, width: w, height: h))
        if let (lean, tip, lines) = upright(segments, width: w, height: h, focal: f) {
            (reading.upright, reading.vertical, reading.uprightLines) = (lean, tip, lines)
        }
        return reading
    }

    /// The level lines' angle: the angle most of their length agrees on, from the lines that agree
    /// and lie along one long line (a horizon, a shoreline, a roofline: a third of the width, maybe
    /// in pieces), if any do. Many short level edges (deck boards, steps, logs) don't count: away
    /// from the horizon, a tipped and turned camera slopes them.
    static func level(_ segments: [Segment], width: Double, weight: (Segment) -> Double = { _ in 1 }) -> (Double, [Segment])? {
        // Each with its length as it counts (`skyWeight`).
        let candidates = segments.filter { abs($0.angle) <= near }.map { (segment: $0, counted: $0.length * weight($0)) }
        guard !candidates.isEmpty else { return nil }
        // The angle with the most length near it (a kernel of `agreement / 2`).
        let sigma = agreement / 2
        func score(_ t: Double) -> Double {
            candidates.reduce(0) { $0 + $1.counted * exp(-pow(($1.segment.angle - t) / sigma, 2) / 2) }
        }
        let scores = candidates.map { score($0.segment.angle) }
        let best = candidates[scores.indices.max { scores[$0] < scores[$1] }!].segment.angle
        let agreeing = candidates.filter { abs($0.segment.angle - best) <= agreement }
        // Along one line: within 3 px of each other across it.
        let t = best * .pi / 180, normal = SIMD2(-sin(t), cos(t))
        let across = agreeing.map { (simd_dot(($0.segment.a + $0.segment.b) / 2, normal), $0) }.sorted { $0.0 < $1.0 }
        var lines: [[(segment: Segment, counted: Double)]] = [], start = -Double.infinity
        for (offset, c) in across {
            if offset - start > 3 { lines.append([c]); start = offset } else { lines[lines.count - 1].append(c) }
        }
        let long = lines.filter { $0.reduce(0) { $0 + $1.counted } >= width * 0.3 }.flatMap { $0 }
        guard !long.isEmpty else { return nil }
        let length = long.reduce(0) { $0 + $1.counted }
        let mean = long.reduce(0) { $0 + $1.segment.angle * $1.counted } / length
        return (mean, long.map(\.segment))
    }

    /// Sky's edge: the band (this share of the long edge) either side of where sky meets land.
    static let skyEdgeNear = 0.03, skyEdgeFar = 0.10
    /// How much a level line counts beyond the sky's edge, in a picture with sky.
    static let farFromSky = 0.5
    /// How much a level line counts in a picture without sky (indoors, under trees): the sky says
    /// nothing there.
    static let withoutSky = 0.8

    /// Each segment's weight by how much of it lies along the sky's edge (`sky` over 0.5 meeting
    /// under 0.5): 1 within `skyEdgeNear` of it, 0.75 within `skyEdgeFar`, else `farFromSky`. All
    /// `withoutSky` without a sky (under 0.5 % of the picture).
    static func skyWeight(_ sky: [Float]?, width w: Int, height h: Int) -> (Segment) -> Double {
        guard let sky, sky.count == w * h, sky.reduce(0, { $0 + ($1 > 0.5 ? 1 : 0) }) * 200 >= sky.count else { return { _ in withoutSky } }
        let long = Double(max(w, h))
        let isSky = sky.map { $0 > 0.5 ? Float(1) : 0 }, isLand = isSky.map { 1 - $0 }
        func band(_ share: Double) -> [Float] {
            let r = max(1, Int(long * share))
            let nearSky = EditAnalysis.dilate(isSky, width: w, height: h, radius: r)
            let nearLand = EditAnalysis.dilate(isLand, width: w, height: h, radius: r)
            return zip(nearSky, nearLand).map { min($0, $1) }
        }
        let (near, far) = (band(skyEdgeNear), band(skyEdgeFar))
        return { s in
            let samples = 16
            var total = 0.0
            for k in 0...samples {
                let p = s.a + (s.b - s.a) * Double(k) / Double(samples)
                let (x, y) = (min(w - 1, max(0, Int(p.x))), min(h - 1, max(0, Int(p.y))))
                let i = y * w + x
                total += near[i] > 0 ? 1 : far[i] > 0 ? 0.75 : farFromSky
            }
            return total / Double(samples + 1)
        }
    }

    /// The upright lines' lean and the camera's tip, from where they meet (a point far above or
    /// below, or none: parallel), if enough of them agree on it (four, weighing a third of the
    /// height between them, spread over a third of the width), with the lines that do.
    static func upright(_ segments: [Segment], width w: Int, height h: Int, focal f: Double)
        -> (lean: Double, tip: Double, lines: [Segment])? {
        var lines = segments.filter { abs($0.lean) <= near }
        let c = SIMD2(Double(w) / 2, Double(h) / 2)
        // Each eighth of the width counts once, as much as its longest line: many edges of one
        // thing (a hanging banner, a person's clothes) don't outvote the posts.
        func column(_ s: Segment) -> Int { min(columns - 1, max(0, Int((s.a.x + s.b.x) / 2 / Double(w) * Double(columns)))) }
        func weights(_ lines: [Segment]) -> [Double] {
            var total = [Double](repeating: 0, count: columns), longest = total
            for s in lines { total[column(s)] += s.length; longest[column(s)] = max(longest[column(s)], s.length) }
            return lines.map { $0.length * longest[column($0)] / total[column($0)] }
        }
        var point = SIMD3<Double>(0, 1, 0)
        for _ in 0..<4 {
            guard lines.count >= 3 else { return nil }
            point = meeting(lines, weights: weights(lines), centre: c, focal: f)
            // Each line's angle off the direction from its middle to the meeting point.
            let kept = lines.filter { residual($0, point, centre: c, focal: f) <= agreement * 2 }
            if kept.count == lines.count { break }
            lines = kept
        }
        // Where the lines left meet (the last pass may have dropped some).
        if lines.count >= 3 { point = meeting(lines, weights: weights(lines), centre: c, focal: f) }
        // Enough of them, across the picture (bunched together, where they meet is a guess).
        let xs = lines.flatMap { [$0.a.x, $0.b.x] }
        guard lines.count >= 4, weights(lines).reduce(0, +) >= Double(h) / 3,
              xs.max()! - xs.min()! >= Double(w) / 3 else { return nil }
        // Up through the meeting point, from the centre: its lean is the roll.
        let lean = Segment(a: .zero, b: SIMD2(point.x, point.y)).lean
        // How far the point is (in focal lengths) gives the tip: tan(tip) = f / distance. Above the
        // centre (y up in `point`'s frame is −y in pixels) is tipped up.
        let distance = simd_length(SIMD2(point.x, point.y))
        var tip = atan2(abs(point.z), distance) * 180 / .pi
        if point.y * point.z > 0 { tip = -tip }
        guard abs(tip) <= 25 else { return nil }
        return (lean, tip, lines)
    }

    /// Where `lines` meet, in homogeneous coordinates about `centre`, in focal lengths (z: 0 when
    /// parallel): the point closest to all of them, by `weights`.
    static func meeting(_ lines: [Segment], weights: [Double], centre c: SIMD2<Double>, focal f: Double) -> SIMD3<Double> {
        var m = simd_double3x3(0)
        for (s, weight) in zip(lines, weights) {
            let l = homogeneous(s, centre: c, focal: f)
            m += weight * simd_double3x3(columns: (l * l.x, l * l.y, l * l.z))
        }
        return smallestEigenvector(m)
    }

    /// The line through `s` in homogeneous coordinates about `centre`, in focal lengths, its normal
    /// of unit length.
    static func homogeneous(_ s: Segment, centre c: SIMD2<Double>, focal f: Double) -> SIMD3<Double> {
        let a = SIMD3((s.a - c) / f, 1), b = SIMD3((s.b - c) / f, 1)
        let l = simd_cross(a, b)
        return l / simd_length(SIMD2(l.x, l.y))
    }

    /// Degrees between `s` and the line from its middle to `point`.
    static func residual(_ s: Segment, _ point: SIMD3<Double>, centre c: SIMD2<Double>, focal f: Double) -> Double {
        let mid = ((s.a + s.b) / 2 - c) / f
        let toward = SIMD2(point.x, point.y) - mid * point.z
        let along = simd_normalize(s.b - s.a)
        guard simd_length(toward) > 1e-12 else { return 0 }
        let cosine = abs(simd_dot(simd_normalize(toward), along))
        return acos(min(1, cosine)) * 180 / .pi
    }

    /// The unit eigenvector of the symmetric `m` with the smallest eigenvalue (Jacobi rotations).
    static func smallestEigenvector(_ m: simd_double3x3) -> SIMD3<Double> {
        var a = m, v = matrix_identity_double3x3
        for _ in 0..<50 {
            // The largest off-diagonal entry.
            var (p, q, largest) = (0, 1, abs(a[1][0]))
            if abs(a[2][0]) > largest { (p, q, largest) = (0, 2, abs(a[2][0])) }
            if abs(a[2][1]) > largest { (p, q, largest) = (1, 2, abs(a[2][1])) }
            guard largest > 1e-15 else { break }
            let theta = (a[q][q] - a[p][p]) / (2 * a[q][p])
            let t = (theta >= 0 ? 1 : -1) / (abs(theta) + sqrt(theta * theta + 1))
            let (cs, sn) = (1 / sqrt(t * t + 1), t / sqrt(t * t + 1))
            var r = matrix_identity_double3x3
            r[p][p] = cs; r[q][q] = cs; r[q][p] = sn; r[p][q] = -sn
            a = r.transpose * a * r
            v = v * r
        }
        let values = [a[0][0], a[1][1], a[2][2]]
        let i = values.indices.min { values[$0] < values[$1] }!
        return simd_normalize(v[i])
    }

    // MARK: Segments

    /// Gradients weaker than this (0…255 per pixel) aren't edges (LSD's: quantisation 2 at τ 22.5°).
    static let weakest: Float = 5.2
    /// Pixels join a region if their gradient is within this of its (radians: 22.5°).
    static let tolerance = 22.5 * Double.pi / 180

    /// The straight edges in `luma`: LSD's region growing, without its false-alarm test (a region
    /// is a segment if long, thin and dense).
    static func segments(luma: [Float], width w: Int, height h: Int) -> [Segment] {
        let l = blurred(luma, width: w, height: h)
        // LSD's 2 × 2 gradient, at each pixel's lower-right corner.
        let (gw, gh) = (w - 1, h - 1)
        var magnitude = [Float](repeating: 0, count: gw * gh)
        var angle = [Float](repeating: 0, count: gw * gh)
        for y in 0..<gh { for x in 0..<gw {
            let i = y * w + x
            let (p, r, d, dr) = (l[i], l[i + 1], l[i + w], l[i + w + 1])
            let gx = (r + dr - p - d) / 2, gy = (d + dr - p - r) / 2
            let g = (gx * gx + gy * gy).squareRoot()
            magnitude[y * gw + x] = g
            angle[y * gw + x] = atan2(gy, gx)
        } }
        // Strongest first (in 1024 bins, as LSD).
        let top = magnitude.max() ?? 0
        guard top > weakest else { return [] }
        var bins = [[Int32]](repeating: [], count: 1024)
        for i in magnitude.indices where magnitude[i] > weakest {
            bins[min(1023, Int(magnitude[i] / top * 1023))].append(Int32(i))
        }
        var used = [Bool](repeating: false, count: gw * gh)
        var out: [Segment] = []
        // The pixels grown from `seed` whose gradients are within `tolerance` of the region's.
        func grow(_ seed: Int, tolerance: Double) -> [Int] {
            used[seed] = true
            var region = [seed]
            var (sx, sy) = (Double(cos(angle[seed])), Double(sin(angle[seed])))
            var regionAngle = Double(angle[seed])
            var k = 0
            while k < region.count {
                let i = region[k]; k += 1
                let (x, y) = (i % gw, i / gw)
                for dy in -1...1 { for dx in -1...1 where dx != 0 || dy != 0 {
                    let (nx, ny) = (x + dx, y + dy)
                    guard nx >= 0, ny >= 0, nx < gw, ny < gh else { continue }
                    let n = ny * gw + nx
                    guard !used[n], magnitude[n] > weakest else { continue }
                    guard difference(Double(angle[n]), regionAngle) <= tolerance else { continue }
                    used[n] = true
                    region.append(n)
                    sx += Double(cos(angle[n])); sy += Double(sin(angle[n]))
                    regionAngle = atan2(sy, sx)
                } }
            }
            return region
        }
        func release(_ pixels: [Int]) { for i in pixels { used[i] = false } }
        for bin in bins.reversed() { for seed in bin {
            let s = Int(seed)
            guard !used[s] else { continue }
            var region = grow(s, tolerance: tolerance)
            guard region.count >= 12 else { continue }
            if let segment = fit(region, magnitude: magnitude, width: gw) { out.append(segment); continue }
            // Too wide: it ran into texture beside the edge (waves under a horizon). As LSD's
            // refinement: grow again as tight as the gradients near the seed agree, then shrink
            // about the seed until it's a segment. What's dropped can seed again.
            func distance(_ i: Int) -> Double { hypot(Double(i % gw - s % gw), Double(i / gw - s / gw)) }
            let near = region.filter { distance($0) <= 8 }
            let mean = atan2(near.reduce(0) { $0 + Double(sin(angle[$1])) }, near.reduce(0) { $0 + Double(cos(angle[$1])) })
            let spread = (near.reduce(0) { $0 + pow(difference(Double(angle[$1]), mean), 2) } / Double(near.count)).squareRoot()
            release(region)
            region = grow(s, tolerance: min(tolerance / 2, max(2 * spread, 2 * .pi / 180)))
            var segment = region.count >= 12 ? fit(region, magnitude: magnitude, width: gw) : nil
            // Nearest the seed first: shrinking keeps a prefix (`fit` doesn't mind the order).
            var byDistance = region.map { ($0, distance($0)) }.sorted { $0.1 < $1.1 }
            var radius = byDistance.last?.1 ?? 0
            while segment == nil, byDistance.count >= 12 {
                radius *= 0.75
                let kept = byDistance.firstIndex { $0.1 > radius } ?? byDistance.count
                release(byDistance[kept...].map(\.0))
                byDistance.removeSubrange(kept...)
                if byDistance.count >= 12 { segment = fit(byDistance.map(\.0), magnitude: magnitude, width: gw) }
            }
            if let segment { out.append(segment) }
        } }
        return out
    }

    /// Radians between two angles, 0…π.
    static func difference(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 2 * .pi)
        return d > .pi ? 2 * .pi - d : d
    }

    /// A region as a segment, by its principal axis (weighted by gradient), if it's thin (8 × as
    /// long as wide) and dense (most of its rectangle).
    static func fit(_ region: [Int], magnitude: [Float], width gw: Int) -> Segment? {
        var (sw, mx, my) = (0.0, 0.0, 0.0)
        for i in region {
            let g = Double(magnitude[i])
            sw += g; mx += g * Double(i % gw); my += g * Double(i / gw)
        }
        (mx, my) = (mx / sw, my / sw)
        var (xx, xy, yy) = (0.0, 0.0, 0.0)
        for i in region {
            let g = Double(magnitude[i]), dx = Double(i % gw) - mx, dy = Double(i / gw) - my
            xx += g * dx * dx; xy += g * dx * dy; yy += g * dy * dy
        }
        // The principal axis of [[xx, xy], [xy, yy]].
        let theta = 0.5 * atan2(2 * xy, xx - yy)
        let dir = SIMD2(cos(theta), sin(theta)), normal = SIMD2(-dir.y, dir.x)
        var (lo, hi, nlo, nhi) = (Double.infinity, -Double.infinity, Double.infinity, -Double.infinity)
        for i in region {
            let p = SIMD2(Double(i % gw) - mx, Double(i / gw) - my)
            let t = simd_dot(p, dir), n = simd_dot(p, normal)
            lo = min(lo, t); hi = max(hi, t); nlo = min(nlo, n); nhi = max(nhi, n)
        }
        let (length, width) = (hi - lo + 1, nhi - nlo + 1)
        guard length >= 8 * width, Double(region.count) >= 0.6 * length * width else { return nil }
        // Gradient (x, y) sits where pixels x and x + 1 (y and y + 1) meet: x + 1 with pixel x
        // spanning x…x + 1, as the segments are measured.
        let centre = SIMD2(mx + 1, my + 1)
        return Segment(a: centre + dir * lo, b: centre + dir * hi)
    }

    /// `luma` softened a little (σ 0.6 px, as LSD before its gradient).
    static func blurred(_ luma: [Float], width w: Int, height h: Int) -> [Float] {
        let k: [Float] = [0.1664, 0.6672, 0.1664]
        var tmp = luma, out = luma
        for y in 0..<h { for x in 1..<(w - 1) {
            let i = y * w + x
            tmp[i] = k[0] * luma[i - 1] + k[1] * luma[i] + k[2] * luma[i + 1]
        } }
        for y in 1..<(h - 1) { for x in 0..<w {
            let i = y * w + x
            out[i] = k[0] * tmp[i - w] + k[1] * tmp[i] + k[2] * tmp[i + w]
        } }
        return out
    }
}
