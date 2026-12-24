import CoreGraphics
import CoreImage
import Foundation

/// A vectorscope and a luma waveform of the edited image, laid out like the owner's desktop
/// tool (Scopes 2): Rec.709 Y′CbCr from sRGB-encoded pixels, log-scaled density.
///
/// - Vectorscope: Cb to the right, Cr up; the outer circle is full saturation (|CbCr| = 0.5),
///   `zoom` 2 shows half of that. Targets for 75 % R, Mg, B, Cy, G, Yl, and the skin-tone line.
/// - Waveform: image columns left to right, luma 0–100 % bottom to top.
/// - Histogram: 256 bins of each sRGB-encoded channel and of Rec.709 luma.
public struct Scopes: Sendable {
    /// Pixel counts per level (0…255) for red, green, blue and luma.
    public struct Histogram: Sendable, Equatable {
        public static let bins = 256
        public var red: [UInt32]
        public var green: [UInt32]
        public var blue: [UInt32]
        public var luma: [UInt32]

        public init(red: [UInt32], green: [UInt32], blue: [UInt32], luma: [UInt32]) {
            (self.red, self.green, self.blue, self.luma) = (red, green, blue, luma)
        }

        public static var empty: Histogram {
            let zero = [UInt32](repeating: 0, count: bins)
            return Histogram(red: zero, green: zero, blue: zero, luma: zero)
        }

        /// A channel as `points + 1` evenly spaced points, each the mean of the seven levels round
        /// it, the ends (every clipped pixel) left out: the graph's smooth hills.
        public static func smoothed(_ bins: [UInt32], points: Int) -> [Double] {
            let n = bins.count
            return (0...points).map { i in
                let centre = Int((Double(i) / Double(points) * Double(n - 1)).rounded())
                let lo = max(1, centre - 3), hi = min(n - 2, centre + 3)
                return Double(bins[lo...hi].reduce(0) { $0 + UInt64($1) }) / Double(hi - lo + 1)
            }
        }

        /// The height to scale `smoothed` curves to: per curve, its fifth-tallest point, the most
        /// of those. A hill's top spans several points; a spike up to about 7 levels wide (crushed
        /// blacks just off the end, a flat wall) touches four at most, and runs off the top
        /// instead of flattening the rest.
        public static func peak(_ curves: [[Double]]) -> Double {
            curves.map { $0.sorted(by: >).dropFirst(4).first ?? 0 }.max() ?? 0
        }
    }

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
    public private(set) var histogram: Histogram

    public init(vector: [UInt32], waveformWidth: Int, waveform: [UInt32], zoom: Double, histogram: Histogram = .empty) {
        self.vector = vector
        self.waveformWidth = waveformWidth
        self.waveform = waveform
        self.zoom = zoom
        self.histogram = histogram
    }

    /// Rec.709 luma and chroma of sRGB-encoded values (0…1).
    public static func ycbcr(_ r: Double, _ g: Double, _ b: Double) -> (y: Double, cb: Double, cr: Double) {
        let y = SRGB.luma(r, g, b)
        return (y, (b - y) / 1.8556, (r - y) / 1.5748)
    }

    /// Where a colour lands on the vectorscope, as −1…1 in each axis (x right, y up) before zoom.
    public static func vectorPosition(_ r: Double, _ g: Double, _ b: Double) -> CGPoint {
        let c = ycbcr(r, g, b)
        return CGPoint(x: c.cb / 0.5, y: c.cr / 0.5)
    }

