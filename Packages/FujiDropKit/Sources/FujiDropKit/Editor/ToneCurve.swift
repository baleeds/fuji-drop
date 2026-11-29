import Foundation

/// The editor's global tone curve: Highlights, Shadows, Whites and Blacks as one smooth,
/// monotonic curve, like a parametric curve in Lightroom.
///
/// Works on sRGB-encoded values with extended range: 1.0 is white, values above it are the
/// highlight headroom Core Image keeps with `extendedDynamicRangeAmount = 1` (about a stop).
/// With every slider at 0 the curve is the identity, so the default render is Apple's. Global
/// on purpose: it looks the same at preview and full size (no radius to scale).
public struct ToneCurve: Equatable, Sendable {
    /// Top of the domain: linear 4.0 (two stops over white), sRGB-encoded.
    public static let maxValue = 1.055 * pow(4.0, 1 / 2.4) - 0.055

    /// Control points (input, output), strictly increasing in input, non-decreasing in output.
    public let points: [(Double, Double)]

    public static func == (a: ToneCurve, b: ToneCurve) -> Bool {
        a.points.count == b.points.count && zip(a.points, b.points).allSatisfy { $0 == $1 }
    }

    /// - Parameter shoulder: 0…1, how far the headroom above white is folded in under white
    ///   (a filmic shoulder). The Exposure slider sets it (`shoulder(forExposure:)`), so raising
    ///   exposure keeps texture in the brightest areas instead of clipping them.
    public init(highlights h: Double, shadows s: Double, whites w: Double, blacks b: Double, shoulder: Double = 0) {
        let h = min(max(h, -1), 1), s = min(max(s, -1), 1), w = min(max(w, -1), 1), b = min(max(b, -1), 1)
        let k = min(max(shoulder, 0), 1)
        var p: [(Double, Double)] = []
        // Blacks: lift the floor, or crush the darkest values to black.
        if b < 0 {
            p += [(0, 0), (0.12 * -b, 0)]
        } else {
            p.append((0, 0.10 * b))
        }
        p.append((0.25, 0.25 + 0.10 * s))
        p.append((0.5, 0.5))
        p.append((0.75, 0.75 + 0.12 * h))
        // Whites: which input lands on white. Positive clips sooner; negative pulls headroom in.
        // Lowering highlights (or the shoulder) also brings white down a little, so the
        // recovered detail fits under it.
        let whiteIn = 1 - 0.15 * w
        let whiteOut = 1 + 0.10 * min(h, 0) - 0.05 * k
        p.append((whiteIn, whiteOut))
        // Headroom above white: untouched (clipped at output) unless highlights come down or the
        // shoulder is on, which fold it in under white.
        let top = Self.maxValue
        let fold = max(k, -min(h, 0))
        let topOut = top + (1 - top) * fold
        p.append((top, max(topOut, whiteOut)))
        points = p
    }

    /// The global curve. From version 2 most of Highlights and Shadows is applied locally
    /// (`local`), and only `globalShare` of it here.
    public init(_ s: EditSettings) {
        let k = s.usesLocalTone ? Self.globalShare : 1
        self.init(highlights: s.highlights * k, shadows: s.shadows * k, whites: s.whites, blacks: s.blacks,
                  shoulder: Self.shoulder(forExposure: s.exposure))
    }

    /// No shoulder at or below 0 EV (Apple's look), fully folded by +1.5 EV.
    public static func shoulder(forExposure ev: Double) -> Double {
        min(max(ev / 1.5, 0), 1)
    }

    public static let globalShare = 0.3

    /// The local part of Highlights and Shadows (version 2), as a gain in stops for a region
    /// whose brightness (after the global curve, sRGB-encoded) is `v`: Shadows lifts dark
    /// regions (full strength below 0.2, none above 0.6), Highlights lowers bright ones (full
    /// strength from 0.8, including the headroom above white, none below 0.35).
    public static func localStops(highlights h: Double, shadows s: Double, at v: Double) -> Double {
        func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
            let t = min(max((x - a) / (b - a), 0), 1)
            return t * t * (3 - 2 * t)
        }
        let shadowWeight = 1 - smooth(0.2, 0.6, v)
        let highlightWeight = smooth(0.35, 0.8, v)
        return 1.4 * s * shadowWeight + 1.0 * h * highlightWeight
    }

    public var isIdentity: Bool { points.allSatisfy { abs($0.0 - $0.1) < 1e-9 } }

    /// Monotone cubic (Fritsch–Carlson) through the points: smooth, never overshoots, so the
    /// curve never inverts tones. Clamped flat outside the points.
    public func value(at x: Double) -> Double {
        let n = points.count
        guard n > 1 else { return points.first?.1 ?? x }
        if x <= points[0].0 { return points[0].1 }
        if x >= points[n - 1].0 { return points[n - 1].1 }
        let t = tangents
        var k = 0
        while k < n - 2, x > points[k + 1].0 { k += 1 }
        let (x0, y0) = points[k], (x1, y1) = points[k + 1]
        let hgt = x1 - x0, u = (x - x0) / hgt
        let h00 = 2 * u * u * u - 3 * u * u + 1, h10 = u * u * u - 2 * u * u + u
        let h01 = -2 * u * u * u + 3 * u * u, h11 = u * u * u - u * u
        return h00 * y0 + h10 * hgt * t[k] + h01 * y1 + h11 * hgt * t[k + 1]
    }

    private var tangents: [Double] {
        let n = points.count
        var d = [Double](repeating: 0, count: n - 1)
        for k in 0..<(n - 1) { d[k] = (points[k + 1].1 - points[k].1) / (points[k + 1].0 - points[k].0) }
        var m = [Double](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        for k in 1..<(n - 1) { m[k] = d[k - 1] * d[k] <= 0 ? 0 : (d[k - 1] + d[k]) / 2 }
        for k in 0..<(n - 1) where d[k] == 0 {
            m[k] = 0
            m[k + 1] = 0
        }
        for k in 0..<(n - 1) where d[k] != 0 {
            let a = m[k] / d[k], b = m[k + 1] / d[k]
            let r = a * a + b * b
            if r > 9 {
                let tau = 3 / r.squareRoot()
                m[k] = tau * a * d[k]
                m[k + 1] = tau * b * d[k]
            }
        }
        return m
    }

    /// `count` samples over 0…`maxValue`, as RGB float triplets for `CIColorCurves`.
    public func samples(count: Int = 1024) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(count * 3)
        for i in 0..<count {
            let v = Float(value(at: Double(i) / Double(count - 1) * Self.maxValue))
            out += [v, v, v]
        }
        return out
    }
}
