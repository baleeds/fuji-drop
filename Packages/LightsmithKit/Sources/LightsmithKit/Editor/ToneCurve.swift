import Foundation

/// The editor's sRGB-encoded working range and the highlight shoulder an imported table's
/// input eases through. (Before the film engine this was the global tone curve; the stocks
/// do the tone mapping now.)
public enum ToneCurve {
    /// Top of the encoded domain: linear 16 (four stops over white), sRGB-encoded.
    public static let maxValue = SRGB.encode(16)

    /// Identity up to `knee`, then extended Reinhard: slope 1 at the knee, exactly white at `end`.
    static func extendedReinhard(_ v: Double, knee: Double, end: Double) -> Double {
        guard v > knee else { return v }
        guard v < end else { return 1 }
        let x = (v - knee) / (1 - knee), xw = (end - knee) / (1 - knee)
        return knee + (1 - knee) * x * (1 + x / (xw * xw)) / (1 + x)
    }
}
