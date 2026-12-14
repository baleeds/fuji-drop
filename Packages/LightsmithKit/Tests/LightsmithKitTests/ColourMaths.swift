import LightsmithKit
import Foundation

/// Colour differences for render gates, as Python's colour-science computes them: display sRGB
/// (encoded, clamped to 0…1), D65, CIE 1976 L*a*b*, CIEDE2000.
enum ColourMaths {
    static func linear(_ srgb: SIMD3<Float>) -> SIMD3<Double> {
        func d(_ v: Float) -> Double { SRGB.decode(Double(min(max(v, 0), 1))) }
        return SIMD3(d(srgb.x), d(srgb.y), d(srgb.z))
    }

    /// Luminance (Y, white 1) of a display sRGB colour.
    static func luminance(_ srgb: SIMD3<Float>) -> Double {
        let c = linear(srgb)
        return SRGB.luma(c.x, c.y, c.z)
    }

    static func lab(_ srgb: SIMD3<Float>) -> SIMD3<Double> {
        let c = linear(srgb)
        let x = 0.4124 * c.x + 0.3576 * c.y + 0.1805 * c.z
        let y = SRGB.luma(c.x, c.y, c.z)
        let z = 0.0193 * c.x + 0.1192 * c.y + 0.9505 * c.z
        // D65 white (CIE 1931 2°, xy 0.3127, 0.3290).
        let white = SIMD3(0.3127 / 0.3290, 1.0, (1 - 0.3127 - 0.3290) / 0.3290)
        func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
        let fx = f(x / white.x), fy = f(y / white.y), fz = f(z / white.z)
        return SIMD3(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    static func deltaE2000(_ p: SIMD3<Float>, _ q: SIMD3<Float>) -> Double {
        let a = lab(p), b = lab(q)
        let rad = Double.pi / 180
        let c1 = hypot(a.y, a.z), c2 = hypot(b.y, b.z)
        let cBar = (c1 + c2) / 2
        let g = 0.5 * (1 - sqrt(pow(cBar, 7) / (pow(cBar, 7) + pow(25, 7))))
        let a1 = a.y * (1 + g), a2 = b.y * (1 + g)
        let cp1 = hypot(a1, a.z), cp2 = hypot(a2, b.z)
        func hue(_ x: Double, _ y: Double) -> Double {
            guard x != 0 || y != 0 else { return 0 }
            let h = atan2(y, x) / rad
            return h < 0 ? h + 360 : h
        }
        let h1 = hue(a1, a.z), h2 = hue(a2, b.z)
        let dL = b.x - a.x, dC = cp2 - cp1
        var dh = 0.0
        if cp1 * cp2 != 0 {
            dh = h2 - h1
            if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
        }
        let dH = 2 * sqrt(cp1 * cp2) * sin(dh / 2 * rad)
        let lBar = (a.x + b.x) / 2, cpBar = (cp1 + cp2) / 2
        var hBar = h1 + h2
        if cp1 * cp2 != 0 {
            if abs(h1 - h2) <= 180 { hBar /= 2 } else { hBar = h1 + h2 < 360 ? (hBar + 360) / 2 : (hBar - 360) / 2 }
        }
        let t = 1 - 0.17 * cos((hBar - 30) * rad) + 0.24 * cos(2 * hBar * rad)
            + 0.32 * cos((3 * hBar + 6) * rad) - 0.20 * cos((4 * hBar - 63) * rad)
        let dTheta = 30 * exp(-pow((hBar - 275) / 25, 2))
        let rc = 2 * sqrt(pow(cpBar, 7) / (pow(cpBar, 7) + pow(25, 7)))
        let sl = 1 + 0.015 * pow(lBar - 50, 2) / sqrt(20 + pow(lBar - 50, 2))
        let sc = 1 + 0.045 * cpBar, sh = 1 + 0.015 * cpBar * t
        let rt = -sin(2 * dTheta * rad) * rc
        return sqrt(pow(dL / sl, 2) + pow(dC / sc, 2) + pow(dH / sh, 2) + rt * (dC / sc) * (dH / sh))
    }
}
