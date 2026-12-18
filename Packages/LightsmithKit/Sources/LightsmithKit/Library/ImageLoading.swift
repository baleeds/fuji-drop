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

    /// The camera's own JPEG embedded in a RAF or NEF, downscaled and upright (`thumbnail(at:)`
    /// on a RAW renders the RAW instead). A NEF's is its 1620 px preview (`TIFFRAWHeader`).
    public static func embeddedJPEG(inRAW url: URL, maxPixelSize: Int) -> CGImage? {
        guard let data = try? RAWContainers.embeddedJPEG(in: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(source, maxPixelSize: maxPixelSize)
    }

    /// Decodes a downscaled, correctly oriented image without decoding the full-size bitmap.
    public static func thumbnail(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(source, maxPixelSize: maxPixelSize)
    }

    /// An image already in memory, scaled down to `maxPixelSize` on its long side (as is when
    /// it's no bigger), drawn into `space`.
    public static func thumbnail(of image: CGImage, maxPixelSize: Int,
                                 space: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!) -> CGImage? {
        let scale = Double(maxPixelSize) / Double(max(image.width, image.height))
        guard scale < 1 else { return image }
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space,  // any source space draws into it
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
