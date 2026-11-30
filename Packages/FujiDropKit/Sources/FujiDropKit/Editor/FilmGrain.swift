import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Film grain (`EditSettings.grain`, `grainSize`): noise in clumps (mostly shared by the three
/// channels, with a little colour of its own on colour photos, as film's three dye layers each
/// have grain), overlaid so it is strongest in the midtones and fades out in deep shadows and
/// bright highlights, as on film.
///
/// Grain is a property of the frame, not of the pixels: its size is a fixed fraction of the
/// picture's long edge, so the 1500 px preview, a zoomed-in detail render and the 16 MP save all
/// show the same grain. Where grains would be smaller than a pixel (the preview), they're drawn a
/// pixel wide and weaker, as many grains averaging inside each pixel would look. The noise comes
/// from `CIRandomGenerator`, which is the same everywhere, so a save is repeatable.
public enum FilmGrain {
    /// The long edge grain sizes are given for: a 16 MP X-T1 frame.
    static let referenceLongEdge = 4896.0

    /// Grain size in pixels of a `referenceLongEdge` frame, for Size 0…1.
    static func grainPixels(size: Double) -> Double {
        1.2 + 2.8 * min(max(size, 0), 1)
    }

    /// Relative change (standard deviation) in the midtones, for Amount and Size 0…1. Larger
    /// grain is also stronger, as on faster film.
    static func strength(amount: Double, size: Double) -> Double {
        min(max(amount, 0), 1) * (0.07 + 0.07 * min(max(size, 0), 1))
    }

    /// Standard deviation of `noise` (two octaves of interpolated, slightly blurred uniform
    /// noise), measured: what `strength` is scaled by.
    static let noiseDeviation = 0.098

    /// How much of each channel's grain is its own on a colour picture (a black-and-white one
    /// gets grey grain).
    static let colourShare = 0.3

    public static func apply(to image: CIImage, amount: Double, size: Double, monochrome: Bool) -> CIImage {
        apply(to: image, amount: amount, size: size, colour: monochrome ? 0 : colourShare)
    }

    /// - Parameter colour: 0…1, how much of each channel's grain is its own (0: grey grain).
    static func apply(to image: CIImage, amount: Double, size: Double, colour: Double = 0) -> CIImage {
        guard amount > 0.001 else { return image }
        let e = image.extent
        guard !e.isInfinite, e.width >= 1, e.height >= 1 else { return image }
        let grain = grainPixels(size: size) * Double(max(e.width, e.height)) / referenceLongEdge
        let texel = max(grain, 1)
        var s = strength(amount: amount, size: size)
        if grain < 1 { s *= grain }
        // Overlay on mid-grey changes nothing; n = ½ + d changes a value by 2·d·(its distance
        // from the nearer end), so midtones get ±2d relative and the ends almost none.
        let c = min(max(colour, 0), 1)
        // Mixing shared and own noise lowers its deviation: put it back.
        let k = s / (2 * noiseDeviation * (c * c + (1 - c) * (1 - c)).squareRoot())
        let n = EditRenderer.channelMatrix(noise(texel: texel, extent: e, colour: c),
                                           scale: SIMD3(repeating: k), bias: SIMD3(repeating: 0.5 - 0.5 * k))
            .applyingFilter("CIColorClamp")
        return n.applyingFilter("CIOverlayBlendMode", parameters: [kCIInputBackgroundImageKey: image])
            .cropped(to: e)
    }

    /// Grey noise over `extent`, mean ½: grains `texel` pixels across, plus a coarser octave so
    /// it clumps like film rather than looking like a pixel grid.
    static func noise(texel: Double, extent e: CGRect, colour: Double = 0) -> CIImage {
        let fine = octave(texel: texel, offset: .zero, extent: e, colour: colour)
        let coarse = octave(texel: texel * 2.2, offset: CGPoint(x: 517, y: 311), extent: e, colour: colour)
        let a = EditRenderer.channelMatrix(fine, scale: SIMD3(repeating: 0.7))
        let b = EditRenderer.channelMatrix(coarse, scale: SIMD3(repeating: 0.3))
        return a.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: b])
            .cropped(to: e).settingAlphaOne(in: e)
    }

    private static func octave(texel: Double, offset: CGPoint, extent e: CGRect, colour c: Double) -> CIImage {
        guard let random = CIFilter.randomGenerator().outputImage else { return CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)) }
        let padded = e.insetBy(dx: -4 * texel, dy: -4 * texel)
        // Uniform noise grains `texel` pixels across. The generator's alpha is random too: set
        // it to 1 as is, so later filters don't treat the colours as premultiplied by it.
        func layer(_ shift: CGPoint) -> CIImage {
            random
                .transformed(by: CGAffineTransform(translationX: shift.x, y: shift.y))
                .transformed(by: CGAffineTransform(scaleX: texel, y: texel))
                .cropped(to: padded)
                .settingAlphaOne(in: padded)
        }
        // Grain every channel shares (red of one patch of noise), plus each channel's own
        // (another patch's red, green and blue).
        let m = 1 - c
        let shared = layer(CGPoint(x: offset.x + 7919, y: offset.y + 4271)).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: m, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: m, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: m, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
        var grain = shared
        if c > 0.001 {
            let own = EditRenderer.channelMatrix(layer(offset), scale: SIMD3(repeating: c))
            grain = own.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: shared])
                .settingAlphaOne(in: padded)
        }
        // Softened so grains are round clumps, not squares.
        return grain
            .applyingGaussianBlur(sigma: 0.5 * texel)
            .cropped(to: e)
    }
}
