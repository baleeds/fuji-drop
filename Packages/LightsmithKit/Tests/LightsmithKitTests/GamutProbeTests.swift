import CoreImage
@testable import LightsmithKit
import simd
import XCTest

/// How much of each photo's light is outside sRGB where a film stock reads it, and the sheets Soften's
/// curve was picked from (`ColorSoften`; prints, asserts only that something was measured). Every
/// stock's input is per-channel log of linear sRGB, so a negative channel goes in at the floor
/// (−8 stops): out-of-sRGB colours are clamped to sRGB's edge before the film sees them.
///
/// Light as the stock gets it with no edits: `decodeLinear` at the film start exposure with tuned
/// noise reduction. Pixels darker than 5 stops under the stock's mid-grey (max channel) are left
/// out: there a negative channel is noise around black. Distances are `ColorSoften.distance`
/// (1 = sRGB's edge); ACES compresses from about 0.8, the "near" band.
///
/// LIGHTSMITH_SAMPLES=1: samples/*.RAF; LIGHTSMITH_TEST_RAF: one more file.
final class GamutProbeTests: XCTestCase {
    /// Whether the probes decode with Core Image (LIGHTSMITH_GAMUT_DECODER=apple) instead of
    /// the editor's decoder (LibRaw for an X-Trans RAF).
    static let onApple = ProcessInfo.processInfo.environment["LIGHTSMITH_GAMUT_DECODER"] == "apple"
    static var decoderName: String { onApple ? "Apple decode" : "the editor's decoder (LibRaw for X-Trans RAFs)" }

    override func setUp() {
        LibRawBacking.forcesApple = Self.onApple
    }

    override func tearDown() {
        LibRawBacking.forcesApple = false
    }

    /// `source`'s LibRaw backing, made if it needs one.
    static func prepare(_ source: EditRenderer.Source) throws {
        if LibRawBacking.needsPreparing(source.url) { try LibRawBacking.prepare(source.url) }
    }

    /// The film engine's decode as the editor makes it, on the probes' decoder.
    static func decodeLinear(_ source: EditRenderer.Source, settings: EditSettings, scale: Double) throws -> CIImage {
        try prepare(source)
        return try EditRenderer.decodeLinear(source, settings: settings, scale: scale)
    }

    /// DSCF2826's leash and faces, as fractions of the frame from the top left.
    static let leashCrop = CGRect(x: 0.44, y: 0.52, width: 0.2, height: 0.2)
    static let facesCrop = CGRect(x: 0.29, y: 0.13, width: 0.28, height: 0.24)

    /// Skin-coloured (R > G > B, warm): rough, it takes any warm colour.
    static func isSkin(_ c: SIMD3<Float>) -> Bool { c.x > c.y && c.y > c.z && c.x > 1.15 * c.z }

    /// ΔE2000 of each pixel pair.
    static func deltaE(_ a: [SIMD3<Float>], _ b: [SIMD3<Float>]) -> [Float] {
        zip(a, b).map { Float(ColourMaths.deltaE2000($0, $1)) }
    }

    /// "mean / p99 / max" of ΔE values.
    static func stats(_ e: [Float]) -> String {
        guard !e.isEmpty else { return "—" }
        return String(format: "%.2f / %.2f / %.2f", e.reduce(0, +) / Float(e.count), percentile(e, 0.99), e.max()!)
    }

    /// A sheet page: dark, tables of pictures with captions.
    static func page(title: String, intro: String, body: String, imageWidth: Int) -> String {
        """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>\(AutoReference.esc(title))</title><style>
        body{font:14px -apple-system,sans-serif;background:#1c1c1e;color:#ddd;margin:24px}
        h2{margin:36px 0 4px}p{color:#999;margin:4px 0 12px}table{border-collapse:collapse}
        td,th{padding:4px;vertical-align:top;text-align:left;font-weight:normal}th{color:#aaa}img{width:\(imageWidth)px;display:block}
        </style></head><body><h1>\(AutoReference.esc(title))</h1><p>\(intro)</p>\(body)</body></html>
        """
    }

    static func writeJPEG(_ image: CIImage, _ url: URL) throws {
        try EditRenderer.context.writeJPEGRepresentation(of: image, to: url, colorSpace: SRGB.space,
                                                         options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
    }

    static func writePNG(_ image: CIImage, _ url: URL) throws {
        try EditRenderer.context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: SRGB.space)
    }

    /// Distances counted into the report's bands.
    struct Tally {
        var near = 0, out = 0, out12 = 0, out15 = 0
        var distances: [Float] = []

