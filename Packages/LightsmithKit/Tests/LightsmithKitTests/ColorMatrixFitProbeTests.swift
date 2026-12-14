import CoreImage
@testable import LightsmithKit
import XCTest

/// SPIKE probe (LibRaw plan, step 1): fits a camera's two colour matrices (Standard A, D65) and
/// forward matrices to Core Image's own colour, for the LibRaw backing.
///
/// For each RAF in LIGHTSMITH_RAFS (colon-separated; pooled by model), LibRaw's camera RGB (the
/// backing's samples) and Core Image's decode of the RAF, with its white balance set to each
/// illuminant's chromaticity, are averaged over 16 px blocks. Core Image's linear output there
/// is close to a 3×3 matrix of camera RGB (`A`), fitted by least squares on relative error. From
/// it: the camera's neutral for the illuminant (A⁻¹ · white), the forward matrix (A, in XYZ D50,
/// times that neutral) and the colour matrix (the inverse of camera → XYZ under the
/// illuminant). Prints the fit's residual, Swift for `DCPProfile.builtIn`, then writes a backing
/// with the fit (and one with the built-in profile, if any) and compares the editor's decode
/// with Core Image's: R/G and B/G of the mean, and the median block error, at as shot, ±60
/// mired, tint +20 and fixed temperatures.
final class ColorMatrixFitProbeTests: XCTestCase {
    typealias M3 = [Double] // row-major 3×3

    struct Illuminant { let code: Int; let name: String; let xy: (Double, Double) }
    static let stdA = Illuminant(code: 17, name: "Standard A", xy: (0.44758, 0.40745))
    static let d65 = Illuminant(code: 21, name: "D65", xy: (0.31271, 0.32902))

