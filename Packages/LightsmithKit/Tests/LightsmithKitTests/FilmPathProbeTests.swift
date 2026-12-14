import CoreImage
@testable import LightsmithKit
import simd
import XCTest

/// The film path's RAW decode on the sample RAFs (`docs/FILM-PLAN.md`). Runs on the repo's
/// samples/*.RAF when LIGHTSMITH_SAMPLES=1 (minutes: kept out of the everyday run), and on
/// LIGHTSMITH_TEST_RAF (CI's one RAF); skipped when there are none.
///
/// - `testDecodeLinearMatchesRawValues`: the M1 gate, `EditRenderer.decodeLinear` against the
///   raw sensor values.
/// - `testStandardStockMatchesClassicRender`: the M2 gate, the Standard stock against Apple's
///   default render (the classic pipeline with no edits).
/// - `testStartingExposureMatchesCameraJPEG`: the M3 gate, each stock's exposure constant plus
///   the frame's DR stops against the exposure that matches the camera's JPEG.
/// - `testAppleLinearDecodeMatchesLibRaw`: the planning probe, kept for its tables (prints;
///   asserts only that something was measured): Core Image with Apple's tone steps off against
///   the kit's LibRaw decode one stop at a time, +1 EV doubling values, headroom over white,
///   and Apple's default render (boost on) against linear, the curve the Standard stock copies.
final class FilmPathProbeTests: XCTestCase {
    static let factor = 8

    /// The RAFs the sample probes run on: samples/*.RAF with LIGHTSMITH_SAMPLES=1 (the probes take
    /// minutes on the nine samples, so the everyday run skips them, as CI does), then
    /// LIGHTSMITH_TEST_RAF.
    static var rafs: [URL] {
        let env = ProcessInfo.processInfo.environment
        var urls = env["LIGHTSMITH_SAMPLES"] == "1" ? rafs(in: "samples") : []
        if let path = env["LIGHTSMITH_TEST_RAF"] { urls.append(URL(fileURLWithPath: path)) }
        return urls
    }