    /// The sRGB-encoded colour (0…1) of the pixel of `image` at `point` (normalized, top-left
    /// origin), as the scopes read it; nil outside the image.
    public static func pixel(of image: CGImage, at point: CGPoint) -> (r: Double, g: Double, b: Double)? {
        guard point.x >= 0, point.x <= 1, point.y >= 0, point.y <= 1, image.width > 0, image.height > 0 else { return nil }
        let x = min(image.width - 1, Int(point.x * CGFloat(image.width)))
        let y = min(image.height - 1, Int(point.y * CGFloat(image.height)))
        guard let one = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        let drawn: Bool = px.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: SRGB.space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return nil }
        return (Double(px[0]) / 255, Double(px[1]) / 255, Double(px[2]) / 255)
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
        // Counted into plain local arrays (not through `Histogram`'s properties) on this hot loop.
        var red = [UInt32](repeating: 0, count: Histogram.bins), green = red, blue = red, luma = red
        let half = Double(n) / 2
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                red[Int(px[i])] &+= 1
                green[Int(px[i + 1])] &+= 1
                blue[Int(px[i + 2])] &+= 1
                let c = Self.ycbcr(Double(px[i]) / 255, Double(px[i + 1]) / 255, Double(px[i + 2]) / 255)
                luma[min(255, max(0, Int(c.y * 255 + 0.5)))] &+= 1
                let vx = Int(half + c.cb / 0.5 * zoom * half), vy = Int(half - c.cr / 0.5 * zoom * half)
                if vx >= 0, vx < n, vy >= 0, vy < n { vector[vy * n + vx] &+= 1 }
                let col = x * ww / width
                let row = wh - 1 - min(wh - 1, Int(c.y * Double(wh - 1) + 0.5))
                waveform[row * ww + col] &+= 1
            }
        }
        self.init(vector: vector, waveformWidth: ww, waveform: waveform, zoom: zoom,
                  histogram: Histogram(red: red, green: green, blue: blue, luma: luma))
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
        context.render(small, toBitmap: &px, rowBytes: w * 4, bounds: r, format: .RGBA8, colorSpace: SRGB.space)
        return Scopes(rgba: px, width: w, height: h, zoom: zoom)
    }

    // MARK: Drawing

    /// The vectorscope trace: each bin in the colour that sits there (`vectorTint`), alpha from
    /// log density, transparent elsewhere.
    public func vectorImage() -> CGImage? {
        let tint = Self.vectorTint(zoom: zoom)
        return Self.densityImage(vector, width: Self.vectorSize, height: Self.vectorSize) { tint[$0] }
    }

    /// Per vectorscope bin at `zoom`, the colour its Cb and Cr make at mid luma, brightened so its
    /// strongest channel is full: white at the centre, saturated hues at the rim. A bin's position
    /// is its hue and chroma, so nothing needs counting per pixel.
    static func vectorTint(zoom: Double) -> [(r: Double, g: Double, b: Double)] {
        tintLock.lock()
        defer { tintLock.unlock() }
        if let cached = tints[zoom] { return cached }
        let n = vectorSize, half = Double(n) / 2
        var out = [(r: Double, g: Double, b: Double)](repeating: (1, 1, 1), count: n * n)
        for y in 0..<n {
            for x in 0..<n {
                let cb = (Double(x) - half) / half * 0.5 / zoom, cr = (half - Double(y)) / half * 0.5 / zoom
                // Rec.709 Y′CbCr back to R′G′B′, at Y′ 0.5.
                let r = 0.5 + 1.5748 * cr, b = 0.5 + 1.8556 * cb
                let g = (0.5 - 0.2126 * r - 0.0722 * b) / 0.7152
                let c = (r: min(1, max(0, r)), g: min(1, max(0, g)), b: min(1, max(0, b)))
                let top = max(c.r, c.g, c.b, 0.01)
                out[y * n + x] = (c.r / top, c.g / top, c.b / top)
            }
        }
        tints[zoom] = out
        return out
    }

    private static let tintLock = NSLock()
    nonisolated(unsafe) private static var tints: [Double: [(r: Double, g: Double, b: Double)]] = [:]

    public func waveformImage() -> CGImage? {
        Self.densityImage(waveform, width: waveformWidth, height: Self.waveformHeight)
    }

    /// White, or each bin in `tint`'s colour for it.
    static func densityImage(_ counts: [UInt32], width: Int, height: Int,
                             tint: ((Int) -> (r: Double, g: Double, b: Double))? = nil) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        // Normalise to a high percentile rather than the peak, so one flat area (a white wall)
        // doesn't make everything else invisible.
        let nonzero = counts.compactMap { $0 > 0 ? Float($0) : nil }
        let ref = nonzero.isEmpty ? 1 : Double(percentile(nonzero, 0.98))
        let scale = 1 / log(1 + max(ref, 1))
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<counts.count where counts[i] > 0 {
            // At least faintly visible for a single pixel; premultiplied.
            let alpha = min(255, 40 + 215 * min(1, log(1 + Double(counts[i])) * scale))
            let c = tint?(i) ?? (r: 1, g: 1, b: 1)
            out[i * 4] = UInt8(alpha * c.r)
            out[i * 4 + 1] = UInt8(alpha * c.g)
            out[i * 4 + 2] = UInt8(alpha * c.b)
            out[i * 4 + 3] = UInt8(alpha)
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: SRGB.space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Where hues sit on the editors' colour wheels: at the angle the vectorscope puts them (red at
/// about 11 o'clock, yellow 9, green lower left, cyan lower right, blue 3, magenta upper right),
/// so a wheel pushed toward a colour moves the trace toward it. Drawing only: the stored hues
/// (`ColorGrading.Wheel.hue`, Oklab hues in `ColorStudio`) are unchanged. Angles in degrees,
/// counter-clockwise from the right, 0…360.
public enum WheelLayout {
    /// The vectorscope's angle of a colour wheel's tint hue (`ColorGrading.Wheel.hue`).
    public static func scopeAngle(tintHue h: Double) -> Double { tint.forward(h) }
    public static func tintHue(scopeAngle a: Double) -> Double { tint.inverse(a) }
    /// The vectorscope's angle of an Oklab hue (`ColorStudio`), measured on a mid-light, moderate
    /// colour of that hue: other colours of the hue land within a few degrees of it.
    public static func scopeAngle(oklabHue h: Double) -> Double { oklab.forward(h) }
    public static func oklabHue(scopeAngle a: Double) -> Double { oklab.inverse(a) }

    private static func angle(_ c: SIMD3<Double>) -> Double {
        let p = Scopes.vectorPosition(c.x, c.y, c.z)
        let a = atan2(p.y, p.x) * 180 / .pi
        return a < 0 ? a + 360 : a
    }

    private static let tint = Map { h in angle(SIMD3(repeating: 0.5) + ColorTools.hueDirection(h) * 0.1) }
    private static let oklab = Map { h in angle(Oklab.displayColor(l: 0.7, c: 0.08, h: h)) }

    /// A hue's angle every degree round, unwrapped so it only rises; read either way.
    struct Map {
        let angles: [Double]

        init(_ f: (Double) -> Double) {
            var a: [Double] = []
            for h in 0...360 {
                var v = f(Double(h))
                if let last = a.last { while v < last - 180 { v += 360 }; while v > last + 180 { v -= 360 } }
                a.append(v)
            }
            angles = a
        }

        func forward(_ h: Double) -> Double {
            let x = h - floor(h / 360) * 360, i = min(Int(x), 359), t = x - Double(i)
            let v = angles[i] + (angles[i + 1] - angles[i]) * t
            return v - floor(v / 360) * 360
        }

        func inverse(_ a: Double) -> Double {
            // Into the unwrapped run's turn, then the degree it falls in.
            var a = a
            while a < angles[0] { a += 360 }
            while a >= angles[0] + 360 { a -= 360 }
            var lo = 0, hi = 360
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if angles[mid] <= a { lo = mid } else { hi = mid }
            }
            let t = (a - angles[lo]) / max(angles[lo + 1] - angles[lo], 1e-9)
            let h = Double(lo) + min(max(t, 0), 1)
            return h - floor(h / 360) * 360
        }
    }
}
