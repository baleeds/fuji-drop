import CoreImage
@testable import LightsmithKit
import simd
import XCTest

/// Film engine M4 gate (`docs/FILM-PLAN.md`): the prototype's Highlights/Shadows measurements
/// (`tools/film-stocks/prototype/measure.py blends|blacks`) reproduced by the app's code, through
/// Portra 400, on the sample RAFs. Skipped without them (so on CI).
///
/// - Blends: for global/local mixes, the slider amount that moves its band by the prototype's
///   target (Shadows +8 L* on −4…−1 stops, Highlights −12 L* above +1.5): about the calibrated
///   strength (a full slider is `FilmTuning.toneReach` of it), so the calibration holds; then how far the mid-tones (−0.5…+1) move (within 10 % or 1.5 L*)
///   and how much fine detail the band keeps (no less than 10 % under the prototype).
/// - Blacks: Shadows +1 at the default mix, the shadow band's (−4.5…−1.5) lift with no
///   protection, protected at the photo's own black, and at it capped at −6 stops.
final class FilmLightProbeTests: XCTestCase {
    struct Frame {
        let name: String
        let settings: EditSettings
        let light: CIImage
        let analysis: EditAnalysis
        let base: CIImage
        let stock: FilmStock
        /// Stops from the stock's mid-grey, per pixel.
        let stops: [Float]
        let width: Int, height: Int
        var none: [Float] = []
    }

    func frame(_ name: String) throws -> Frame? {
        guard let url = FilmPathProbeTests.rafs.first(where: { $0.lastPathComponent == "\(name).RAF" }) else { return nil }
        let source = try EditRenderer.Source(url: url)
        var s = EditSettings()
        s.stock = "portra400"
        s.baseExposure = source.filmBaseExposure
        let light = try EditRenderer.decodeLinear(source, settings: s, scale: source.scale(forLongEdge: 900))
        let e = light.extent.integral
        let stock = try XCTUnwrap(StockLibrary.stock("portra400"))
        let mid = Float(stock.header.input.middleGrey)
        let px = EditRenderer.rgbaFloats(light, bounds: e, colorSpace: EditRenderer.linearSRGB)
        let n = Int(e.width) * Int(e.height)
        let stops: [Float] = (0..<n).map { (i: Int) -> Float in
            let r: Float = px[i * 4], g: Float = px[i * 4 + 1], b: Float = px[i * 4 + 2]
            let y: Float = 0.2126 * r + 0.7152 * g + 0.0722 * b
            return log2(max(y, 1e-6) / mid)
        }
        let analysis = EditAnalysis.analyze(decoded: light, settings: s)
        let guide = light.applyingFilter("CILinearToSRGBToneCurve")
        var f = Frame(name: name, settings: s, light: light, analysis: analysis,
                      base: EditRenderer.upsample(analysis.base, guide: guide), stock: stock, stops: stops,
                      width: Int(e.width), height: Int(e.height))
        f.none = lightness(f, s)
        return f
    }

    /// L* of the picture with `s`'s Highlights and Shadows (`black`: the protection override).
    func lightness(_ f: Frame, _ s: EditSettings, black: Double? = nil) -> [Float] {
        let light = FilmLight.shadowsHighlights(f.light, settings: s, middleGrey: f.stock.header.input.middleGrey,
                                                base: f.base, analysis: f.analysis, black: black)
        let picture = f.stock.render(light, exposure: s.baseExposure)
        let px = EditRenderer.rgbaFloats(picture, bounds: f.light.extent.integral, colorSpace: EditRenderer.linearSRGB)
        return (0..<(f.width * f.height)).map { i in
            let y = 0.2126 * min(max(px[i * 4], 0), 1) + 0.7152 * min(max(px[i * 4 + 1], 0), 1) + 0.0722 * min(max(px[i * 4 + 2], 0), 1)
            return y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y
        }
    }

    func mean(_ v: [Float], _ f: Frame, _ band: (Float) -> Bool) -> Double {
        var s = 0.0, n = 0.0
        for i in v.indices where band(f.stops[i]) { s += Double(v[i]); n += 1 }
        return s / max(n, 1)
    }

    func change(_ p: [Float], _ f: Frame, _ band: (Float) -> Bool) -> Double {
        mean(zip(p, f.none).map { $0 - $1 }, f, band)
    }

    /// Fine detail: the picture minus its blur (σ 1.5 px), its spread over the band.
    func detail(_ p: [Float], _ f: Frame, _ band: (Float) -> Bool) -> Double {
        let blurred = EditAnalysis.blur(p, width: f.width, height: f.height, sigma: 1.5)
        let t = zip(p, blurred).map { $0 - $1 }
        let m = mean(t, f, band)
        return sqrt(mean(t.map { ($0 - Float(m)) * ($0 - Float(m)) }, f, band))
    }

