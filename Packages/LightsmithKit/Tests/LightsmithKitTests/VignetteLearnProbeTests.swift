import CoreImage
import Foundation
import ImageIO
import XCTest
@testable import LightsmithKit

/// Can a lens's shading be learned from a library (Dec 20)? Each photo's linear light (no lens
/// correction), its luminance's median by radius (r = 1 at the corner, Lensfun's), as log2 relative
/// to its centre. Across many photos the scene should average out and the lens stay. Writes every
/// photo's profile with its lens and aperture; tools fit and compare against Lensfun.
///
/// LIGHTSMITH_VIGNETTE_LIST: a file of RAF paths, one per line. LIGHTSMITH_VIGNETTE_OUT: the JSON.
final class VignetteLearnProbeTests: XCTestCase {
    static let bins = 24, longEdge = 480.0

    struct Profile: Codable {
        var file: String, lens: String, focal: Double, aperture: Double, iso: Double
        /// Per radius bin: median log2 luminance minus the centre's (nil: too few usable pixels).
        var relative: [Double?]
        var counts: [Int]
        /// Per radius bin, over smooth pixels: the sum of the radial slope of log2 luminance (stops
        /// per unit r, outward) and how many pixels.
        var slopeSum: [Double]
        var slopeCount: [Int]
    }

    func testLearnProfiles() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["LIGHTSMITH_VIGNETTE_LIST"], let out = env["LIGHTSMITH_VIGNETTE_OUT"] else {
            throw XCTSkip("Set LIGHTSMITH_VIGNETTE_LIST and LIGHTSMITH_VIGNETTE_OUT.")
        }
        let urls = try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
        let profiles = try AutoReference.eachPhoto(urls) { url -> Profile? in
            guard let p = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap({ CGImageSourceCopyPropertiesAtIndex($0, 0, nil) }) as? [CFString: Any],
                  let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any],
                  let lens = exif[kCGImagePropertyExifLensModel] as? String else { return nil }
            let source = try EditRenderer.Source(url: url)
            let settings = EditSettings.neutralStart(source)
            let image = try EditRenderer.decode(source, settings: settings, scale: source.scale(forLongEdge: Self.longEdge))
            return Self.profile(image).map { rel, counts, slopeSum, slopeCount in
                Profile(file: url.lastPathComponent, lens: lens, focal: exif[kCGImagePropertyExifFocalLength] as? Double ?? 0,
                        aperture: exif[kCGImagePropertyExifFNumber] as? Double ?? 0,
                        iso: (exif[kCGImagePropertyExifISOSpeedRatings] as? [Double])?.first ?? 0, relative: rel, counts: counts,
                        slopeSum: slopeSum, slopeCount: slopeCount)
            }
        }
        let data = try JSONEncoder().encode(profiles.compactMap { $0 })
        try data.write(to: URL(fileURLWithPath: out))
        print("VIGNETTE \(profiles.compactMap { $0 }.count) profiles → \(out)")
    }

    /// Median log2 luminance per radius bin, relative to the centre bin; nil when the centre has
    /// too few usable pixels (clipped or black).
    static func profile(_ image: CIImage) -> ([Double?], [Int], [Double], [Int])? {
        let e = image.extent.integral
        let w = Int(e.width), h = Int(e.height)
        var px = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: w * 16, bounds: e, format: .RGBAf,
                                    colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        // Clipping: near the frame's brightest channel value.
        var top: Float = 0
        for i in stride(from: 0, to: px.count, by: 4) { top = max(top, px[i], px[i + 1], px[i + 2]) }
        var bins = [[Float]](repeating: [], count: bins)
        var logs = [Float](repeating: .nan, count: w * h)
        let half = hypot(Double(w), Double(h)) / 2
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let (r, g, b) = (px[i], px[i + 1], px[i + 2])
                guard max(r, g, b) < 0.9 * top else { continue }
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                guard lum > 1e-3 else { continue }
                logs[y * w + x] = log2(lum)
                let radius = hypot(Double(x) + 0.5 - Double(w) / 2, Double(y) + 0.5 - Double(h) / 2) / half
                bins[min(Int(radius * Double(Self.bins)), Self.bins - 1)].append(log2(lum))
            }
        }
        // Smooth pixels' radial slope (central differences, two pixels apart).
        var slopeSum = [Double](repeating: 0, count: Self.bins), slopeCount = [Int](repeating: 0, count: Self.bins)
        let smooth = Double(ProcessInfo.processInfo.environment["LIGHTSMITH_VIGNETTE_SMOOTH"] ?? "") ?? 0.03  // stops per pixel: steeper is the scene (an edge, texture)
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                let gx = Double(logs[y * w + x + 2] - logs[y * w + x - 2]) / 4
                let gy = Double(logs[(y + 2) * w + x] - logs[(y - 2) * w + x]) / 4
                guard gx.isFinite, gy.isFinite, hypot(gx, gy) < smooth else { continue }
                let dx = Double(x) + 0.5 - Double(w) / 2, dy = Double(y) + 0.5 - Double(h) / 2
                let d = hypot(dx, dy)
                guard d > 1 else { continue }
                let bin = min(Int(d / half * Double(Self.bins)), Self.bins - 1)
                slopeSum[bin] += (gx * dx + gy * dy) / d * half
                slopeCount[bin] += 1
            }
        }
        func median(_ v: [Float]) -> Double? {
            guard v.count >= 50 else { return nil }
            let s = v.sorted()
            return Double(s[s.count / 2])
        }
        guard let centre = median(bins[0]) else { return nil }
        return (bins.map { median($0).map { $0 - centre } }, bins.map(\.count), slopeSum, slopeCount)
    }
}
