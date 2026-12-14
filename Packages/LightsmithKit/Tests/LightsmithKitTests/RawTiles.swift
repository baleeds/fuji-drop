import CLibRaw
import CoreImage
@testable import LightsmithKit
import Foundation
import simd

/// A RAF's raw sensor values as a reference for decodes: black level subtracted, negatives
/// kept (no clipping, no demosaic, no colour matrix), averaged per colour over the 6×6 X-Trans
/// tiles of the visible area, in sensor orientation.
struct RawTiles {
    let width: Int
    let height: Int
    /// Mean R, G, B sensor value per tile, in raw levels above black.
    let rgb: [SIMD3<Double>]
    /// Brightest sensor value in each tile, raw levels above black (saturation check).
    let peak: [Double]
    /// Sensor saturation, raw levels above black.
    let white: Double
    /// The visible sensor area, pixels.
    let sensorSize: (width: Int, height: Int)
    /// The file's EXIF orientation (how decodes are turned upright).
    let exifOrientation: Int32

    static let tile = 6

    init(_ url: URL) throws {
        guard let lr = libraw_init(0) else { throw XTransDecoder.DecodeError.outOfMemory }
        defer { libraw_close(lr) }
        var code = libraw_open_file(lr, url.path)
        guard code == 0 else { throw XTransDecoder.DecodeError.libraw("open", code) }
        code = libraw_unpack(lr)
        guard code == 0 else { throw XTransDecoder.DecodeError.libraw("unpack", code) }
        let s = lr.pointee.rawdata.sizes
        guard let raw = lr.pointee.rawdata.raw_image else { throw XTransDecoder.DecodeError.unexpectedFormat("no raw image") }
        let pitch = Int(s.raw_pitch) / 2, top = Int(s.top_margin), left = Int(s.left_margin)
        let t = Self.tile

        // Black per pixel, as LibRaw composes it: `black` + `cblack[colour]` (colour 0…3) + the
        // pattern of cblack[4] rows × cblack[5] columns from cblack[6] (a zero dimension counts
        // as 1). Read through the colour data's pointer (the struct is 187 KB); `cblack[4104]`
        // is too large for Swift to import and sits right before `black` (libraw_types.h).
        // Fuji RAFs keep their black (the BlackLevel tag) in the pattern.
        let color = UnsafeRawPointer(lr).advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.color)!)
        let blackOffset = MemoryLayout<libraw_colordata_t>.offset(of: \.black)!
        func cblack(_ i: Int) -> Double {
            Double(color.load(fromByteOffset: blackOffset + (i - Int(LIBRAW_CBLACK_SIZE)) * 4, as: UInt32.self))
        }
        let base = Double(color.load(fromByteOffset: blackOffset, as: UInt32.self))
        let pattern = cblack(4) > 0 || cblack(5) > 0
        let rows = max(Int(cblack(4)), 1), cols = max(Int(cblack(5)), 1)
        guard t % rows == 0, t % cols == 0 else {
            throw XTransDecoder.DecodeError.unexpectedFormat("black pattern \(rows)×\(cols)")
        }
        // Tiles start on multiples of 6, so a pixel's place in its tile fixes its colour (0 R,
        // 1 G, 2 B) and its black: one 6×6 table of each.
        let colour = (0..<(t * t)).map { i in Int(libraw_COLOR(lr, Int32(i / t), Int32(i % t))) }
        let channel = colour.map { $0 == 3 ? 1 : $0 } // 3 is LibRaw's second green; X-Trans gives 0…2
        let black = (0..<(t * t)).map { i in
            base + cblack(colour[i]) + (pattern ? cblack(6 + (i / t % rows) * cols + i % t % cols) : 0)
        }
        let maximum = Double(libraw_get_color_maximum(lr))
        guard let highest = black.max(), black.min()! > 0, maximum > highest * 2 else {
            throw XTransDecoder.DecodeError.unexpectedFormat("black \(black.min()!)…\(black.max()!), white \(maximum)")
        }
        // Saturation above black for every pixel: the least headroom of any.
        white = maximum - highest
        sensorSize = (Int(s.width), Int(s.height))
        width = sensorSize.width / t
        height = sensorSize.height / t
        var rgb = [SIMD3<Double>](repeating: .zero, count: width * height)
        var peak = [Double](repeating: 0, count: width * height)
        for ty in 0..<height {
            for tx in 0..<width {
                var sum = (0.0, 0.0, 0.0), n = (0.0, 0.0, 0.0), top1 = 0.0
                for dy in 0..<t {
                    let row = raw + (ty * t + dy + top) * pitch + tx * t + left
                    for dx in 0..<t {
                        let i = dy * t + dx
                        let v = Double(row[dx]) - black[i]
                        switch channel[i] {
                        case 0: sum.0 += v; n.0 += 1
                        case 1: sum.1 += v; n.1 += 1
                        default: sum.2 += v; n.2 += 1
                        }
                        top1 = max(top1, v)
                    }
                }
                rgb[ty * width + tx] = SIMD3(sum.0 / n.0, sum.1 / n.1, sum.2 / n.2)
                peak[ty * width + tx] = top1
            }
        }
        self.rgb = rgb
        self.peak = peak
        let orientation = ImageLoading.properties(at: url)[kCGImagePropertyOrientation as String] as? NSNumber
        exifOrientation = orientation?.int32Value ?? 1
    }

    /// `decoded` (a Core Image decode of the same RAF at half size, upright) turned back to
    /// sensor orientation, placed on the sensor, and averaged over the same tiles. Returns the
    /// tiles it covers (indices into `rgb`), its mean colour on each, and how well it lines up
    /// (correlation of log green; a misplaced frame scores well under 0.98).
    func match(_ decoded: CIImage) -> (tiles: [Int], rgb: [SIMD3<Double>], correlation: Double) {
        // Back to sensor orientation (EXIF 6 and 8 undo each other; the rest undo themselves).
        let inverse: [Int32: Int32] = [6: 8, 8: 6]
        var image = decoded.oriented(forExifOrientation: inverse[exifOrientation] ?? exifOrientation)
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let w = Int(image.extent.width), h = Int(image.extent.height)
        let px = EditRenderer.rgbaFloats(image, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                         colorSpace: EditRenderer.linearSRGB)
        // Core Image's frame is the visible sensor less a margin on each side, centred (on the
        // X-T1: 16 rows and 18 columns in). Even, so a tile maps onto whole half-size pixels.
        let ay = (sensorSize.height - 2 * h) / 2 & ~1, ax = (sensorSize.width - 2 * w) / 2 & ~1
        let t = Self.tile, b = t / 2 // half-size pixels per tile side
        var tiles: [Int] = [], colours: [SIMD3<Double>] = []
        var logRaw: [Double] = [], logDecoded: [Double] = []
        for ty in 0..<height {
            let oy = (ty * t - ay) / 2
            guard oy >= 0, oy + b <= h else { continue }
            for tx in 0..<width {
                let ox = (tx * t - ax) / 2
                guard ox >= 0, ox + b <= w else { continue }
                var r = 0.0, g = 0.0, bl = 0.0
                for y in oy..<(oy + b) {
                    for x in ox..<(ox + b) {
                        let i = (y * w + x) * 4
                        r += Double(px[i]); g += Double(px[i + 1]); bl += Double(px[i + 2])
                    }
                }
                let k = ty * width + tx, mean = SIMD3(r, g, bl) / Double(b * b)
                tiles.append(k)
                colours.append(mean)
                if rgb[k].y > 50, rgb[k].y < 8000, mean.y > 0 {
                    logRaw.append(log2(rgb[k].y))
                    logDecoded.append(log2(mean.y))
                }
            }
        }
        return (tiles, colours, Self.pearson(logRaw, logDecoded))
    }

    static func pearson(_ a: [Double], _ b: [Double]) -> Double {
        let n = Double(a.count)
        guard n > 2 else { return 0 }
        let ma = a.reduce(0, +) / n, mb = b.reduce(0, +) / n
        var sab = 0.0, saa = 0.0, sbb = 0.0
        for (x, y) in zip(a, b) {
            sab += (x - ma) * (y - mb)
            saa += (x - ma) * (x - ma)
            sbb += (y - mb) * (y - mb)
        }
        return sab / sqrt(saa * sbb)
    }
}