    func testFitMatrices() throws {
        guard let list = ProcessInfo.processInfo.environment["LIGHTSMITH_RAFS"] else {
            throw XCTSkip("Set LIGHTSMITH_RAFS to RAF paths.")
        }
        let raws = list.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        var byModel: [String: [(URL, Blocks)]] = [:]
        for raw in raws {
            let blocks = try cameraBlocks(raw)
            byModel[blocks.model, default: []].append((raw, blocks))
        }
        let was = LibRawBacking.isEnabled
        defer { LibRawBacking.isEnabled = was; DCPProfile.fitted = [:] }
        for (model, shots) in byModel.sorted(by: { $0.key < $1.key }) {
            print("=== \(model): \(shots.map { $0.0.lastPathComponent }.joined(separator: ", "))")
            if ProcessInfo.processInfo.environment["LIGHTSMITH_FIT_SCAN"] != nil {
                for k in [2856.0, 3200, 3600, 4200, 5000, 6504, 8000] {
                    let xy = planckian(k)
                    var cam: [[Double]] = [], out: [[Double]] = []
                    for (raw, blocks) in shots {
                        let apple = try appleBlocks(raw, blocks: blocks, xy: xy)
                        let g = zip(blocks.rgb, apple).map { ($0[1], $1[1]) }
                        print(String(format: "    %@ G correlation %.4f", raw.lastPathComponent, correlation(g)))
                        // Core Image's G ÷ camera G by camera G (median per bin): flat if linear.
                        var bins: [Int: [Double]] = [:]
                        for (c, a) in g where c > 0.002 { bins[Int(log2(c) * 2), default: []].append(a / c) }
                        print("    ratio by brightness: " + bins.keys.sorted().map { k -> String in
                            let v = bins[k]!.sorted(); return String(format: "%.3f:%.3f(%d)", pow(2, Double(k) / 2), v[v.count / 2], v.count)
                        }.joined(separator: " "))
                        for (i, c) in blocks.rgb.enumerated() where blocks.usable[i] && apple[i].min()! > gamutFloor * apple[i].max()! {
                            cam.append(c); out.append(apple[i])
                        }
                    }
                    // Camera RGB of the blocks Core Image renders grey (within 3 %).
                    var greys: [[Double]] = []
                    for (raw, blocks) in shots {
                        let apple = try appleBlocks(raw, blocks: blocks, xy: xy)
                        for (i, c) in blocks.rgb.enumerated() where blocks.usable[i] {
                            let o = apple[i]
                            if abs(log(o[0] / o[1])) < 0.03 && abs(log(o[2] / o[1])) < 0.03 { greys.append([c[0] / c[1], c[2] / c[1]]) }
                        }
                    }
                    if !greys.isEmpty {
                        let r = greys.map { $0[0] }.sorted(), b = greys.map { $0[1] }.sorted()
                        print(String(format: "  %.0f K greys: %d, camera R/G %.3f (%.3f–%.3f), B/G %.3f (%.3f–%.3f)", k, greys.count,
                                     r[r.count / 2], r[r.count / 10], r[r.count * 9 / 10], b[b.count / 2], b[b.count / 10], b[b.count * 9 / 10]))
                    }
                    let a = fit(cam, out), res = residual(a, cam, out)
                    var n = apply(inv(a), [1, 1, 1]); n = n.map { $0 / n[1] }
                    print(String(format: "  %.0f K: %d blocks, median %.2f %%, 90th %.2f %%, neutral %.3f %.3f %.3f",
                                 k, cam.count, res.median * 100, res.p90 * 100, n[0], n[1], n[2]))
                }
                continue
            }
            var fits: [(Illuminant, M3)] = []
            for ill in [Self.stdA, Self.d65] {
                var cam: [[Double]] = [], out: [[Double]] = []
                for (raw, blocks) in shots {
                    let apple = try appleBlocks(raw, blocks: blocks, xy: ill.xy)
                    // Not where Core Image's output nears zero in a channel: it clamps there.
                    for (i, c) in blocks.rgb.enumerated() where blocks.usable[i] && apple[i].min()! > gamutFloor * apple[i].max()! {
                        cam.append(c); out.append(apple[i])
                    }
                }
                let a = fit(cam, out)
                let res = residual(a, cam, out)
                print(String(format: "  %@: %d blocks, median error %.2f %%, 90th %.2f %% (chroma, relative)",
                             ill.name, cam.count, res.median * 100, res.p90 * 100))
                fits.append((ill, a))
            }
            let profile = matrices(fits)
            print(swift(model, profile))
            let d65Only = matrices([fits[1]])
            // Hybrid: D65's colour for both, Standard A's neutral from the grey blocks' curve.
            let greyA = try greyNeutral(at: Self.stdA, shots)
            let hybrid = matrices(fits, neutral1: greyA, sameForward: true)
            print(swift(model + " hybrid", hybrid))
            print(swift(model + " D65 only", d65Only))
            if ProcessInfo.processInfo.environment["LIGHTSMITH_NO_VERIFY"] != nil { continue }

            for (label, fitted) in [("two fitted", Optional(profile)), ("hybrid", hybrid), ("D65 fitted only", d65Only), ("built-in", nil)] {
                if fitted == nil && DCPProfile.builtIn[model] == nil { continue }
                // LIGHTSMITH_VERIFY: only this one ("built-in", "hybrid", …).
                if let only = ProcessInfo.processInfo.environment["LIGHTSMITH_VERIFY"], only != label { continue }
                print("  -- backed with the \(label) matrices / Apple")
                for (raw, _) in shots {
                    DCPProfile.fitted[model] = fitted
                    DCPProfile.useFitted = fitted != nil
                    defer { DCPProfile.useFitted = false }
                    try verify(raw)
                }
            }
        }
    }

    // MARK: Data

    struct Blocks {
        var model = ""
        var columns = 0, rows = 0
        var rgb: [[Double]] = []
        var usable: [Bool] = []
    }
    let block = 16
    /// Blocks are left out where Core Image's darkest channel is under this share of its brightest.
    let gamutFloor = Double(ProcessInfo.processInfo.environment["LIGHTSMITH_GAMUT_FLOOR"] ?? "") ?? 0.03

