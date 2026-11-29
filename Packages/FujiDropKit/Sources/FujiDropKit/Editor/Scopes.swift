import CoreGraphics
import CoreImage
import Foundation

/// A vectorscope and a luma waveform of the edited image, laid out like the owner's desktop
/// tool (Scopes 2): Rec.709 Y′CbCr from sRGB-encoded pixels, log-scaled density.
///
/// - Vectorscope: Cb to the right, Cr up; the outer circle is full saturation (|CbCr| = 0.5),
///   `zoom` 2 shows half of that. Targets for 75 % R, Mg, B, Cy, G, Yl, and the skin-tone line.
/// - Waveform: image columns left to right, luma 0–100 % bottom to top.
public struct Scopes: Sendable {
    public static let vectorSize = 256
    public static let waveformHeight = 128
    /// The skin-tone ("I") line, degrees counter-clockwise from +Cb.
    public static let skinToneAngle = 123.0

    /// `vectorSize`², row 0 at the top (most +Cr).
    public private(set) var vector: [UInt32]
    public let waveformWidth: Int
    /// `waveformWidth × waveformHeight`, row 0 at the top (100 %).
    public private(set) var waveform: [UInt32]
    public let zoom: Double

    public init(vector: [UInt32], waveformWidth: Int, waveform: [UInt32], zoom: Double) {
        self.vector = vector
        self.waveformWidth = waveformWidth
        self.waveform = waveform
        self.zoom = zoom
    }

    /// Rec.709 luma and chroma of sRGB-encoded values (0…1).
    public static func ycbcr(_ r: Double, _ g: Double, _ b: Double) -> (y: Double, cb: Double, cr: Double) {
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return (y, (b - y) / 1.8556, (r - y) / 1.5748)
    }

    /// Where a colour lands on the vectorscope, as −1…1 in each axis (x right, y up) before zoom.
    public static func vectorPosition(_ r: Double, _ g: Double, _ b: Double) -> CGPoint {
        let c = ycbcr(r, g, b)
        return CGPoint(x: c.cb / 0.5, y: c.cr / 0.5)
    }

    /// The six 75 % targets, labelled as on a scope.
    public static let targets: [(label: String, position: CGPoint)] = [
        ("R", vectorPosition(0.75, 0, 0)), ("Mg", vectorPosition(0.75, 0, 0.75)),
        ("B", vectorPosition(0, 0, 0.75)), ("Cy", vectorPosition(0, 0.75, 0.75)),
        ("G", vectorPosition(0, 0.75, 0)), ("Yl", vectorPosition(0.75, 0.75, 0)),
    ]

    /// Bins RGBX8 sRGB pixels (row 0 at the top).
    public init(rgba px: [UInt8], width: Int, height: Int, zoom: Double = 1) {
        let n = Self.vectorSize, wh = Self.waveformHeight
        let ww = min(width, 256)
        var vector = [UInt32](repeating: 0, count: n * n)
        var waveform = [UInt32](repeating: 0, count: ww * wh)
        let half = Double(n) / 2
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let c = Self.ycbcr(Double(px[i]) / 255, Double(px[i + 1]) / 255, Double(px[i + 2]) / 255)
                let vx = Int(half + c.cb / 0.5 * zoom * half), vy = Int(half - c.cr / 0.5 * zoom * half)
                if vx >= 0, vx < n, vy >= 0, vy < n { vector[vy * n + vx] &+= 1 }
                let col = x * ww / width
                let row = wh - 1 - min(wh - 1, Int(c.y * Double(wh - 1) + 0.5))
                waveform[row * ww + col] &+= 1
            }
        }
        self.init(vector: vector, waveformWidth: ww, waveform: waveform, zoom: zoom)
    }

    /// Scopes of a finished edit, downsampled so the long side is at most `maxSide`.
    public static func measure(_ image: CIImage, maxSide: Int = 320, zoom: Double = 1,
                               context: CIContext = EditRenderer.context) -> Scopes? {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let s = min(1, Double(maxSide) / max(e.width, e.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let r = small.extent.integral
        let w = Int(r.width), h = Int(r.height)
        guard w > 0, h > 0 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &px, rowBytes: w * 4, bounds: r, format: .RGBA8,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return Scopes(rgba: px, width: w, height: h, zoom: zoom)
    }

    // MARK: Drawing

    /// The vectorscope trace: white, alpha from log density, transparent elsewhere.
    public func vectorImage() -> CGImage? {
        Self.densityImage(vector, width: Self.vectorSize, height: Self.vectorSize)
    }

    public func waveformImage() -> CGImage? {
        Self.densityImage(waveform, width: waveformWidth, height: Self.waveformHeight)
    }

    static func densityImage(_ counts: [UInt32], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        // Normalise to a high percentile rather than the peak, so one flat area (a white wall)
        // doesn't make everything else invisible.
        let nonzero = counts.filter { $0 > 0 }.sorted()
        let ref = nonzero.isEmpty ? 1 : Double(nonzero[min(nonzero.count - 1, nonzero.count * 98 / 100)])
        let scale = 1 / log(1 + max(ref, 1))
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<counts.count where counts[i] > 0 {
            // At least faintly visible for a single pixel; premultiplied white.
            let a = UInt8(min(255, 40 + 215 * min(1, log(1 + Double(counts[i])) * scale)))
            out[i * 4] = a
            out[i * 4 + 1] = a
            out[i * 4 + 2] = a
            out[i * 4 + 3] = a
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