    static let shadowBand: (Float) -> Bool = { $0 >= -4 && $0 < -1 }
    static let highlightBand: (Float) -> Bool = { $0 >= 1.5 }
    static let midBand: (Float) -> Bool = { $0 >= -0.5 && $0 < 1 }

    func testBlendsMatchThePrototype() throws {
        let frames = try ["DSCF2065", "DSCF2977", "DSCF3377"].compactMap(frame)
        guard frames.count == 3 else { throw XCTSkip("Needs DSCF2065, DSCF2977 and DSCF3377 in samples/ and LIGHTSMITH_SAMPLES=1.") }
        // The prototype's table (docs/FILM-PLAN.md): detail kept, mid-tones move, per mix.
        let prototype: [(edit: String, local: Double, detail: Double, spill: Double)] = [
            ("Shadows", 0, 1.05, 6.3), ("Shadows", 0.34, 0.99, 4.2), ("Shadows", 1, 0.87, 0.0),
            ("Highlights", 0, 0.93, -9.7), ("Highlights", 0.34, 0.88, -6.6), ("Highlights", 1, 0.79, -0.3),
        ]
        var report = "FILM M4 Highlights/Shadows blends (Portra 400): detail kept, mid-tones move (L*), slider\n"
        for row in prototype {
            let shadows = row.edit == "Shadows"
            let band = shadows ? Self.shadowBand : Self.highlightBand, goal = shadows ? 8.0 : -12.0
            var details: [Double] = [], spills: [Double] = [], amounts: [Double] = []
            for f in frames {
                func settings(_ k: Double) -> EditSettings {
                    var s = f.settings
                    if shadows { (s.shadows, s.shadowsLocal) = (k, row.local) } else { (s.highlights, s.highlightsLocal) = (-k, row.local) }
                    return s
                }
                var lo = 0.0, hi = 3.0
                for _ in 0..<12 {
                    let k = (lo + hi) / 2, d = change(lightness(f, settings(k)), f, band)
                    if shadows ? d < goal : d > goal { lo = k } else { hi = k }
                }
                let k = (lo + hi) / 2, p = lightness(f, settings(k))
                details.append(detail(p, f, band) / detail(f.none, f, band))
                spills.append(change(p, f, Self.midBand))
                amounts.append(k)
            }
            let d = details.reduce(0, +) / 3, sp = spills.reduce(0, +) / 3, k = amounts.reduce(0, +) / 3
            report += String(format: "  %@ %3.0f%% local: %.2f (prototype %.2f), %+.1f (%+.1f), slider %.2f\n",
                             row.edit, row.local * 100, d, row.detail, sp, row.spill, k)
            // At least as much detail as the prototype kept, less 10 % (local mixes keep more: the
            // base layer is smoother, from 512 px laid over along edges, so the gain doesn't follow
            // texture).
            XCTAssertGreaterThan(d, 0.9 * row.detail, "\(row.edit) \(row.local): detail")
            XCTAssertEqual(sp, row.spill, accuracy: max(0.1 * abs(row.spill), 1.5), "\(row.edit) \(row.local): mid-tones")
            XCTAssertEqual(k * FilmTuning.toneReach, 1, accuracy: 0.5,
                           "\(row.edit) \(row.local): the target is about the calibrated strength")
        }
        print(report)
    }

    func testBlackProtectionMatchesThePrototype() throws {
        let frames = try ["DSCF1700", "DSCF2440", "DSCF2120"].compactMap(frame)
        guard frames.count == 3 else { throw XCTSkip("Needs DSCF1700, DSCF2440 and DSCF2120 in samples/ and LIGHTSMITH_SAMPLES=1.") }
        let band: (Float) -> Bool = { $0 > -4.5 && $0 < -1.5 }
        var report = "FILM M4 black protection, Shadows +1 at 20 % local (Portra 400), shadow-band lift (L*)\n"
        for f in frames {
            var s = f.settings
            s.shadows = 1
            let own = f.analysis.blackStops + log2(0.18 / f.stock.header.input.middleGrey)
            let none = change(lightness(f, s, black: -100), f, band)
            let uncapped = change(lightness(f, s, black: own), f, band)
            let capped = change(lightness(f, s), f, band)
            report += String(format: "  %@: own black %+.1f; none %+.1f, uncapped %+.1f, capped %+.1f\n",
                             f.name, own, none, uncapped, capped)
            XCTAssertGreaterThan(capped, 0.6 * none, "\(f.name): the cap keeps most of the lift")
            XCTAssertLessThanOrEqual(capped, none + 0.1)
            if own > -5 { XCTAssertLessThan(uncapped, 0.7 * none, "\(f.name): its own black alone would cut the lift") }
        }
        print(report)
    }
}
