import Foundation

/// A refined stock's film tone (docs/STOCK-REFINERY-PLAN.md, milestone 6, "Film tone"): how the
/// stock draws its tones, as sliders rather than curve points.
///
/// Split by job (owner, Dec 16, 2026):
/// - **Contrast** about a **pivot** acts before the base stock's table, on its log codes, as the
///   photo's Contrast does (`FilmStock.render`): stops from the pivot × (1 + 0.6·c). The stock's
///   own roll-off still shapes the ends.
/// - **Toe**, **Shoulder**, **Fade** and **White point** act on the finished picture's luma,
///   keeping hue and saturation, folded into the tone curves' Luma pass (`ToneCurves.apply`)
///   ahead of the Luma curve, so they cost no pass of their own.
public struct FilmTone: Codable, Equatable, Sendable {
    /// −1…1: the stock's curve steeper (+) or flatter about `pivot`.
    public var contrast: Double = 0
    /// −2…2 stops from mid-grey: the tone Contrast turns about.
    public var pivot: Double = 0
    /// −1…1: a longer, softer roll-off into black (+), or shadows held open (−).
    public var toe: Double = 0
    /// −1…1: a longer, softer roll-off into white (+), or brighter upper tones (−).
    public var shoulder: Double = 0
    /// 0…1: black lifted, as faded film or a matte print.
    public var fade: Double = 0
    /// 0…1: white brought down, as a print's paper white.
    public var whitePoint: Double = 0

    public init(contrast: Double = 0, pivot: Double = 0, toe: Double = 0, shoulder: Double = 0, fade: Double = 0,
                whitePoint: Double = 0) {
        (self.contrast, self.pivot, self.toe, self.shoulder, self.fade, self.whitePoint) = (contrast, pivot, toe, shoulder, fade, whitePoint)
    }

    private enum CodingKeys: String, CodingKey { case contrast, pivot, toe, shoulder, fade, whitePoint }

    /// A value missing or unreadable is 0, never stopping the version opening.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read(_ key: CodingKeys) -> Double { (try? c.decodeIfPresent(Double.self, forKey: key)) ?? 0 }
        self.init(contrast: read(.contrast), pivot: read(.pivot), toe: read(.toe), shoulder: read(.shoulder),
                  fade: read(.fade), whitePoint: read(.whitePoint))
    }

    public static let pivotRange = -2.0...2.0
    /// The most black is lifted (Fade 1) and white brought down (White point 1), sRGB-encoded.
    static let fadeReach = 0.15, whiteReach = 0.15
    /// The most Toe or Shoulder moves a tone, sRGB-encoded (at 0.2 or 0.8); small enough that
    /// the curve never turns back on itself.
    static let rollReach = 0.08

    /// Every slider at 0, the pivot too (kept while Contrast is 0, for when it's raised again).
    public var isIdentity: Bool { !usesContrast && !usesLuma && abs(pivot) <= 0.001 }
    /// Contrast changes the codes (a pivot alone does nothing).
    var usesContrast: Bool { abs(contrast) > 0.001 }
    /// Toe, Shoulder, Fade or White point.
    var usesLuma: Bool { abs(toe) > 0.001 || abs(shoulder) > 0.001 || fade > 0.001 || whitePoint > 0.001 }

    /// Any value out of range or not a number brought in: an edited file can't break the render.
    var clamped: FilmTone {
        func c(_ v: Double, _ r: ClosedRange<Double>) -> Double { v.isFinite ? v.clamped(to: r) : 0 }
        return FilmTone(contrast: c(contrast, -1...1), pivot: c(pivot, Self.pivotRange), toe: c(toe, -1...1),
                        shoulder: c(shoulder, -1...1), fade: c(fade, 0...1), whitePoint: c(whitePoint, 0...1))
    }

    /// Every slider (the pivot aside) times `k`, 0…1: the tone at the photo's Intensity.
    public func faded(_ k: Double) -> FilmTone {
        let k = k.clamped(to: 0...1)
        return FilmTone(contrast: contrast * k, pivot: pivot, toe: toe * k, shoulder: shoulder * k, fade: fade * k,
                        whitePoint: whitePoint * k)
    }

    /// The log-code factor and pivot code for `FilmStock`'s affine step (1 and mid-grey's code
    /// when Contrast does nothing). `span`: the input's stops, `mid`: mid-grey's code. Values are
    /// as stored: `StockVersion` brings them into range.
    func codeStep(span: Double, mid: Double) -> (scale: Double, pivot: Double) {
        guard usesContrast else { return (1, mid) }
        return (1 + FilmTuning.contrastStrength * contrast, mid + pivot / span)
    }

    /// Bumps' height at their peaks (0.2 and 0.8), to make them 1 there.
    private static let bumpPeak = 0.2 * pow(0.8, 4)

    /// Toe, Shoulder, Fade and White point on one sRGB-encoded luma: the finished picture's.
    public func luma(_ y: Double) -> Double {
        let x = y.clamped(to: 0...1)
        // Bumps peaking at 0.2 (toe) and 0.8 (shoulder), 1 there, 0 at black and white.
        let toeBump = x * pow(1 - x, 4) / Self.bumpPeak, shoulderBump = pow(x, 4) * (1 - x) / Self.bumpPeak
        var v = x - Self.rollReach * (toe * toeBump + shoulder * shoulderBump)
        let black = Self.fadeReach * fade, white = 1 - Self.whiteReach * whitePoint
        v = black + (white - black) * v
        // Above white (headroom) the same shift as at white.
        return v + (y - x)
    }
}
