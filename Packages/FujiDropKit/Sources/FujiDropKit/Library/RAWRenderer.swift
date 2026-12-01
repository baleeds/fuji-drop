#if os(iOS)
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Renders a full-resolution JPEG from a RAF with Apple's RAW pipeline, so a RAW-only shot
/// can be saved to Photos as a RAW+JPEG pair (the JPEG is what sharing apps receive).
/// The default look, `classic`, is Apple's neutral render nudged warmer with softer contrast.
public enum RAWRenderer {
    public enum RenderError: LocalizedError {
        case cannotDecode(String)
        case cannotRender(String)
        case cannotWrite(String)

        public var errorDescription: String? {
            switch self {
            case .cannotDecode(let f): return "Core Image could not decode \(f)"
            case .cannotRender(let f): return "Could not render \(f)"
            case .cannotWrite(let f): return "Could not write JPEG \(f)"
            }
        }
    }

    /// Small adjustments on top of Apple's default RAW render, applied relative to the
    /// camera-derived defaults so each shot keeps its own white balance and tone curve.
    public struct Look: Sendable {
        /// Kelvin added to the as-shot white balance (positive = warmer).
        public var warmth: Float
        /// Multiplier on the default contrast (below 1 = softer).
        public var contrast: Float
        /// Multiplier on the default shadow boost (above 1 = lifted shadows).
        public var shadowLift: Float
        /// Saturation multiplier (1 = unchanged; 1.05 is about +5 on a ±100 slider).
        public var saturation: Float

        public init(warmth: Float, contrast: Float, shadowLift: Float, saturation: Float = 1) {
            self.warmth = warmth
            self.contrast = contrast
            self.shadowLift = shadowLift
            self.saturation = saturation
        }

        /// Apple's default look, untouched.
        public static let neutral = Look(warmth: 0, contrast: 1, shadowLift: 1)
        /// Neutral, but a little warmer with softer contrast, lifted shadows and a touch more saturation.
        public static let classic = Look(warmth: 250, contrast: 0.85, shadowLift: 1.2, saturation: 1.05)

        func apply(to filter: CIRAWFilter) {
            if warmth != 0 {
                filter.neutralTemperature += warmth
            }
            if filter.isContrastSupported, contrast != 1 {
                filter.contrastAmount *= contrast
            }
            if shadowLift != 1 {
                filter.boostShadowAmount = min(filter.boostShadowAmount * shadowLift, 2)
            }
        }

        /// Adjustments CIRAWFilter has no setting for, applied to its output.
        func finish(_ image: CIImage) -> CIImage {
            guard saturation != 1 else { return image }
            return image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: saturation])
        }
    }

    /// Shared context; creating one per image is expensive.
    nonisolated(unsafe) static let context = CIContext(options: [.cacheIntermediates: false])

    /// Writes `<basename>.JPG` next to `raw` (or into `directory`) and returns its URL.
    /// Uses Apple's RAW rendering adjusted by `look`, with the RAF's own EXIF (capture date, camera, lens).
    @discardableResult
    public static func renderJPEG(from raw: URL, into directory: URL? = nil, look: Look = .classic,
                                  quality: Double = 0.92) throws -> URL {
        let name = raw.lastPathComponent
        guard let filter = CIRAWFilter(imageURL: raw) else {
            throw RenderError.cannotDecode(name)
        }
        look.apply(to: filter)
        guard let decoded = filter.outputImage else {
            throw RenderError.cannotDecode(name)
        }
        let image = look.finish(decoded)
        // sRGB: what Instagram and most sharing targets expect.
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cg = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: sRGB) else {
            throw RenderError.cannotRender(name)
        }

        var props: [CFString: Any] = [:]
        if let src = CGImageSourceCreateWithURL(raw as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary,
                        kCGImagePropertyGPSDictionary, kCGImagePropertyExifAuxDictionary] {
                if let value = p[key] { props[key] = value }
            }
        }
        // CIRAWFilter output is already upright.
        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        props[kCGImageDestinationLossyCompressionQuality] = quality

        let out = (directory ?? raw.deletingLastPathComponent())
            .appendingPathComponent(raw.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("JPG")
        try? FileManager.default.removeItem(at: out)
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw RenderError.cannotWrite(out.lastPathComponent)
        }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw RenderError.cannotWrite(out.lastPathComponent) }
        return out
    }
}
#endif
