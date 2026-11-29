import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// What lens and film do to light besides colour: halation and vignetting. Sized as fractions of
/// the frame, like `FilmGrain`, so the preview and the saved photo match.
public enum FilmOptics {
    /// Halation (`EditSettings.halation`, 0…1): on film, bright light passes through the
    /// emulsion, reflects off the film base and comes back to expose the red layer around it,
    /// leaving a red-orange glow around highlights (lamps, sun on water, a bright window
    /// against a dark room).
    ///
    /// Brightness above about 72 % (sRGB-encoded luma) glows, more for highlight headroom; the
    /// glow spreads in a tight and a wide halo and is added in linear light, but only outside
    /// the bright areas themselves, where it would be lost in the highlight anyway (and would
    /// otherwise turn bright skies pink).
    public static func halation(_ image: CIImage, amount: Double) -> CIImage {
        guard amount > 0.001 else { return image }
        let e = image.extent
        guard !e.isInfinite, e.width >= 1, e.height >= 1 else { return image }
        let long = Double(max(e.width, e.height))
        let luma = image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
        // The curve works on sRGB-encoded values and decodes its output, so each sample is the
        // encoded glow source.
        let source = EditRenderer.applyCurve(EditRenderer.curveSamples { v in
            SRGB.encode(smooth(0.72, 1, v) * (1 + 0.5 * min(max(v - 1, 0), 1)))
        }, to: luma).applyingFilter("CIColorClamp", parameters: ["inputMaxComponents": CIVector(x: 2, y: 2, z: 2, w: 1)])
        let spread = source.clampedToExtent()
        let near = spread.applyingGaussianBlur(sigma: 0.0025 * long).cropped(to: e)
        let far = spread.applyingGaussianBlur(sigma: 0.009 * long).cropped(to: e)
        let glow = EditRenderer.channelMatrix(near, scale: SIMD3(repeating: 0.6))
            .applyingFilter("CIAdditionCompositing", parameters: [
                kCIInputBackgroundImageKey: EditRenderer.channelMatrix(far, scale: SIMD3(repeating: 0.4)),
            ]).cropped(to: e).settingAlphaOne(in: e)
        // 1 − source (clamped to 0…1): outside the bright areas.
        let outside = EditRenderer.channelMatrix(source.applyingFilter("CIColorClamp"),
                                                 scale: SIMD3(repeating: -1), bias: SIMD3(repeating: 1))
        let k = 0.5 * min(amount, 1)
        let halo = glow.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: outside])
            .cropped(to: e).settingAlphaOne(in: e)
        let tinted = EditRenderer.channelMatrix(halo, scale: SIMD3(1.0, 0.28, 0.06) * k)
        return tinted.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: image])
            .cropped(to: e).settingAlphaOne(in: e)
    }

    /// Vignette (`EditSettings.vignette`, −1…1): darker (negative) or lighter corners, an
    /// ellipse following the frame (applied after the crop, so it follows the crop), easing in
    /// from 40 % of the way out. At ±1 the corners change by about 1.5 stops (lighter: 0.8).
    public static func vignette(_ image: CIImage, amount: Double) -> CIImage {
        guard abs(amount) > 0.001 else { return image }
        let e = image.extent
        guard !e.isInfinite, e.width >= 1, e.height >= 1 else { return image }
        let a = min(max(amount, -1), 1)
        let edge = pow(2, a < 0 ? 1.5 * a : 0.8 * a)
        // A unit circle through the corners: radius √2 in half-width / half-height units.
        let r = 1000.0
        let g = CIFilter.radialGradient()
        g.center = .zero
        g.radius0 = Float(0.4 * r)
        g.radius1 = Float(r)
        g.color0 = CIColor(red: 1, green: 1, blue: 1)
        g.color1 = CIColor(red: 0, green: 0, blue: 0)
        guard let ramp = g.outputImage else { return image }
        let sx = Double(e.width) / 2 * 2.squareRoot() / r, sy = Double(e.height) / 2 * 2.squareRoot() / r
        let centre = ramp
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: e.midX, y: e.midY))
            .cropped(to: e)
        // Smoothstep, so the edge of the untouched middle doesn't show; then 1 in the middle,
        // `edge` at the corners.
        let eased = EditRenderer.applyCurve(EditRenderer.curveSamples(count: 256, domain: 1) { t in t * t * (3 - 2 * t) },
                                            to: centre, domain: 1, colorSpace: EditRenderer.linearSRGB)
        let gain = EditRenderer.channelMatrix(eased, scale: SIMD3(repeating: 1 - edge), bias: SIMD3(repeating: edge))
        return gain.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: image])
            .cropped(to: e).settingAlphaOne(in: e)
    }

    private static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }
}
