import CoreImage
@testable import FujiDropKit
import simd
import XCTest

/// Film-first feasibility probe, not a regression test: is Core Image's RAF decode with Apple's
/// tone curve off (`boostAmount = 0`, no local tone mapping) linear in scene light?
///
/// Compares it, one stop of brightness at a time, with the kit's own LibRaw decode (linear by
/// construction): a linear decode differs from it by one constant factor at every level. Also
/// checks that +1 EV doubles values, measures the headroom over white, and tabulates Apple's
/// default render (boost on) against linear, which is the curve a "neutral" stock would copy.
/// Prints tables; asserts only that something was measured. Runs on the repo's samples/*.RAF
/// and FUJIDROP_TEST_RAF; skipped when there are none.
final class FilmPathProbeTests: XCTestCase {
    static let factor = 8

    static var rafs: [URL] {
        var urls: [URL] = []
        // …/Packages/FujiDropKit/Tests/FujiDropKitTests/<this file> → repository root.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root = root.deletingLastPathComponent() }
        let samples = root.appendingPathComponent("samples")
        if let files = try? FileManager.default.contentsOfDirectory(at: samples, includingPropertiesForKeys: nil) {
            urls += files.filter { $0.pathExtension.uppercased() == "RAF" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        if let path = ProcessInfo.processInfo.environment["FUJIDROP_TEST_RAF"] { urls.append(URL(fileURLWithPath: path)) }
        return urls
    }

    struct Linear {
        let width: Int
        let height: Int
        /// Linear sRGB, row 0 at the top.
        let rgb: [SIMD3<Float>]
        /// Blocks with a saturated sensor value (LibRaw only).
        var clipped: [Bool] = []
    }

    /// LibRaw decode, box-averaged by `factor`, camera colour → linear sRGB.
    func libRaw(_ url: URL) throws -> Linear {
        let f = Self.factor
        let image = try XTransDecoder.decode(url)
        let m = LinearRenderer.cameraToSRGB(image.camXYZ)
        let w = image.width / f, h = image.height / f
        var out = [SIMD3<Float>](repeating: .zero, count: w * h)
        var clipped = [Bool](repeating: false, count: w * h)
        let scale = 1 / Float(65535 * f * f)
        image.pixels.withUnsafeBufferPointer { px in
            for y in 0..<h {
                for x in 0..<w {
                    var s = SIMD3<Float>(repeating: 0)
                    var top: UInt16 = 0
                    for dy in 0..<f {
                        let row = (y * f + dy) * image.width
                        for dx in 0..<f {
                            let i = (row + x * f + dx) * 3
                            s += SIMD3(Float(px[i]), Float(px[i + 1]), Float(px[i + 2]))
                            top = max(top, px[i], px[i + 1], px[i + 2])
                        }
                    }
                    out[y * w + x] = m * (s * scale)
                    clipped[y * w + x] = top >= 65000
                }
            }
        }
        var result = Linear(width: w, height: h, rgb: out)
        result.clipped = clipped
        return result
    }

    /// Core Image's decode at `width × height`, lens correction off so it lines up with LibRaw.
    func apple(_ url: URL, boost: Float?, exposure: Float = 0, localToneMap: Float? = 0,
               width w: Int, height h: Int) throws -> Linear {
        guard let f = CIRAWFilter(imageURL: url) else { throw XCTSkip("Core Image can't open \(url.lastPathComponent)") }
        f.isLensCorrectionEnabled = false
        if let boost { f.boostAmount = boost }
        if let localToneMap { f.localToneMapAmount = localToneMap }
        f.extendedDynamicRangeAmount = 1
        f.exposure = exposure
        f.scaleFactor = 1 / Float(Self.factor)
        guard let decoded = f.outputImage else { throw XCTSkip("No output for \(url.lastPathComponent)") }
        let e = decoded.extent
        let sy = CGFloat(h) / e.height, sx = CGFloat(w) / e.width
        let small = decoded
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx / sy])
        var px = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(small, toBitmap: &px, rowBytes: w * 16,
                                    bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                    format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        let rgb = (0..<(w * h)).map { SIMD3(px[$0 * 4], px[$0 * 4 + 1], px[$0 * 4 + 2]) }
        return Linear(width: w, height: h, rgb: rgb)
    }

    static func luma(_ c: SIMD3<Float>) -> Double { Double(0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z) }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return .nan }
        let s = v.sorted()
        return s[s.count / 2]
    }

    struct Row {
        let stop: Int
        let count: Int
        /// Median log2(test / (k · reference)) in this band: 0 everywhere = linear.
        let deviation: Double
    }

    /// Per-stop deviation of `test` from `ref` after one overall scale `k` (fitted on midtones).
    static func compare(_ ref: Linear, _ test: Linear) -> (k: Double, rows: [Row]) {
        var pairs: [(Double, Double)] = []
        for i in ref.rgb.indices where ref.clipped.isEmpty || !ref.clipped[i] {
            let a = luma(ref.rgb[i]), b = luma(test.rgb[i])
            if a > 1e-5, b > 1e-6 { pairs.append((a, b)) }
        }
        let mid = median(pairs.map { $0.0 })
        let k = median(pairs.filter { $0.0 > mid / 2 && $0.0 < mid * 2 }.map { $0.1 / $0.0 })
        var bins: [Int: [Double]] = [:]
        for (a, b) in pairs {
            let stop = Int((log2(a / mid)).rounded(.down))
            guard (-8...5).contains(stop) else { continue }
            bins[stop, default: []].append(log2(b / (k * a)))
        }
        let rows = bins.keys.sorted().compactMap { s -> Row? in
            guard let v = bins[s], v.count >= 30 else { return nil }
            return Row(stop: s, count: v.count, deviation: median(v))
        }
        return (k, rows)
    }

    /// As `compare`, but banded by absolute level (stops below LibRaw's sensor saturation = 1.0)
    /// and with `k` fitted only on well-exposed pixels (1/64…1/4 of saturation, about 250–4000 of
    /// 16383 on a 14-bit sensor), so the noise floor near black can't bias it.
    static func compareAbsolute(_ ref: Linear, _ test: Linear) -> (k: Double, rows: [Row]) {
        var pairs: [(Double, Double)] = []
        for i in ref.rgb.indices where ref.clipped.isEmpty || !ref.clipped[i] {
            let a = luma(ref.rgb[i]), b = luma(test.rgb[i])
            if a > 1e-6, b > 1e-7 { pairs.append((a, b)) }
        }
        let well = pairs.filter { $0.0 > 1.0 / 64 && $0.0 < 0.25 }
        guard well.count >= 30 else { return (.nan, []) }
        let k = median(well.map { $0.1 / $0.0 })
        var bins: [Int: [Double]] = [:]
        for (a, b) in pairs {
            let stop = Int(log2(a).rounded(.down))
            guard (-14...0).contains(stop) else { continue }
            bins[stop, default: []].append(log2(b / (k * a)))
        }
        let rows = bins.keys.sorted().compactMap { s -> Row? in
            guard let v = bins[s], v.count >= 30 else { return nil }
            return Row(stop: s, count: v.count, deviation: median(v))
        }
        return (k, rows)
    }

    static func absoluteTable(_ title: String, _ result: (k: Double, rows: [Row])) -> String {
        var s = "  \(title) (scale k = \(String(format: "%.3f", result.k)), fitted on 1/64…1/4 of saturation)\n"
        s += "    stops below saturation | ~14-bit level | pixels | deviation (stops)\n"
        for r in result.rows {
            s += String(format: "    %+5d                  | %8.0f      | %6d | %+.3f\n",
                        r.stop, 16383 * pow(2, Double(r.stop)), r.count, r.deviation)
        }
        return s
    }

    /// Is the deep-shadow gap a black offset? Fits apple = k·(libraw − c) on green-ish luma over
    /// 8…2048 of 16383, and reports the fit's residual per band, plus whether Apple's linear
    /// output keeps values below zero (then an offset could be added back without losing detail).
    static func offsetFit(_ ref: Linear, _ test: Linear) -> String {
        var a: [Double] = [], b: [Double] = []
        for i in ref.rgb.indices where ref.clipped.isEmpty || !ref.clipped[i] {
            let x = luma(ref.rgb[i]) * 16383
            if x > 8, x < 2048 { a.append(x); b.append(luma(test.rgb[i]) * 16383) }
        }
        guard a.count > 100 else { return "  offset fit: not enough pixels\n" }
        // Least squares b = p·a + q  →  k = p, c = −q/p.
        let n = Double(a.count), sa = a.reduce(0, +), sb = b.reduce(0, +)
        let saa = a.reduce(0) { $0 + $1 * $1 }, sab = zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
        let p = (n * sab - sa * sb) / (n * saa - sa * sa), q = (sb - p * sa) / n
        var s = String(format: "  offset fit apple = k·(libraw − c) over 8…2048: k %.3f, c %.1f of 16383\n", p, -q / p)
        var bins: [Int: [Double]] = [:]
        for (x, y) in zip(a, b) {
            let stop = Int(log2(x).rounded(.down))
            bins[stop, default: []].append(log2(max(y, 1e-3) / max(p * x + q, 1e-3)))
        }
        s += "    level | residual after offset (stops)\n"
        for k in bins.keys.sorted() where (bins[k]?.count ?? 0) >= 30 {
            s += String(format: "    %6.0f | %+.3f\n", pow(2, Double(k)), median(bins[k]!))
        }
        let channels = test.rgb.flatMap { [$0.x, $0.y, $0.z] }
        let negatives = channels.filter { $0 < 0 }.count
        s += String(format: "  Apple boost 0 minimum channel value %.5f, %.2f%% of channel values below 0\n",
                    Double(channels.min() ?? 0), 100 * Double(negatives) / Double(channels.count))
        return s
    }

    static func table(_ title: String, _ result: (k: Double, rows: [Row])) -> String {
        var s = "  \(title) (scale k = \(String(format: "%.3f", result.k)))\n"
        s += "    stop vs median | pixels | deviation (stops)\n"
        for r in result.rows {
            s += String(format: "    %+5d          | %6d | %+.3f\n", r.stop, r.count, r.deviation)
        }
        return s
    }

    func testAppleLinearDecodeMatchesLibRaw() throws {
        let urls = Self.rafs
        guard !urls.isEmpty else { throw XCTSkip("No RAFs in samples/ and FUJIDROP_TEST_RAF unset.") }
        var measured = 0
        for url in urls {
            let ref = try libRaw(url)
            let w = ref.width, h = ref.height
            let linear = try apple(url, boost: 0, width: w, height: h)
            let plusOne = try apple(url, boost: 0, exposure: 1, width: w, height: h)
            let boosted = try apple(url, boost: 1, width: w, height: h)
            let defaults = try apple(url, boost: nil, localToneMap: nil, width: w, height: h)
            let probe = CIRAWFilter(imageURL: url)
            var report = "FILM PROBE \(url.lastPathComponent) \(w)x\(h) (1/\(Self.factor) size)\n"
            report += String(format: "  defaults: boostAmount %.2f, localToneMapAmount %.2f, lens correction %@\n",
                             probe?.boostAmount ?? .nan, probe?.localToneMapAmount ?? .nan,
                             (probe?.isLensCorrectionEnabled ?? false) ? "on" : "off")
            report += Self.table("Apple boost 0 vs LibRaw (linear if all ≈ 0)", Self.compare(ref, linear))
            report += Self.absoluteTable("Apple boost 0 vs LibRaw by absolute level", Self.compareAbsolute(ref, linear))
            report += Self.absoluteTable("Apple boost 1 vs LibRaw by absolute level", Self.compareAbsolute(ref, boosted))
            report += Self.offsetFit(ref, linear)
            // +1 EV over boost 0, per band: 1.000 everywhere = exposure is a pure multiplier.
            var plus = Linear(width: w, height: h, rgb: linear.rgb)
            plus.clipped = ref.clipped
            let ev = Self.compare(plus, plusOne)
            report += Self.table("+1 EV vs 0 EV, boost 0 (expect k = 2, all ≈ 0)", ev)
            report += Self.table("Apple boost 1 vs LibRaw (Apple's default curve)", Self.compare(ref, boosted))
            report += Self.table("Apple all defaults vs LibRaw", Self.compare(ref, defaults))
            // Headroom: how far over white the linear decode goes.
            let lumas = linear.rgb.map(Self.luma)
            let mid = Self.median(lumas)
            let over = Double(linear.rgb.filter { $0.max() > 1 }.count) / Double(linear.rgb.count)
            report += String(format: "  boost 0: median luma %.4f, max luma %.3f (%.2f stops over median), %.2f%% of pixels over 1.0\n",
                             mid, lumas.max() ?? 0, log2((lumas.max() ?? 1) / mid), over * 100)
            report += String(format: "  LibRaw clipped blocks: %.2f%%\n",
                             100 * Double(ref.clipped.filter { $0 }.count) / Double(ref.clipped.count))
            print(report)
            measured += 1
        }
        XCTAssertGreaterThan(measured, 0)
    }
}
