import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Renders a full-resolution JPEG from a RAF as the editor opens it (the Standard stock at the
/// deterministic starting exposure, `EditSettings.unedited`), so a RAW-only shot can be saved to
/// Photos as a RAW+JPEG pair (the JPEG is what sharing apps receive) that matches the editor.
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

    /// Shared context; creating one per image is expensive.
    nonisolated(unsafe) static let context = CIContext(options: [.cacheIntermediates: false])

    /// Decodes a RAF at full resolution (upright, sRGB) and renders it as a new edit opens: the
    /// Standard stock at Standard's exposure constant plus the frame's DR stops (Fuji
    /// underexposes the RAW for DR200/DR400), with the editor's starting noise reduction.
    /// About 1.5 s and ~64 MB per X-T1 frame: call it off the main thread. `longEdge` renders
    /// smaller instead of at full resolution.
    public static func renderImage(from raw: URL, longEdge: Double? = nil) throws -> CGImage {
        let name = raw.lastPathComponent
        let source: EditRenderer.Source
        do { source = try EditRenderer.Source(url: raw) } catch { throw RenderError.cannotDecode(name) }
        let scale = longEdge.map { min(1, source.scale(forLongEdge: $0)) } ?? 1
        guard let image = try? EditRenderer.render(source, settings: .unedited(source), scale: scale) else {
            throw RenderError.cannotDecode(name)
        }
        // sRGB: what Instagram and most sharing targets expect.
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cg = EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: sRGB) else {
            throw RenderError.cannotRender(name)
        }
        return cg
    }

    /// Sets `filter.exposure` so a small render's overall brightness matches `reference`, and
    /// returns it. Several passes, since the tone curve makes each estimate approximate; the
    /// result is clamped to `range` against a wild estimate (e.g. a reference that isn't this
    /// frame). A few milliseconds; leaves the filter at full size for the real render.
    /// `draft` speeds up RAF demosaicing; leave it off for our own DNGs.
    @discardableResult
    static func matchExposure(_ filter: CIRAWFilter, to reference: CGImage, passes: Int = 2,
                              range: ClosedRange<Float> = -2...4, draft: Bool = true) -> Float {
        guard let target = GrayImage(reference, maxSide: 256) else { return filter.exposure }
        let fullScale = filter.scaleFactor
        filter.isDraftModeEnabled = draft
        filter.scaleFactor = Float(256 / max(filter.nativeSize.width, filter.nativeSize.height, 1))
        defer {
            filter.isDraftModeEnabled = false
            filter.scaleFactor = fullScale
        }
        var ev: Float = 0
        for _ in 0..<passes {
            filter.exposure = ev
            guard let small = filter.outputImage,
                  let cg = context.createCGImage(small, from: small.extent),
                  let probe = GrayImage(cg, maxSide: 256) else { break }
            ev += Brightness.stops(toMatch: target, from: probe)
        }
        filter.exposure = min(max(ev, range.lowerBound), range.upperBound)
        return filter.exposure
    }

    /// Writes `<basename>.JPG` next to `raw` (or into `directory`) and returns its URL.
    /// Rendered as `renderImage`, with the RAF's own EXIF (capture date, camera, lens). Pass
    /// `image` when the RAF is already rendered at full size (by compare, also `renderImage`) to
    /// skip decoding it again. Metadata comes from `metadataFrom`, `raw` by default.
    @discardableResult
    public static func renderJPEG(from raw: URL, image: CGImage? = nil, metadataFrom: URL? = nil,
                                  into directory: URL? = nil, quality: Double = 0.92) throws -> URL {
        let cg = try image ?? renderImage(from: raw)
        let out = (directory ?? raw.deletingLastPathComponent())
            .appendingPathComponent(raw.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("JPG")
        try writeJPEG(cg, metadataFrom: metadataFrom ?? raw, to: out, quality: quality)
        return out
    }

    /// `source`'s EXIF, TIFF, GPS and ExifAux metadata (capture date, camera, lens) for an
    /// upright rendering of it: orientation reset to 1. `keepLocation` false leaves out GPS.
    public static func outputProperties(from source: URL, keepLocation: Bool = true) -> [CFString: Any] {
        var props: [CFString: Any] = [:]
        if let src = CGImageSourceCreateWithURL(source as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            var keys = [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyExifAuxDictionary]
            if keepLocation { keys.append(kCGImagePropertyGPSDictionary) }
            for key in keys {
                if let value = p[key] { props[key] = value }
            }
        }
        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        return props
    }

    /// Writes an upright image as a JPEG with `source`'s EXIF, TIFF and GPS metadata (capture
    /// date, camera, lens), orientation reset to 1.
    public static func writeJPEG(_ cg: CGImage, metadataFrom source: URL, to out: URL, quality: Double = 0.92) throws {
        try writeJPEG(cg, properties: outputProperties(from: source), to: out, quality: quality)
    }

    /// Writes an upright image as a JPEG with the given metadata.
    static func writeJPEG(_ cg: CGImage, properties: [CFString: Any], to out: URL, quality: Double) throws {
        var props = properties
        props[kCGImageDestinationLossyCompressionQuality] = quality
        try? FileManager.default.removeItem(at: out)
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw RenderError.cannotWrite(out.lastPathComponent)
        }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw RenderError.cannotWrite(out.lastPathComponent) }
    }
}
