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

    /// Width over height of an image file, from its header (no decode), with its EXIF orientation
    /// applied. Nil when the file isn't there or has no size.
    public static func aspect(at url: URL) -> Double? {
        let p = properties(at: url)
        guard var w = (p[kCGImagePropertyPixelWidth as String] as? NSNumber)?.doubleValue,
              var h = (p[kCGImagePropertyPixelHeight as String] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
        if let o = (p[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue, o >= 5 { swap(&w, &h) }
        return w / h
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
