import CoreGraphics

/// A picture read small into linear sRGB floats, for the colour editor's droppers and the colours
/// scattered on its wheels (both apps): a pixel's colour, and a 3 × 3 mean at a point.
public struct LinearPixels: Sendable {
    public let width: Int
    public let height: Int
    /// RGBA, top row first.
    private let floats: [Float]

    /// `image` drawn at most `longEdge` px on its long side.
    public init?(_ image: CGImage, longEdge: Int) {
        let k = min(1, Double(longEdge) / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * k)), h = max(1, Int(Double(image.height) * k))
        var floats = [Float](repeating: 0, count: w * h * 4)
        let drawn: Bool = floats.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
                                      space: EditRenderer.linearSRGB,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        (width, height, self.floats) = (w, h, floats)
    }

    /// The pixel at column `x`, row `y` (from the top).
    public subscript(x: Int, y: Int) -> SIMD3<Double> {
        let i = (y * width + x) * 4
        return SIMD3(Double(floats[i]), Double(floats[i + 1]), Double(floats[i + 2]))
    }

    /// The colour at `point` (normalized, top-left origin): a 3 × 3 mean; nil outside.
    public func color(at point: CGPoint) -> SIMD3<Double>? {
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        let cx = min(width - 1, Int(point.x * CGFloat(width))), cy = min(height - 1, Int(point.y * CGFloat(height)))
        var sum = SIMD3<Double>.zero, n = 0.0
        for y in max(0, cy - 1)...min(height - 1, cy + 1) {
            for x in max(0, cx - 1)...min(width - 1, cx + 1) {
                sum += self[x, y]
                n += 1
            }
        }
        return sum / n
    }
}