    /// The backing's camera RGB (cleaned, cropped to Core Image's frame), averaged per block.
    func cameraBlocks(_ raw: URL) throws -> Blocks {
        guard let f = CIRAWFilter(imageURL: raw), let image = f.outputImage else { throw CocoaError(.fileReadCorruptFile) }
        let layout = try XTransDecoder.layout(raw)
        let frame = try XTransDecoder.decode(raw)
        let native = ColorCleanup.clean(frame)
        let crop = LibRawBacking.appleFrame(layout: layout, appleSize: (Int(image.extent.width), Int(image.extent.height)))
        var b = Blocks(model: frame.model, columns: crop.width / block, rows: crop.height / block)
        for by in 0..<b.rows {
            for bx in 0..<b.columns {
                var s = [0.0, 0.0, 0.0]; var top: UInt16 = 0
                for y in 0..<block {
                    let row = (crop.y + by * block + y) * frame.width + crop.x + bx * block
                    for x in 0..<block {
                        let o = (row + x) * 3
                        for c in 0..<3 { s[c] += Double(native[o + c]); top = max(top, native[o + c]) }
                    }
                }
                let n = Double(block * block) * 65535
                let rgb = s.map { $0 / n }
                b.rgb.append(rgb)
                b.usable.append(top < 52000 && rgb.min()! > 0.004)
            }
        }
        return b
    }

