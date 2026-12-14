import CoreImage
@testable import LightsmithKit
import XCTest

final class FilmGrainTests: XCTestCase {
    /// A flat grey frame (linear value `v`) of `size`.
    private func frame(_ v: CGFloat, width: CGFloat, height: CGFloat) -> CIImage {
        CIImage(color: CIColor(red: v, green: v, blue: v, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// Green channel (linear) of a `side`² square at the frame's centre.
    private func pixels(_ image: CIImage, side: Int = 128) -> [Float] {
        let e = image.extent
        let r = CGRect(x: (e.midX - CGFloat(side) / 2).rounded(), y: (e.midY - CGFloat(side) / 2).rounded(),
                       width: CGFloat(side), height: CGFloat(side))
        var px = [Float](repeating: 0, count: side * side * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: side * 16, bounds: r, format: .RGBAf,
                                    colorSpace: EditRenderer.linearSRGB)
        return stride(from: 1, to: px.count, by: 4).map { px[$0] }
    }

    private func stats(_ v: [Float]) -> (mean: Double, sd: Double) {
        let m = v.reduce(0) { $0 + Double($1) } / Double(v.count)
        let sd = (v.reduce(0) { $0 + pow(Double($1) - m, 2) } / Double(v.count)).squareRoot()
        return (m, sd)
    }

    func testSettingsRoundTripAndDefaults() throws {
        var s = EditSettings()
        XCTAssertEqual(s.grain, 0)
        XCTAssertEqual(s.grainSize, 0.4)
        s.grain = 0.5
        s.grainSize = 0.8
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        XCTAssertEqual(s.cleared.grain, 0)
    }

    func testNoAmountChangesNothing() {
        let image = frame(0.2, width: 600, height: 400)
        var s = EditSettings()
        s.grainSize = 1
        XCTAssertEqual(stats(pixels(EditRenderer.finish(image, settings: s))).sd, 0, accuracy: 1e-6)
    }

    /// At full size the midtones vary by about `strength` (relative), around the same mean.
    func testFullSizeGrainHasTheIntendedStrength() {
        let v = 0.2
        let image = FilmGrain.apply(to: frame(CGFloat(v), width: 4896, height: 3264), amount: 0.8, size: 0.5)
        let (mean, sd) = stats(pixels(image, side: 256))
        XCTAssertEqual(mean, v, accuracy: v * 0.03, "grain doesn't brighten or darken")
        let intended = FilmGrain.strength(amount: 0.8, size: 0.5) * v
        XCTAssertGreaterThan(sd, intended * 0.6)
        XCTAssertLessThan(sd, intended * 1.6)
    }

    func testHighlightsGetLessGrainThanMidtones() {
        func sd(_ v: CGFloat) -> Double {
            stats(pixels(FilmGrain.apply(to: frame(v, width: 4896, height: 3264), amount: 1, size: 0.5))).sd
        }
        XCTAssertLessThan(sd(0.95), sd(0.3) * 0.4)
    }

    func testCoarserGrainIsLarger() {
        // Neighbouring pixels agree more when grains are bigger.
        func correlation(_ size: Double) -> Double {
            let p = pixels(FilmGrain.apply(to: frame(0.2, width: 4896, height: 3264), amount: 1, size: size))
            let (m, _) = stats(p)
            var num = 0.0, den = 0.0
            for i in 0..<(p.count - 1) where (i + 1) % 128 != 0 {
                num += (Double(p[i]) - m) * (Double(p[i + 1]) - m)
                den += pow(Double(p[i]) - m, 2)
            }
            return num / den
        }
        XCTAssertGreaterThan(correlation(1), correlation(0) + 0.05)
    }

    /// The preview shows what the full-size frame would look like shrunk: grain sized to the
    /// frame, weaker where it's finer than a pixel.
    func testPreviewMatchesShrunkFullSize() {
        let full = pixels(FilmGrain.apply(to: frame(0.2, width: 4896, height: 3264), amount: 1, size: 0.4), side: 256)
        // 4×4 box average: the full frame at 1224 px.
        var shrunk: [Float] = []
        for by in 0..<64 {
            for bx in 0..<64 {
                var s: Float = 0
                for y in 0..<4 { for x in 0..<4 { s += full[(by * 4 + y) * 256 + bx * 4 + x] } }
                shrunk.append(s / 16)
            }
        }
        let preview = pixels(FilmGrain.apply(to: frame(0.2, width: 1224, height: 816), amount: 1, size: 0.4), side: 64)
        let a = stats(shrunk).sd, b = stats(preview).sd
        XCTAssertGreaterThan(b, a * 0.5)
        XCTAssertLessThan(b, a * 2)
    }

    /// Colour grain: each channel has some grain of its own; grey grain is the same in all three.
    func testColourGrain() {
        func channels(_ colour: Double) -> [SIMD3<Float>] {
            let image = FilmGrain.apply(to: frame(0.2, width: 4896, height: 3264), amount: 1, size: 0.5, colour: colour)
            return (0..<20).map { linearPixel(image, x: 2400 + $0 * 3, y: 1600) }
        }
        for p in channels(0) {
            XCTAssertEqual(p.x, p.y, accuracy: 1e-5)
            XCTAssertEqual(p.y, p.z, accuracy: 1e-5)
        }
        let coloured = channels(0.3)
        XCTAssertGreaterThan(coloured.map { abs($0.x - $0.z) }.max() ?? 0, 0.002)
    }

    func testRepeatable() {
        let image = frame(0.2, width: 2000, height: 1300)
        XCTAssertEqual(pixels(FilmGrain.apply(to: image, amount: 0.7, size: 0.3)),
                       pixels(FilmGrain.apply(to: image, amount: 0.7, size: 0.3)))
    }
}
