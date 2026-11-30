import Foundation

/// The editor's global tone curve: Highlights, Shadows, Whites and Blacks as one smooth,
/// monotonic curve, like a parametric curve in Lightroom.
///
/// Works on sRGB-encoded values with extended range: 1.0 is white, values above it are the
/// highlight headroom Core Image keeps with `extendedDynamicRangeAmount = 1` (about a stop at
/// 0 EV, more as exposure goes up).
/// With every slider at 0 the curve is the identity, so the default render is Apple's. Global
/// on purpose: it looks the same at preview and full size (no radius to scale).
public struct ToneCurve: Sendable {
    /// Top of the domain: linear 16 (four stops over white), sRGB-encoded.
    public static let maxValue = SRGB.encode(16)

    /// Control points (input, output), strictly increasing in input, non-decreasing in output.
    public let points: [(Double, Double)]
    /// Highlight roll-off applied after the points: from `knee` up, values ease into white,
    /// reaching it at `end` (where the points put the brightest value the decode holds).
    public private(set) var shoulder: (knee: Double, end: Double)? = nil
    /// The monotone cubic's tangent at each point, computed once.
    private let tangents: [Double]

    /// - Parameter exposure: the Exposure slider (stops). Above 0 it turns on a filmic
    ///   shoulder, so raising exposure keeps texture in the brightest areas instead of clipping
    ///   them: from a knee (lower as exposure rises, 78 % at +1.5 EV) the curve eases off and
    ///   meets white at the brightest value the decode can hold. No flat ledge below white.
    /// - Parameter peak: the brightest linear value in the decode (`EditAnalysis.peak`), where
    ///   the shoulder meets white, so areas clipped on the sensor end up white, not grey. Without
    ///   it, estimated (Apple keeps ~0.7 stop over white at 0 EV; exposure scales it).
    public init(highlights h: Double, shadows s: Double, whites w: Double, blacks b: Double, exposure: Double = 0,
                peak: Double? = nil) {
        let h = min(max(h, -1), 1), s = min(max(s, -1), 1), w = min(max(w, -1), 1), b = min(max(b, -1), 1)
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
        // Lowering highlights also brings white down a little, so recovered detail fits under it.
        let whiteIn = 1 - 0.15 * w
        let whiteOut = 1 + 0.10 * min(h, 0)
        p.append((whiteIn, whiteOut))
        // Headroom above white: untouched (clipped at output, or rolled off by the shoulder)
        // unless highlights come down, which folds it in under white.
        let top = Self.maxValue
        let topOut = h < 0 ? top + (1 - top) * -h : top
        p.append((top, max(topOut, whiteOut)))
        points = p
        tangents = Self.tangents(p)
        let k = Self.shoulderStrength(forExposure: exposure)
        if k > 0 {
            // The peak after Highlights and Whites have moved it, so it still lands on white.
            let end = pointValue(at: SRGB.encode(Self.estimatedPeak(peak, exposure: exposure)))
            if end > 1 { shoulder = (knee: 1 - 0.22 * k, end: end) }
        }
    }

    /// The shoulder: identity up to the knee, then extended Reinhard, which leaves the knee with
    /// slope 1 and lands exactly on white at `end`.
    private func rollOff(_ y: Double) -> Double {
        guard let shoulder else { return y }
        return Self.extendedReinhard(y, knee: shoulder.knee, end: shoulder.end)
    }

    /// Identity up to `knee`, then extended Reinhard: slope 1 at the knee, exactly white at `end`.
    /// (The tone curve's shoulder, and the looks' before their colour table.)
    static func extendedReinhard(_ v: Double, knee: Double, end: Double) -> Double {
        guard v > knee else { return v }
        guard v < end else { return 1 }
        let x = (v - knee) / (1 - knee), xw = (end - knee) / (1 - knee)
        return knee + (1 - knee) * x * (1 + x / (xw * xw)) / (1 + x)
    }

    /// The brightest linear value in the picture: measured (`peak`), else estimated from the
    /// exposure (the RAW's highlight headroom), capped.
    static func estimatedPeak(_ peak: Double?, exposure: Double) -> Double {
        min(peak ?? 1.6 * pow(2, exposure), 16)
    }

    /// The global curve. From version 2 most of Highlights and Shadows is applied locally
    /// (`local`), and only `globalShare` of it here.
    public init(_ s: EditSettings, peak: Double? = nil) {
        let k = s.usesLocalTone ? Self.globalShare : 1
        self.init(highlights: s.highlights * k, shadows: s.shadows * k, whites: s.whites, blacks: s.blacks,
                  exposure: s.exposure, peak: peak)
    }

    /// No shoulder at or below 0 EV (Apple's look), full strength from +1.5 EV.
    private static func shoulderStrength(forExposure ev: Double) -> Double {
        min(max(ev / 1.5, 0), 1)
    }

    public static let globalShare = 0.3

    /// The local part of Highlights and Shadows (version 2), as a gain in stops for a region
    /// whose brightness (after the global curve, sRGB-encoded) is `v`: Shadows lifts dark
    /// regions (full strength below 0.2, none above 0.6), Highlights lowers bright ones (full
    /// strength from 0.8, including the headroom above white, none below 0.35).
    public static func localStops(highlights h: Double, shadows s: Double, at v: Double) -> Double {
        let shadowWeight = 1 - smoothstep(v, 0.2, 0.6)
        let highlightWeight = smoothstep(v, 0.35, 0.8)
        return 1.4 * s * shadowWeight + 1.0 * h * highlightWeight
    }

    public var isIdentity: Bool { shoulder == nil && points.allSatisfy { abs($0.0 - $0.1) < 1e-9 } }

    /// Monotone cubic (Fritsch–Carlson) through the points: smooth, never overshoots, so the
    /// curve never inverts tones. Clamped flat outside the points.
    public func value(at x: Double) -> Double {
        rollOff(pointValue(at: x))
    }

    private func pointValue(at x: Double) -> Double {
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

    /// Fritsch–Carlson tangents: monotone, no overshoot.
    private static func tangents(_ points: [(Double, Double)]) -> [Double] {
        let n = points.count
        guard n > 1 else { return [] }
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
        EditRenderer.curveSamples(count: count) { value(at: $0) }
    }
}