    private let ctx = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAf])
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// Core Image's linear decode of the RAF (no tone steps) at white point `xy`, per block.
    func appleBlocks(_ raw: URL, blocks: Blocks, xy: (Double, Double)) throws -> [[Double]] {
        guard let f = CIRAWFilter(imageURL: raw) else { throw CocoaError(.fileReadCorruptFile) }
        f.neutralChromaticity = CGPoint(x: xy.0, y: xy.1)
        f.boostAmount = 0; f.localToneMapAmount = 0; f.shadowBias = 0; f.exposure = 0
        guard let image = f.outputImage else { throw CocoaError(.fileReadCorruptFile) }
        return average(image, blocks)
    }

    func average(_ image: CIImage, _ b: Blocks) -> [[Double]] {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        var buf = [Float](repeating: 0, count: w * h * 4)
        ctx.render(image, toBitmap: &buf, rowBytes: w * 16, bounds: image.extent, format: .RGBAf, colorSpace: linear)
        var out: [[Double]] = []
        for by in 0..<b.rows {
            for bx in 0..<b.columns {
                var s = [0.0, 0.0, 0.0]
                for y in 0..<block {
                    let row = (by * block + y) * w + bx * block
                    for x in 0..<block { for c in 0..<3 { s[c] += Double(buf[(row + x) * 4 + c]) } }
                }
                out.append(s.map { $0 / Double(block * block) })
            }
        }
        return out
    }

    // MARK: Fit

    /// A with out ≈ A · cam, minimising error relative to each block's brightness.
    func fit(_ cam: [[Double]], _ out: [[Double]]) -> M3 {
        var ctc = [Double](repeating: 0, count: 9), cto = [Double](repeating: 0, count: 9)
        for (c, o) in zip(cam, out) {
            let wgt = 1 / pow(c.reduce(0, +), 2)
            for i in 0..<3 { for j in 0..<3 { ctc[i * 3 + j] += wgt * c[i] * c[j]; cto[i * 3 + j] += wgt * c[i] * o[j] } }
        }
        // (CᵀC) X = CᵀO, X = Aᵀ.
        let x = mul(inv(ctc), cto)
        return transpose(x)
    }

    /// Per block: the length of the chroma error (out's r/g, b/g against the fit's), relative.
    func residual(_ a: M3, _ cam: [[Double]], _ out: [[Double]]) -> (median: Double, p90: Double) {
        var errs = zip(cam, out).map { c, o -> Double in
            let p = apply(a, c)
            let dr = log(max(p[0], 1e-6) / p[1]) - log(max(o[0], 1e-6) / o[1])
            let db = log(max(p[2], 1e-6) / p[1]) - log(max(o[2], 1e-6) / o[1])
            return (dr * dr + db * db).squareRoot()
        }
        errs.sort()
        return (errs[errs.count / 2], errs[errs.count * 9 / 10])
    }

    /// The camera neutral Core Image uses at `ill`, from the blocks it renders grey at a run of
    /// temperatures (3400–8000 K): log R/G and B/G as quadratics in mireds, evaluated at `ill`'s.
    func greyNeutral(at ill: Illuminant, _ shots: [(URL, Blocks)]) throws -> [Double] {
        var rows: [(m: Double, r: Double, b: Double)] = []
        for k in [3400.0, 3800, 4200, 4600, 5000, 5800, 6504, 8000] {
            var r: [Double] = [], b: [Double] = []
            for (raw, blocks) in shots {
                let apple = try appleBlocks(raw, blocks: blocks, xy: planckian(k))
                for (i, c) in blocks.rgb.enumerated() where blocks.usable[i] {
                    let o = apple[i]
                    if abs(log(o[0] / o[1])) < 0.03 && abs(log(o[2] / o[1])) < 0.03 { r.append(log(c[0] / c[1])); b.append(log(c[2] / c[1])) }
                }
            }
            guard r.count >= 20 else { continue }
            r.sort(); b.sort()
            rows.append((1e6 / k, r[r.count / 2], b[b.count / 2]))
        }
        func quad(_ ys: [Double]) -> [Double] { // y = c0 + c1 m + c2 m²
            var ata = [Double](repeating: 0, count: 9), aty = [0.0, 0, 0]
            for (row, y) in zip(rows, ys) {
                let v = [1, row.m / 100, row.m * row.m / 10000]
                for i in 0..<3 { aty[i] += v[i] * y; for j in 0..<3 { ata[i * 3 + j] += v[i] * v[j] } }
            }
            return apply(inv(ata), aty)
        }
        let cr = quad(rows.map { $0.r }), cb = quad(rows.map { $0.b })
        let cct = cctOf(ill.xy), m = 1e6 / cct
        let v = [1, m / 100, m * m / 10000]
        let n = [exp(zip(cr, v).map(*).reduce(0, +)), 1, exp(zip(cb, v).map(*).reduce(0, +))]
        print(String(format: "  grey neutral at %@ (%.0f K, from %d temperatures): %.4f 1 %.4f", ill.name, cct, rows.count, n[0], n[2]))
        return n
    }

    /// McCamy's correlated colour temperature.
    func cctOf(_ xy: (Double, Double)) -> Double {
        let n = (xy.0 - 0.3320) / (0.1858 - xy.1)
        return 449 * n * n * n + 3525 * n * n + 6823.3 * n + 5520.33
    }

    /// The DNG matrices from each illuminant's camera → linear sRGB fit. `neutral1` replaces the
    /// first fit's camera neutral; `sameForward` takes the last fit's colour for both.
    func matrices(_ fits: [(Illuminant, M3)], neutral1: [Double]? = nil, sameForward: Bool = false) -> DCPProfile.Matrices {
        // Linear sRGB → XYZ D50 (ICC, Bradford-adapted).
        let srgbToXYZ50: M3 = [0.4360747, 0.3850649, 0.1430804, 0.2225045, 0.7168786, 0.0606169, 0.0139322, 0.0971045, 0.7141733]
        let d50 = [0.9642, 1.0, 0.8249]
        var cms: [M3] = [], fms: [M3] = []
        func forward(_ a: M3) -> M3 {
            var neutral = apply(inv(a), [1, 1, 1])
            neutral = neutral.map { $0 / neutral[1] }
            let fm = mul(mul(srgbToXYZ50, a), diag(neutral))
            // Rows scaled so white maps to D50 exactly.
            let white = apply(fm, [1, 1, 1])
            return (0..<9).map { fm[$0] * d50[$0 / 3] / white[$0 / 3] }
        }
        for (index, (ill, a)) in fits.enumerated() {
            var neutral = apply(inv(a), [1, 1, 1])
            neutral = neutral.map { $0 / neutral[1] }
            if index == 0, let neutral1 { neutral = neutral1 }
            let fm = sameForward ? forward(fits.last!.1) : forward(a)
            // Camera → XYZ under the illuminant: undo the white balance, adapt D50 → it.
            let illXYZ = [ill.xy.0 / ill.xy.1, 1, (1 - ill.xy.0 - ill.xy.1) / ill.xy.1]
            let camToXYZ = mul(mul(bradford(from: d50, to: illXYZ), fm), diag(neutral.map { 1 / $0 }))
            var cm = inv(camToXYZ)
            // As Adobe's: the illuminant's white maps to a camera neutral whose largest value is 1.
            let n = apply(cm, illXYZ).max()!
            cm = cm.map { $0 / n }
            print(String(format: "  %@ camera neutral (R, G, B): %.4f %.4f %.4f", ill.name, neutral[0], neutral[1], neutral[2]))
            cms.append(cm); fms.append(fm)
        }
        func r(_ m: M3) -> [(Int32, Int32)] { m.map { (Int32(($0 * 10000).rounded()), 10000) } }
        let two = fits.count > 1
        return DCPProfile.Matrices(illuminants: (fits[0].0.code, two ? fits[1].0.code : 0),
                                   colorMatrix1: r(cms[0]), colorMatrix2: two ? r(cms[1]) : [],
                                   forwardMatrix1: r(fms[0]), forwardMatrix2: two ? r(fms[1]) : [], defaultBlackRender: 1)
    }

    func swift(_ model: String, _ m: DCPProfile.Matrices) -> String {
        func row(_ v: [(Int32, Int32)]) -> String { "[" + v.map { "(\($0.0), \($0.1))" }.joined(separator: ", ") + "]" }
        return """
                // Fitted to Core Image's colour (ColorMatrixFitProbeTests)
                "\(model)": Matrices(illuminants: (\(m.illuminants.0), \(m.illuminants.1)),
                             colorMatrix1: \(row(m.colorMatrix1)),
                             colorMatrix2: \(row(m.colorMatrix2)),
                             forwardMatrix1: \(row(m.forwardMatrix1)),
                             forwardMatrix2: \(row(m.forwardMatrix2)),
                             defaultBlackRender: \(m.defaultBlackRender)),
        """
    }

    // MARK: Verify

    func verify(_ raw: URL) throws {
        LibRawBacking.isEnabled = true
        if let cached = LibRawBacking.cacheURL(for: raw) { try? FileManager.default.removeItem(at: cached) }
        try LibRawBacking.prepare(raw)
        defer { if let cached = LibRawBacking.cacheURL(for: raw) { try? FileManager.default.removeItem(at: cached) } }
        let source = try EditRenderer.Source(url: raw)
        var cases: [(String, Double?, Double)] = [("as shot", nil, 0), ("+60 mired", 60, 0), ("-60 mired", -60, 0), ("tint +20", 0, 20)]
        for k in [3000.0, 4500, 6500, 8000] { cases.append(("\(Int(k)) K", source.miredOffset(of: k), 0)) }
        var line = "    \(raw.lastPathComponent):"
        for (label, mireds, tint) in cases {
            var s = EditSettings()
            s.noise = nil
            if let mireds { s.temperature = source.kelvin(miredOffset: mireds); s.tint = source.asShotTint + tint }
            LibRawBacking.isEnabled = true
            let backed = try EditRenderer.decodeLinear(source, settings: s, scale: 0.25)
            LibRawBacking.isEnabled = false
            let apple = try EditRenderer.decodeLinear(source, settings: s, scale: 0.25)
            let mb = mean(backed), ma = mean(apple)
            let rg = (mb[0] / mb[1]) / (ma[0] / ma[1]), bg = (mb[2] / mb[1]) / (ma[2] / ma[1])
            // Per 8 px block of the quarter-size decode.
            let small = Blocks(columns: Int(apple.extent.width) / 8, rows: Int(apple.extent.height) / 8)
            let pb = average8(backed, small), pa = average8(apple, small)
            var errs: [Double] = []
            for (p, q) in zip(pb, pa) where q.min()! > 0.01 && q.max()! < 0.9 && p.min()! > 0.005 {
                let dr = log(p[0] / p[1]) - log(q[0] / q[1]), db = log(p[2] / p[1]) - log(q[2] / q[1])
                errs.append((dr * dr + db * db).squareRoot())
            }
            errs.sort()
            let med = errs.isEmpty ? .nan : errs[errs.count / 2]
            line += String(format: "\n      %-10@ R/G %.3f B/G %.3f, G %+.2f stops; blocks: median %.1f %%",
                           label as NSString, rg, bg, log2(mb[1] / ma[1]), med * 100)
        }
        print(line)
    }

    func average8(_ image: CIImage, _ b: Blocks) -> [[Double]] {
        let moved = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let w = b.columns * 8, h = b.rows * 8
        var buf = [Float](repeating: 0, count: w * h * 4)
        ctx.render(moved, toBitmap: &buf, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: linear)
        var out: [[Double]] = []
        for by in 0..<b.rows { for bx in 0..<b.columns {
            var s = [0.0, 0.0, 0.0]
            for y in 0..<8 { for x in 0..<8 { for c in 0..<3 { s[c] += Double(buf[((by * 8 + y) * w + bx * 8 + x) * 4 + c]) } } }
            out.append(s.map { $0 / 64 })
        } }
        return out
    }

    func mean(_ image: CIImage) -> [Double] {
        var px = [Float](repeating: 0, count: 4)
        let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        ctx.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        return px.map(Double.init)
    }

    /// Planckian locus chromaticity (Kim et al.), 1667–25000 K.
    func planckian(_ t: Double) -> (Double, Double) {
        let x = t <= 4000 ? -0.2661239e9 / (t * t * t) - 0.2343589e6 / (t * t) + 0.8776956e3 / t + 0.179910
                          : -3.0258469e9 / (t * t * t) + 2.1070379e6 / (t * t) + 0.2226347e3 / t + 0.240390
        let y = t <= 2222 ? -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683
              : t <= 4000 ? -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867
                          : 3.0817580 * x * x * x - 5.87338670 * x * x + 3.75112997 * x - 0.37001483
        return (x, y)
    }

    func correlation(_ p: [(Double, Double)]) -> Double {
        let n = Double(p.count), ma = p.reduce(0) { $0 + $1.0 } / n, mb = p.reduce(0) { $0 + $1.1 } / n
        var sab = 0.0, saa = 0.0, sbb = 0.0
        for (a, b) in p { sab += (a - ma) * (b - mb); saa += (a - ma) * (a - ma); sbb += (b - mb) * (b - mb) }
        return sab / (saa * sbb).squareRoot()
    }

    // MARK: 3×3

    func mul(_ a: M3, _ b: M3) -> M3 {
        (0..<9).map { k in (0..<3).reduce(0) { $0 + a[(k / 3) * 3 + $1] * b[$1 * 3 + k % 3] } }
    }
    func apply(_ a: M3, _ v: [Double]) -> [Double] { (0..<3).map { i in (0..<3).reduce(0) { $0 + a[i * 3 + $1] * v[$1] } } }
    func diag(_ v: [Double]) -> M3 { [v[0], 0, 0, 0, v[1], 0, 0, 0, v[2]] }
    func transpose(_ a: M3) -> M3 { (0..<9).map { a[($0 % 3) * 3 + $0 / 3] } }
    func inv(_ m: M3) -> M3 {
        let (a, b, c, d, e, f, g, h, i) = (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8])
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        return [e * i - f * h, c * h - b * i, b * f - c * e,
                f * g - d * i, a * i - c * g, c * d - a * f,
                d * h - e * g, b * g - a * h, a * e - b * d].map { $0 / det }
    }
    /// Bradford adaptation from white `s` to white `d` (XYZ).
    func bradford(from s: [Double], to d: [Double]) -> M3 {
        let b: M3 = [0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296]
        let ls = apply(b, s), ld = apply(b, d)
        return mul(mul(inv(b), diag((0..<3).map { ld[$0] / ls[$0] })), b)
    }
}