        mutating func add(_ d: Float) {
            distances.append(d)
            if d > 1 {
                out += 1
                if d > 1.2 { out12 += 1 }
                if d > 1.5 { out15 += 1 }
            } else if d > 0.8 {
                near += 1
            }
        }

        func pct(_ k: Int) -> Double { 100 * Double(k) / Double(distances.count) }
        /// "near | out | >1.2 | >1.5 | worst p99.9" as the reports print them.
        var columns: String {
            String(format: "%6.2f   | %6.3f | %6.3f | %6.3f | %5.2f", pct(near), pct(out), pct(out12), pct(out15), percentile(distances, 0.999))
        }
    }

    static func label(_ url: URL) -> String { url.lastPathComponent.padding(toLength: 13, withPad: " ", startingAt: 0) }

    func testOutOfGamutLightAtStockInput() throws {
        let urls = FilmPathProbeTests.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.") }
        let floor = Float((StockLibrary.standard?.header.input.middleGrey ?? 0.18) * pow(2, -5))
        var report = "[\(Self.decoderName)] GAMUT at the stock's input (% of visible pixels; distance: 1 = sRGB edge)\n"
        report += "    file           visible | near 0.8–1 | out >1 | >1.2 | >1.5 | worst p99.9 | out by colour (neg R/G/B)\n"
        var measured = 0
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            var s = EditSettings()
            s.baseExposure = source.filmBaseExposure
            s.noise = source.tunedNoise
            let light = try Self.decodeLinear(source, settings: s, scale: source.scale(forLongEdge: 1500))
            let e = light.extent.integral
            let px = EditRenderer.rgbaFloats(light, bounds: e, colorSpace: EditRenderer.linearSRGB)
            let n = Int(e.width) * Int(e.height)
            var tally = Tally()
            var negative = SIMD3<Int>(repeating: 0)
            for i in 0..<n {
                let c = SIMD3(px[i * 4], px[i * 4 + 1], px[i * 4 + 2])
                guard c.max() >= floor else { continue }
                let d = ColorSoften.distance(c)
                tally.add(d)
                if d > 1 { negative &+= SIMD3(c.x < 0 ? 1 : 0, c.y < 0 ? 1 : 0, c.z < 0 ? 1 : 0) }
            }
            guard !tally.distances.isEmpty else { continue }
            measured += 1
            func share(_ k: Int) -> Int { tally.out == 0 ? 0 : Int((100 * Double(k) / Double(tally.out)).rounded()) }
            report += String(format: "    %@  %5.1f%% |   %@       | %d/%d/%d %%\n", Self.label(url),
                             100 * Double(tally.distances.count) / Double(n), tally.columns,
                             share(negative.x), share(negative.y), share(negative.z))
        }
        print(report)
        XCTAssertGreaterThan(measured, 0)
    }

    /// The same distances on the kit's LibRaw decode (camera colour → linear sRGB by the RAF's own
    /// matrix, no gamut handling), for the RAFs it reads: whether Core Image's decode already pulls
    /// colours in. Visible: max channel within 7 stops of the frame's 99th percentile.
    func testOutOfGamutLightInLibRawDecode() throws {
        let urls = FilmPathProbeTests.rafs.filter { $0.pathExtension.uppercased() == "RAF" }
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.") }
        var report = "GAMUT in the LibRaw decode (% of visible pixels)\n    file           near 0.8–1 | out >1 | >1.2 | >1.5 | worst p99.9\n"
        var measured = 0
        for url in urls {
            guard let linear = try? FilmPathProbeTests().libRaw(url) else { continue }
            let floor = percentile(linear.rgb.map { $0.max() }, 0.99) / 128
            var tally = Tally()
            for (k, c) in linear.rgb.enumerated() where !linear.clipped[k] && c.max() >= floor {
                tally.add(ColorSoften.distance(c))
            }
            guard !tally.distances.isEmpty else { continue }
            measured += 1
            report += "    \(Self.label(url))    \(tally.columns)\n"
        }
        print(report)
        XCTAssertGreaterThan(measured, 0)
    }

    /// ACES Reference Gamut Compression's own curve (power 1.2, no luminance kept), in linear sRGB:
    /// what the owner first saw before Soften's curve was tuned from it.
    struct GamutCompression {
        let name: String
        let threshold: Float
        let limit: Float
        let power: Float = 1.2
        /// The factor that puts `limit` on sRGB's edge.
        var scale: Float { (limit - threshold) / pow(pow((1 - threshold) / (limit - threshold), -power) - 1, 1 / power) }

        /// `px` (linear sRGB RGBA floats of `extent`) compressed, as an image.
        func apply(_ px: [Float], extent e: CGRect) -> CIImage {
            var px = px
            let t = threshold, s = scale, p = power
            for i in stride(from: 0, to: px.count, by: 4) {
                let a = max(px[i], px[i + 1], px[i + 2])
                guard a > 1e-6 else { continue }
                for j in i..<i + 3 {
                    let d = (a - px[j]) / a
                    guard d > t else { continue }
                    let x = (d - t) / s
                    px[j] = a - (t + s * x / pow(1 + pow(x, p), 1 / p)) * a
                }
            }
            let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
            return CIImage(bitmapData: data, bytesPerRow: Int(e.width) * 16, size: e.size, format: .RGBAf,
                           colorSpace: EditRenderer.linearSRGB).transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
        }
    }

    /// Before/after pictures for gamut compression in front of the stock: chosen samples through
    /// Standard and Ultramax 400, with no compression, ACES-style (from 0.8) and tight (from 0.95),
    /// as JPEGs plus a crop of each frame's area nearest or past sRGB's edge, and an index.html to
    /// look at them side by side. LIGHTSMITH_GAMUT_COMPARE: the folder to write to. The stocks'
    /// tables only (no grain, halation or edits), at the film start exposure.
    func testGamutCompressionComparison() throws {
        guard let folder = ProcessInfo.processInfo.environment["LIGHTSMITH_GAMUT_COMPARE"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("Set LIGHTSMITH_GAMUT_COMPARE to a folder.")
        }
        let samples = FilmPathProbeTests.rafs(in: "samples")
        let chosen = ["DSCF8111", "DSCF4887", "DSCF1168", "9228767335", "DSCF5563", "DSCF7905", "DSCF5700"].compactMap { name in
            samples.first { $0.deletingPathExtension().lastPathComponent == name }
        }
        let extra = ProcessInfo.processInfo.environment["LIGHTSMITH_TEST_RAF"].map { [URL(fileURLWithPath: $0)] } ?? []
        let urls = extra + chosen
        guard !urls.isEmpty else { throw XCTSkip("No samples/ RAFs.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stocks = try ["standard", "ultramax400"].map { try XCTUnwrap(StockLibrary.stock($0), $0) }
        let variants: [GamutCompression?] = [nil, GamutCompression(name: "ACES-style (0.8 → 1.2)", threshold: 0.8, limit: 1.2),
                                             GamutCompression(name: "Tight (0.95 → 1.2)", threshold: 0.95, limit: 1.2)]
        let variantNames = variants.map { $0?.name ?? "None" }
        let crop = 420
        var body = ""
        for url in urls {
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            var s = EditSettings()
            s.baseExposure = source.filmBaseExposure
            s.noise = source.tunedNoise
            let decoded = try Self.decodeLinear(source, settings: s, scale: source.scale(forLongEdge: 2000))
            let e = decoded.extent.integral
            let px = EditRenderer.rgbaFloats(decoded, bounds: e, colorSpace: EditRenderer.linearSRGB)
            let light = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: Int(e.width) * 16, size: e.size,
                                format: .RGBAf, colorSpace: EditRenderer.linearSRGB).transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))

            // The crop: the window with the most light near or past sRGB's edge (distance over 0.8, squared).
            let w = Int(e.width), h = Int(e.height), cell = 20
            let gw = w / cell, gh = h / cell
            var grid = [Float](repeating: 0, count: gw * gh)
            var outCount = 0
            for y in 0..<gh * cell { for x in 0..<gw * cell {
                let i = (y * w + x) * 4
                let c = SIMD3(px[i], px[i + 1], px[i + 2])
                guard c.max() > 0.006 else { continue }
                let d = ColorSoften.distance(c)
                if d > 1 { outCount += 1 }
                if d > 0.8 { grid[(y / cell) * gw + x / cell] += (d - 0.8) * (d - 0.8) }
            } }
            let k = crop / cell
            var best = (score: Float(-1), x: 0, y: 0)
            for gy in 0...(gh - k) { for gx in 0...(gw - k) {
                var sum: Float = 0
                for yy in gy..<gy + k { for xx in gx..<gx + k { sum += grid[yy * gw + xx] } }
                if sum > best.score { best = (sum, gx, gy) }
            } }
            let cropRect = CGRect(x: Double(best.x * cell) / Double(w), y: Double(best.y * cell) / Double(h),
                                  width: Double(crop) / Double(w), height: Double(crop) / Double(h)).denormalized(in: e)

            body += "<h2>\(name)</h2><p>\(String(format: "%.2f", 100 * Double(outCount) / Double(w * h)))% of pixels outside sRGB at the stock's input</p><table>"
            body += "<tr><th></th>" + variantNames.map { "<th>\($0)</th>" }.joined() + "</tr>"
            let inputs = variants.map { $0?.apply(px, extent: e) ?? light }
            var differences = "<p>ΔE2000 against None (display sRGB, mean / p99 / max)</p><table><tr><th></th>"
                + variantNames.dropFirst().map { "<th>\($0)</th>" }.joined() + "</tr>"
            for stock in stocks {
                var fulls = "<tr><th>\(stock.name)</th>", crops = "<tr><th>\(stock.name)<br>crop</th>"
                var reference: [SIMD3<Float>] = []
                differences += "<tr><th>\(stock.name)</th>"
                for (j, input) in inputs.enumerated() {
                    // Rendered once, then written and measured from memory.
                    let picture = AutoAdjust.Scene.held(stock.render(input, exposure: s.baseExposure).cropped(to: e))
                    let shown = FilmPathProbeTests.displaySRGB(picture.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25)))
                    if j == 0 { reference = shown } else {
                        let summary = Self.stats(Self.deltaE(reference, shown))
                        differences += "<td>\(summary)</td>"
                        print("GAMUT \(name) \(stock.id) \(variantNames[j]): ΔE \(summary)")
                    }
                    let base = "\(name)-\(stock.id)-\(j)"
                    try Self.writeJPEG(picture, folder.appendingPathComponent(base + ".jpg"))
                    try Self.writePNG(picture.cropped(to: cropRect), folder.appendingPathComponent(base + "-crop.png"))
                    fulls += "<td><img src=\"\(base).jpg\" title=\"\(variantNames[j])\"></td>"
                    crops += "<td><img src=\"\(base)-crop.png\" title=\"\(variantNames[j])\"></td>"
                }
                body += fulls + "</tr>" + crops + "</tr>"
                differences += "</tr>"
            }
            body += "</table>" + differences + "</table>"
        }
        let intro = """
        Each photo with no edits at the film start exposure (\(Self.decoderName)), through the stock's table only (no grain, halation
        or edits). Compression is ACES Reference Gamut Compression's curve in linear sRGB: distances from the max channel (1 = sRGB's
        edge) above the threshold are eased so 1.2 lands on the edge. The crop is the frame's area nearest or past the edge, at 1:1.
        """
        try Self.page(title: "Gamut compression in front of the stock", intro: intro, body: body, imageWidth: 420)
            .write(to: folder.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print("GAMUT comparison: \(folder.appendingPathComponent("index.html").path)")
    }

    /// Soften through the editor's whole render, as a new edit opens (`unedited`: the default stock
    /// at its Intensity, the edit's decoder), at 0, 50 and 100: full frames and crops, with ΔE2000
    /// against 0 in each crop, all pixels and skin-coloured ones. LIGHTSMITH_SOFTEN_SHEET: the folder.
    func testSoftenSheet() throws {
        guard let folder = ProcessInfo.processInfo.environment["LIGHTSMITH_SOFTEN_SHEET"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("Set LIGHTSMITH_SOFTEN_SHEET to a folder.")
        }
        let photos: [(path: String, crops: [(String, CGRect)])] = [
            ("samples/edits-excluded/DSCF2826.RAF", [("leash", Self.leashCrop), ("faces", Self.facesCrop)]),
            ("samples/DSCF4887.RAF", [("vest", CGRect(x: 0.28, y: 0.18, width: 0.24, height: 0.3)),
                                      ("water", CGRect(x: 0.1, y: 0.65, width: 0.3, height: 0.3))]),
            ("samples/DSCF8111.RAF", [("car", CGRect(x: 0.36, y: 0.45, width: 0.3, height: 0.3)),
                                      ("faces", CGRect(x: 0.4, y: 0.18, width: 0.28, height: 0.24))]),
        ]
        let amounts = [0.0, EditSettings.defaultSoften, 1.0]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var body = ""
        var report = "SOFTEN sheet (ΔE2000 vs 0 in each crop: mean / p99 / max)\n"
        for photo in photos {
            let url = FilmPathProbeTests.repoRoot.appendingPathComponent(photo.path).resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            try Self.prepare(source)
            let base = EditSettings.unedited(source)
            // Decoded once (Soften doesn't change the decode), each picture rendered once.
            let decoded = AutoAdjust.Scene.held(try EditRenderer.decode(source, settings: base, scale: source.scale(forLongEdge: 2200)))
            let pictures = try amounts.map { a -> CIImage in
                var s = base
                s.soften = a
                return AutoAdjust.Scene.held(try EditRenderer.render(source, decoded: decoded, settings: s))
            }
            let e = pictures[0].extent
            body += "<h2>\(name)</h2><table><tr><th></th>" + amounts.map { "<th>Soften \(Int($0 * 100))</th>" }.joined() + "</tr><tr><th>frame</th>"
            for (j, picture) in pictures.enumerated() {
                let file = "\(name)-\(Int(amounts[j] * 100)).jpg"
                try Self.writeJPEG(picture, folder.appendingPathComponent(file))
                body += "<td><img src=\"\(file)\"></td>"
            }
            body += "</tr>"
            for (label, f) in photo.crops {
                let r = f.denormalized(in: e).integral
                let shown = pictures.map { FilmPathProbeTests.displaySRGB($0.cropped(to: r)) }
                let skin = shown[0].indices.filter { Self.isSkin(shown[0][$0]) }
                var line = "  \(name) \(label):"
                body += "<tr><th>\(label)</th>"
                for (j, picture) in pictures.enumerated() {
                    let file = "\(name)-\(label)-\(Int(amounts[j] * 100)).png"
                    try Self.writePNG(picture.cropped(to: r), folder.appendingPathComponent(file))
                    var caption = ""
                    if j > 0 {
                        let errors = Self.deltaE(shown[0], shown[j])
                        let skinP99 = percentile(skin.map { errors[$0] }, 0.99)
                        caption = "ΔE \(Self.stats(errors)) · skin-coloured p99 \(String(format: "%.2f", skinP99))"
                        line += "  \(Int(amounts[j] * 100)): \(Self.stats(errors)) (skin p99 \(String(format: "%.2f", skinP99)))"
                    }
                    body += "<td><img src=\"\(file)\"><p>\(caption)</p></td>"
                }
                body += "</tr>"
                report += line + "\n"
            }
            body += "</table>"
        }
        let intro = """
        The whole render as a new edit opens (default stock and Intensity, the edit's decoder), only Soften changed.
        ΔE2000 against Soften 0 in each crop: mean / p99 / max (about 1 is just visible side by side).
        """
        try Self.page(title: "Soften 0 / 50 / 100", intro: intro, body: body, imageWidth: 440)
            .write(to: folder.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print(report + "SOFTEN sheet: \(folder.appendingPathComponent("index.html").path)")
    }

    /// Distances (as Soften measures them, at the stock's input) inside crops of DSCF2826: the
    /// leash's red pixels and the faces' skin-coloured ones, as percentiles. Where Soften's threshold
    /// can go before it touches skin.
    func testDistancesOfSkinAndLeash() throws {
        let url = FilmPathProbeTests.repoRoot.appendingPathComponent("samples/edits-excluded/DSCF2826.RAF").resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("No DSCF2826.") }
        let source = try EditRenderer.Source(url: url)
        let light = try Self.decodeLinear(source, settings: .unedited(source), scale: source.scale(forLongEdge: 2200))
        let e = light.extent.integral
        /// Distances of the crop's pixels that `keep` takes, read back for the crop alone.
        func distances(_ f: CGRect, _ keep: (SIMD3<Float>) -> Bool) -> [Float] {
            let r = f.denormalized(in: e).integral
            let px = EditRenderer.rgbaFloats(light, bounds: r, colorSpace: EditRenderer.linearSRGB)
            return stride(from: 0, to: px.count, by: 4).compactMap { i in
                let c = SIMD3(px[i], px[i + 1], px[i + 2])
                return c.max() > 0.01 && keep(c) ? ColorSoften.distance(c) : nil
            }.sorted()
        }
        func line(_ name: String, _ d: [Float]) -> String {
            guard !d.isEmpty else { return "  \(name): none" }
            func p(_ q: Double) -> Float { d[min(d.count - 1, Int(Double(d.count) * q))] }
            return String(format: "  %@ (%d px): p50 %.2f  p90 %.2f  p99 %.2f  max %.2f", name, d.count, p(0.5), p(0.9), p(0.99), d.last!)
        }
        let leash = distances(Self.leashCrop) { $0.x > 2 * $0.y && $0.x > 2 * $0.z }
        let skin = distances(Self.facesCrop, Self.isSkin)
        print("SOFTEN distances on DSCF2826 (\(Self.decoderName))\n" + line("leash (red)", leash) + "\n" + line("faces (skin-coloured)", skin))
    }
}
