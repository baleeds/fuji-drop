import CoreGraphics
import Foundation
import ImageIO

public enum ImageLoading {
    /// An image file's ImageIO properties (EXIF, TIFF, size) without decoding it.
    public static func properties(at url: URL) -> [String: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return [:] }
        return p
    }

    /// The camera's own JPEG embedded in a RAF, downscaled and upright (`thumbnail(at:)` on a
    /// RAF renders the RAW instead).
    public static func embeddedJPEG(inRAF url: URL, maxPixelSize: Int) -> CGImage? {
        guard let data = RAFHeader.embeddedJPEG(in: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(source, maxPixelSize: maxPixelSize)
    }

    /// Decodes a downscaled, correctly oriented image without decoding the full-size bitmap.
    public static func thumbnail(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(source, maxPixelSize: maxPixelSize)
    }

    /// An image already in memory, scaled down to `maxPixelSize` on its long side (as is when
    /// it's no bigger).
    public static func thumbnail(of image: CGImage, maxPixelSize: Int) -> CGImage? {
        let scale = Double(maxPixelSize) / Double(max(image.width, image.height))
        guard scale < 1 else { return image }
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.displayP3)!,  // any source space draws into it
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    private static func thumbnail(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