    /// The repository root (…/Packages/LightsmithKit/Tests/LightsmithKitTests/<this file>).
    static let repoRoot: URL = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root = root.deletingLastPathComponent() }
        return root
    }()

    /// The RAWs in `folder` (relative to the repository root) with one of `extensions`, by name.
    static func rafs(in folder: String, extensions: Set<String> = ["RAF"]) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: repoRoot.appendingPathComponent(folder).resolvingSymlinksInPath(),
                                                                  includingPropertiesForKeys: nil)) ?? []
        return files.filter { extensions.contains($0.pathExtension.uppercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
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
    /// `shadowBias` 0 by default, as `decodeLinear` (Core Image's own default, 3, subtracts extra
    /// black: M1); nil keeps Apple's.
    func apple(_ url: URL, boost: Float?, exposure: Float = 0, localToneMap: Float? = 0, shadowBias: Float? = 0,
               width w: Int, height h: Int) throws -> Linear {
        guard let f = CIRAWFilter(imageURL: url) else { throw XCTSkip("Core Image can't open \(url.lastPathComponent)") }
        f.isLensCorrectionEnabled = false
        if let boost { f.boostAmount = boost }
        if let localToneMap { f.localToneMapAmount = localToneMap }
        if let shadowBias { f.shadowBias = shadowBias }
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

    static func table(_ title: String, _ result: (k: Double, rows: [Row])) -> String {
        var s = "  \(title) (scale k = \(String(format: "%.3f", result.k)))\n"
        s += "    stop vs median | pixels | deviation (stops)\n"
        for r in result.rows {
            s += String(format: "    %+5d          | %6d | %+.3f\n", r.stop, r.count, r.deviation)
        }
        return s
    }

    /// Film engine M1 gate: `EditRenderer.decodeLinear` is linear in scene light, measured
    /// against the raw sensor values themselves (`RawTiles`: black subtracted, negatives kept),
    /// not LibRaw's demosaiced picture, whose different colour matrix and highlight clipping
    /// move luma by up to 0.6 stop on coloured light. One colour map (3×3, no offset) fitted on
    /// mid-tones; then in every band from 32 raw levels up, the decode's luminance stays within
    /// 0.2 stop of the raw values'. Measured: within 0.05 on eight of the nine samples; DSCF3377
    /// 0.16 in one band (128–255 levels), where Apple's colour rendering shifts one dark,
    /// strongly coloured area (channels move in opposite directions). With Core Image's default
    /// `shadowBias` (3) the deep shadows fail by 0.9 stop to several stops.
    func testDecodeLinearMatchesRawValues() throws {
        let urls = Self.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.") }
        var measured = 0
        for url in urls {
            let name = url.lastPathComponent
            // Files this comparison can't line up are left out, by name: a lens Core Image
            // corrects (the decode is remapped against the sensor), or a raw layout RawTiles
            // doesn't read.
            if CIRAWFilter(imageURL: url)?.isLensCorrectionSupported == true {
                print("FILM M1 \(name): skipped, Core Image corrects this lens")
                continue
            }
            let raw: RawTiles
            do { raw = try RawTiles(url) } catch {
                print("FILM M1 \(name): skipped, raw values unreadable (\(error))")
                continue
            }
            let source = try EditRenderer.Source(url: url)
            let decoded = try EditRenderer.decodeLinear(source, settings: EditSettings(), scale: 0.5)
            let m = raw.match(decoded)
            XCTAssertGreaterThan(m.correlation, 0.98, "\(name): decode doesn't line up with the sensor")

            // Colour map raw → decode (least squares, no offset) on unclipped mid-tones.
            let unclipped = m.tiles.indices.filter { raw.peak[m.tiles[$0]] < raw.white * 0.9 }
            let mid = unclipped.filter { (raw.white / 64...raw.white / 4).contains(raw.rgb[m.tiles[$0]].y) }
            var xtx = simd_double3x3(), xty = simd_double3x3()
            for i in mid {
                let x = raw.rgb[m.tiles[i]], y = m.rgb[i]
                xtx += simd_double3x3(columns: (x * x.x, x * x.y, x * x.z))
                xty += simd_double3x3(columns: (y * x.x, y * x.y, y * x.z))
            }
            let map = xty * xtx.inverse // decode ≈ map · raw
            XCTAssertGreaterThanOrEqual(mid.count, 1000, "\(name): too few mid-tone tiles to fit the colour map")
            let finite = [map.columns.0, map.columns.1, map.columns.2].allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
            guard mid.count >= 1000, finite else {
                XCTFail("\(name): no usable colour map (\(mid.count) mid-tone tiles)")
                continue
            }

            var bands: [Int: [Double]] = [:]
            for i in unclipped {
                let x = raw.rgb[m.tiles[i]]
                guard x.y >= 32 else { continue }
                let p = map * x, a = m.rgb[i]
                let predicted = SRGB.luma(p.x, p.y, p.z), actual = SRGB.luma(a.x, a.y, a.z)
                guard predicted > 0, actual > 0 else { continue }
                bands[Int(log2(x.y)), default: []].append(log2(actual / predicted))
            }
            var report = String(format: "FILM M1 %@ (alignment %.4f)\n    raw level | tiles | luminance vs raw (stops)\n", name, m.correlation)
            let checked = bands.keys.sorted().filter { (bands[$0]?.count ?? 0) >= 30 }
            XCTAssertFalse(checked.isEmpty, "\(name): no band from 32 raw levels up had 30 tiles")
            for k in checked {
                let v = bands[k]!
                let d = Self.median(v)
                report += String(format: "    %6d    | %5d | %+.3f\n", 1 << k, v.count, d)
                XCTAssertLessThanOrEqual(abs(d), 0.2, "\(name): \(1 << k)…\((1 << (k + 1)) - 1) raw levels, \(v.count) tiles")
            }
            print(report)
            measured += 1
        }
        if measured == 0 { throw XCTSkip("No sample RAF could be compared with its raw values.") }
    }

    /// Film engine M2 gate: an edit on the Standard stock looks as edits did before the film
    /// engine: Apple's default RAW render (what the classic pipeline showed with no edits). Each
    /// RAF at the exposure that matches the camera's JPEG, with tuned noise reduction, as Apple
    /// renders it and through Standard, as opened and a stop brighter (Standard's black offset
    /// follows the decode's exposure, as Core Image's does); ΔE2000 per pixel (display sRGB,
    /// ~1000 px) under 3 on average.
    func testStandardStockMatchesClassicRender() throws {
        let urls = Self.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.") }
        var report = "FILM M2 Standard vs classic render (ΔE2000, display sRGB)\n    file          base EV  +EV | mean | p95\n"
        for url in urls { for brighter in [0.0, 1.0] {
            let source = try EditRenderer.Source(url: url)
            var film = EditSettings()
            film.noise = source.tunedNoise
            let jpeg = try XCTUnwrap(ImageLoading.embeddedJPEG(inRAW: url, maxPixelSize: 256), "\(url.lastPathComponent): no embedded JPEG")
            let match = try XCTUnwrap(CIRAWFilter(imageURL: url))
            match.extendedDynamicRangeAmount = 1
            film.baseExposure = Double(RAWRenderer.matchExposure(match, to: jpeg, passes: 3)) + brighter
            let scale = source.scale(forLongEdge: 1000)
            // Apple's render: the same decode with its tone steps at their defaults.
            let apple = try XCTUnwrap(CIRAWFilter(imageURL: url))
            apple.scaleFactor = Float(scale)
            apple.extendedDynamicRangeAmount = 1
            apple.exposure = Float(film.baseExposure)
            if let n = film.noise { apple.apply(n) }
            let a = try Self.displaySRGB(XCTUnwrap(apple.outputImage))
            let b = try Self.displaySRGB(EditRenderer.render(source, settings: film, scale: scale))
            XCTAssertEqual(a.count, b.count)
            let errors = stride(from: 0, to: min(a.count, b.count), by: 3).map { ColourMaths.deltaE2000(a[$0], b[$0]) }
            let mean = errors.reduce(0, +) / Double(errors.count)
            report += String(format: "    %@  %+.2f  %+.0f  | %.2f | %.2f\n", url.lastPathComponent, film.baseExposure,
                             brighter, mean, Double(percentile(errors.map(Float.init), 0.95)))
            XCTAssertLessThan(mean, 3, "\(url.lastPathComponent), \(brighter) EV brighter")
        } }
        print(report)
    }

    /// Film engine M3 gate: a film edit's deterministic start (`Source.filmBaseExposure`:
    /// Standard's exposure constant + the frame's DR stops, whatever the stock) against the
    /// exposure that makes each stock render as bright as the camera's JPEG (bright-half log
    /// average, `Brightness`). Per stock, the median within 0.1 EV of the start (otherwise it
    /// prints what to change in `tools/film-stocks/stocks.json`: Standard's `exposureConstant`, a
    /// film's `exposureOffset`). Standard and Portra 400 (the reference stocks): within 0.5 EV on
    /// every sample, 0.2 on three quarters of them. The other films: within 1.25 EV on every
    /// sample (a contrasty film renders a near-black DR400 frame's bright half far from the
    /// camera's JPEG, its own character, not a wrong offset: Ektar on DSCF2120, M7).
    func testStartingExposureMatchesCameraJPEG() throws {
        let urls = Self.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.") }
        struct Frame { let name: String, dr: Double, start: Double, linear: CIImage, target: GrayImage }
        let frames = try urls.map { url -> Frame in
            let source = try EditRenderer.Source(url: url)
            let jpeg = try XCTUnwrap(ImageLoading.embeddedJPEG(inRAW: url, maxPixelSize: 256))
            return Frame(name: url.lastPathComponent, dr: source.exposurePushStops, start: source.filmBaseExposure,
                         linear: try EditRenderer.decodeLinear(source, settings: EditSettings(), scale: source.scale(forLongEdge: 256)),
                         target: try XCTUnwrap(GrayImage(jpeg, maxSide: 256)))
        }
        var report = "FILM M3 starting exposure vs camera JPEG (EV)\n"
        let constant = StockLibrary.startExposure
        report += String(format: "  start: Standard's constant %+.2f + DR stops\n", constant)
        for stock in StockLibrary.all {
            let reference = stock.header.isStandard || stock.id == "portra400"
            var offsets: [Double] = []
            report += String(format: "  %@\n    file          DR | start | JPEG match | off\n", stock.name)
            for f in frames {
                // Exposure through the stock that matches the JPEG: a few fixed-point steps.
                var ev = f.start
                for _ in 0..<8 {
                    let image = stock.render(f.linear.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev]), exposure: ev)
                    let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: SRGB.space))
                    ev += Double(Brightness.brightHalfLogAverage(f.target) - Brightness.brightHalfLogAverage(try XCTUnwrap(GrayImage(cg, maxSide: 256))))
                }
                offsets.append(ev - f.dr)
                report += String(format: "    %@  %.0f | %+.2f | %+.2f      | %+.2f\n", f.name, f.dr, f.start, ev, f.start - ev)
                XCTAssertLessThanOrEqual(abs(f.start - ev), reference ? 0.5 : 1.25, "\(stock.name), \(f.name)")
            }
            let median = Self.median(offsets)
            let close = offsets.filter { abs($0 - constant) <= 0.2 }.count
            report += String(format: "    median (match − DR) %+.2f; within 0.2 EV: %d of %d\n", median, close, offsets.count)
            if reference { XCTAssertGreaterThanOrEqual(Double(close), 0.75 * Double(offsets.count), stock.name) }
            let fix = stock.id == StockLibrary.standardID
                ? String(format: "exposureConstant %.2f", median)
                : String(format: "exposureOffset %+.2f more than now", median - constant)
            XCTAssertEqual(median, constant, accuracy: 0.1, "\(stock.name): re-bake with \(fix)")
        }
        print(report)
    }

    /// A finished render's pixels as display sRGB (encoded, clamped as a display shows them).
    static func displaySRGB(_ image: CIImage) -> [SIMD3<Float>] {
        let e = image.extent.integral
        let px = EditRenderer.rgbaFloats(image, bounds: e, colorSpace: SRGB.space)
        return (0..<(Int(e.width) * Int(e.height))).map { i in
            simd_clamp(SIMD3(px[i * 4], px[i * 4 + 1], px[i * 4 + 2]), .zero, SIMD3(repeating: 1))
        }
    }

    func testAppleLinearDecodeMatchesLibRaw() throws {
        let urls = Self.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.") }
        var measured = 0
        for url in urls {
            let ref = try libRaw(url)
            let w = ref.width, h = ref.height
            let linear = try apple(url, boost: 0, width: w, height: h)
            let plusOne = try apple(url, boost: 0, exposure: 1, width: w, height: h)
            let boosted = try apple(url, boost: 1, shadowBias: nil, width: w, height: h)
            let defaults = try apple(url, boost: nil, localToneMap: nil, shadowBias: nil, width: w, height: h)
            let probe = CIRAWFilter(imageURL: url)
            var report = "FILM PROBE \(url.lastPathComponent) \(w)x\(h) (1/\(Self.factor) size)\n"
            report += String(format: "  defaults: boostAmount %.2f, localToneMapAmount %.2f, lens correction %@\n",
                             probe?.boostAmount ?? .nan, probe?.localToneMapAmount ?? .nan,
                             (probe?.isLensCorrectionEnabled ?? false) ? "on" : "off")
            report += Self.table("Apple boost 0 vs LibRaw (linear if all ≈ 0)", Self.compare(ref, linear))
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
