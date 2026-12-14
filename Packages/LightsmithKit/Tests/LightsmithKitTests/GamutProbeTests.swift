import CoreImage
import ImageIO
@testable import LightsmithKit
import simd
import XCTest

/// How much of each photo's light is outside sRGB where a film stock reads it (a measurement for a
/// decision on gamut compression; prints, asserts only that something was measured). Every stock's
/// input is per-channel log of linear sRGB, so a negative channel goes in at the floor (−8 stops):
/// out-of-sRGB colours are clamped to sRGB's edge before the film sees them.
///
/// Light as the stock gets it with no edits: `decodeLinear` at the film start exposure with tuned
/// noise reduction, at about 1500 px on the long edge. Pixels darker than 5 stops under the
/// stock's mid-grey (max channel) are left out: there a negative channel is noise around black.
///
/// Per pixel, ACES Reference Gamut Compression's distance: `(max − c) / max` for each channel c,
/// the largest of the three. 1 is sRGB's edge; over 1 the colour is outside it. ACES compresses
/// from about 0.8 (the "near" band is what a compressor at that threshold would also touch).
///
/// LIGHTSMITH_SAMPLES=1: samples/*.RAF; LIGHTSMITH_TEST_RAF: one more file. With
/// LIGHTSMITH_GAMUT_MAPS set to a folder, writes a map per photo there: out of gamut red (brighter
/// the further out), near the edge dark blue, the rest the photo in grey.
final class GamutProbeTests: XCTestCase {
    /// The decoder the probes use: an edit's default (LibRaw for an X-Trans RAF), or Apple's with
    /// LIGHTSMITH_GAMUT_DECODER=apple.
    static let decoder: EditSettings.RAWDecoder? =
        ProcessInfo.processInfo.environment["LIGHTSMITH_GAMUT_DECODER"] == "apple" ? .apple : nil
    static var decoderName: String { decoder == .apple ? "Apple decode" : "edit's default decoder (LibRaw for RAFs)" }

    /// The film engine's decode as the editor makes it, its LibRaw backing made first if it needs one.
    static func decodeLinear(_ source: EditRenderer.Source, settings: EditSettings, scale: Double) throws -> CIImage {
        var s = settings
        s.rawDecoder = decoder
        if LibRawBacking.needsPreparing(source.url, s) { _ = try LibRawBacking.prepare(source.url) }
        return try EditRenderer.decodeLinear(source, settings: s, scale: scale)
    }

    func testOutOfGamutLightAtStockInput() throws {
        let urls = FilmPathProbeTests.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.") }
        let maps = ProcessInfo.processInfo.environment["LIGHTSMITH_GAMUT_MAPS"].map { URL(fileURLWithPath: $0) }
        let middleGrey = StockLibrary.standard?.header.input.middleGrey ?? 0.18
        let floor = Float(middleGrey * pow(2, -5))

        var report = "[\(Self.decoderName)] " + "GAMUT at the stock's input (% of visible pixels; distance: ACES RGC, 1 = sRGB edge)\n"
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

            var visible = 0, near = 0, out = 0, out12 = 0, out15 = 0
            var negative = SIMD3<Int>(repeating: 0)
            var distances: [Float] = []
            var map = maps == nil ? [UInt8]() : [UInt8](repeating: 0, count: n * 4)
            for i in 0..<n {
                let c = SIMD3(px[i * 4], px[i * 4 + 1], px[i * 4 + 2])
                let m = c.max()
                var colour: SIMD3<Float>
                let grey = Float(min(max(SRGB.encode(Double(max(SRGB.luma(Double(c.x), Double(c.y), Double(c.z)), 0))), 0), 1)) * 0.6
                colour = SIMD3(repeating: grey)
                if m >= floor {
                    visible += 1
                    let d = ((SIMD3(repeating: m) - c) / m).max()
                    distances.append(d)
                    if d > 1 {
                        out += 1
                        if d > 1.2 { out12 += 1 }
                        if d > 1.5 { out15 += 1 }
                        if c.x < 0 { negative.x += 1 }
                        if c.y < 0 { negative.y += 1 }
                        if c.z < 0 { negative.z += 1 }
                        colour = SIMD3(0.5 + 0.5 * min((d - 1) / 0.5, 1), 0, 0)
                    } else if d > 0.8 {
                        near += 1
                        colour = SIMD3(0, 0, 0.45)
                    }
                }
                if maps != nil {
                    let j = i * 4
                    map[j] = UInt8(colour.x * 255); map[j + 1] = UInt8(colour.y * 255); map[j + 2] = UInt8(colour.z * 255); map[j + 3] = 255
                }
            }
            guard visible > 0 else { continue }
            measured += 1
            distances.sort()
            let worst = distances[min(distances.count - 1, Int(Double(distances.count) * 0.999))]
            func pct(_ k: Int) -> Double { 100 * Double(k) / Double(visible) }
            func share(_ k: Int) -> Int { out == 0 ? 0 : Int((100 * Double(k) / Double(out)).rounded()) }
            report += String(format: "    %@  %5.1f%% |   %6.2f   | %6.3f | %6.3f | %6.3f | %5.2f       | %d/%d/%d %%\n",
                             url.lastPathComponent.padding(toLength: 13, withPad: " ", startingAt: 0),
                             100 * Double(visible) / Double(n), pct(near), pct(out), pct(out12), pct(out15), worst,
                             share(negative.x), share(negative.y), share(negative.z))

            if let maps {
                try FileManager.default.createDirectory(at: maps, withIntermediateDirectories: true)
                let w = Int(e.width), h = Int(e.height)
                let data = Data(map) as CFData
                guard let provider = CGDataProvider(data: data),
                      let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                       space: SRGB.space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                      let dest = CGImageDestinationCreateWithURL(maps.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".png") as CFURL,
                                                                 "public.png" as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(dest, cg, nil)
                CGImageDestinationFinalize(dest)
            }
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
            let maxes = linear.rgb.map { $0.max() }.sorted()
            let floor = maxes[Int(Double(maxes.count) * 0.99)] / 128
            var near = 0, out = 0, out12 = 0, out15 = 0
            var distances: [Float] = []
            for (k, c) in linear.rgb.enumerated() where !linear.clipped[k] {
                let m = c.max()
                guard m >= floor else { continue }
                let d = ((SIMD3(repeating: m) - c) / m).max()
                distances.append(d)
                if d > 1 { out += 1; if d > 1.2 { out12 += 1 }; if d > 1.5 { out15 += 1 } } else if d > 0.8 { near += 1 }
            }
            guard !distances.isEmpty else { continue }
            measured += 1
            distances.sort()
            let worst = distances[min(distances.count - 1, Int(Double(distances.count) * 0.999))]
            func pct(_ k: Int) -> Double { 100 * Double(k) / Double(distances.count) }
            report += String(format: "    %@    %6.2f   | %6.3f | %6.3f | %6.3f | %5.2f\n",
                             url.lastPathComponent.padding(toLength: 13, withPad: " ", startingAt: 0),
                             pct(near), pct(out), pct(out12), pct(out15), worst)
        }
        print(report)
        XCTAssertGreaterThan(measured, 0)
    }
    /// ACES Reference Gamut Compression's curve, in linear sRGB: each channel's distance from the
    /// achromatic (max channel) kept below `threshold`, compressed above it so `limit` lands on
    /// sRGB's edge (1), `power` its shape.
    struct GamutCompression {
        let name: String
        let threshold: Float
        let limit: Float
        let power: Float = 1.2

        func compress(_ c: SIMD3<Float>) -> SIMD3<Float> {
            let a = c.max()
            guard a > 1e-6 else { return c }
            let t = threshold, p = power
            let scale = (limit - t) / pow(pow((1 - t) / (limit - t), -p) - 1, 1 / p)
            func one(_ v: Float) -> Float {
                let d = (a - v) / a
                guard d > t else { return v }
                let x = (d - t) / scale
                let dc = t + scale * x / pow(1 + pow(x, p), 1 / p)
                return a - dc * a
            }
            return SIMD3(one(c.x), one(c.y), one(c.z))
        }

        func apply(_ light: CIImage) -> CIImage {
            let e = light.extent.integral
            var px = EditRenderer.rgbaFloats(light, bounds: e, colorSpace: EditRenderer.linearSRGB)
            for i in stride(from: 0, to: px.count, by: 4) {
                let c = compress(SIMD3(px[i], px[i + 1], px[i + 2]))
                (px[i], px[i + 1], px[i + 2]) = (c.x, c.y, c.z)
            }
            let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
            return CIImage(bitmapData: data, bytesPerRow: Int(e.width) * 16, size: e.size, format: .RGBAf,
                           colorSpace: EditRenderer.linearSRGB).transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
        }
    }

    /// Before/after pictures for gamut compression in front of the stock: chosen samples through
    /// Standard and Ultramax 400, with no compression, ACES-style (from 0.8) and tight (from 0.95),
    /// as JPEGs plus a crop of each frame's most out-of-gamut area, and an index.html to look at
    /// them side by side. LIGHTSMITH_GAMUT_COMPARE: the folder to write to. The stocks' tables
    /// only (no grain, halation or edits), at the film start exposure.
    func testGamutCompressionComparison() throws {
        guard let folder = ProcessInfo.processInfo.environment["LIGHTSMITH_GAMUT_COMPARE"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("Set LIGHTSMITH_GAMUT_COMPARE to a folder.")
        }
        let names = ["DSCF8111", "DSCF4887", "DSCF1168", "9228767335", "DSCF5563", "DSCF7905", "DSCF5700"]
        let chosen = FilmPathProbeTests.rafs(in: "samples").filter { names.contains($0.deletingPathExtension().lastPathComponent) }
            .sorted { names.firstIndex(of: $0.deletingPathExtension().lastPathComponent)! < names.firstIndex(of: $1.deletingPathExtension().lastPathComponent)! }
        let extra = ProcessInfo.processInfo.environment["LIGHTSMITH_TEST_RAF"].map { [URL(fileURLWithPath: $0)] } ?? []
        let urls = extra + chosen
        guard !urls.isEmpty else { throw XCTSkip("No samples/ RAFs.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stocks = try ["standard", "ultramax400"].map { try XCTUnwrap(StockLibrary.stock($0), $0) }
        let variants: [GamutCompression?] = [nil, GamutCompression(name: "ACES-style (0.8 → 1.2)", threshold: 0.8, limit: 1.2),
                                             GamutCompression(name: "Tight (0.95 → 1.2)", threshold: 0.95, limit: 1.2)]
        let variantNames = variants.map { $0?.name ?? "None" }
        let crop = 420.0
        var html = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Gamut compression before/after</title><style>
        body{font:14px -apple-system,sans-serif;background:#1c1c1e;color:#ddd;margin:24px}
        h2{margin:40px 0 4px}p{color:#999;margin:4px 0 12px}
        table{border-collapse:collapse}td,th{padding:4px;vertical-align:top;text-align:left;font-weight:normal}
        th{color:#aaa}img.full{width:420px;display:block}img.crop{width:420px;display:block;image-rendering:pixelated}
        </style></head><body><h1>Gamut compression in front of the stock (\(Self.decoderName))</h1>
        <p>Each photo with no edits at the film start exposure, through the stock's table only (no grain, halation or edits).
        Compression is ACES Reference Gamut Compression's curve in linear sRGB: distances from the max channel (1 = sRGB's edge)
        above the threshold are eased so 1.2 lands on the edge. The crop is the frame's most out-of-gamut area, at 1:1.</p>
        """
        for url in urls {
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            var s = EditSettings()
            s.baseExposure = source.filmBaseExposure
            s.noise = source.tunedNoise
            let light = try Self.decodeLinear(source, settings: s, scale: source.scale(forLongEdge: 2000))
            let e = light.extent.integral

            // The crop: the window with the most light near or past sRGB's edge (distance over 0.8, squared).
            let px = EditRenderer.rgbaFloats(light, bounds: e, colorSpace: EditRenderer.linearSRGB)
            let w = Int(e.width), h = Int(e.height), cell = 20
            let gw = w / cell, gh = h / cell
            var grid = [Float](repeating: 0, count: gw * gh)
            var outCount = 0
            for y in 0..<gh * cell { for x in 0..<gw * cell {
                let i = (y * w + x) * 4
                let c = SIMD3(px[i], px[i + 1], px[i + 2]), m = c.max()
                guard m > 0.006 else { continue }
                let d = ((SIMD3(repeating: m) - c) / m).max()
                if d > 1 { outCount += 1 }
                if d > 0.8 { grid[(y / cell) * gw + x / cell] += (d - 0.8) * (d - 0.8) }
            } }
            let k = Int(crop) / cell
            var best = (score: Float(-1), x: 0, y: 0)
            for gy in 0...(gh - k) { for gx in 0...(gw - k) {
                var sum: Float = 0
                for yy in gy..<gy + k { for xx in gx..<gx + k { sum += grid[yy * gw + xx] } }
                if sum > best.score { best = (sum, gx, gy) }
            } }
            // Rows of rgbaFloats run top down; Core Image's y runs bottom up.
            let cropRect = CGRect(x: e.minX + Double(best.x * cell), y: e.maxY - Double(best.y * cell) - crop, width: crop, height: crop)

            html += "<h2>\(name)</h2><p>\(String(format: "%.2f", 100 * Double(outCount) / Double(w * h)))% of pixels outside sRGB at the stock's input</p><table>"
            html += "<tr><th></th>" + variantNames.map { "<th>\($0)</th>" }.joined() + "</tr>"
            let inputs = variants.map { $0?.apply(light) ?? light }
            var differences = "<p>ΔE2000 against None (display sRGB, mean / p99 / max)</p><table><tr><th></th>"
                + variantNames.dropFirst().map { "<th>\($0)</th>" }.joined() + "</tr>"
            for stock in stocks {
                var fulls = "<tr><th>\(stock.name)</th>", crops = "<tr><th>\(stock.name)<br>crop</th>"
                var reference: [SIMD3<Float>] = []
                differences += "<tr><th>\(stock.name)</th>"
                for (j, input) in inputs.enumerated() {
                    let picture = stock.render(input, exposure: s.baseExposure).cropped(to: e)
                    let shown = FilmPathProbeTests.displaySRGB(picture.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25)))
                    if j == 0 { reference = shown } else {
                        let errors = zip(reference, shown).map { Float(ColourMaths.deltaE2000($0, $1)) }.sorted()
                        let mean = errors.reduce(0, +) / Float(errors.count)
                        differences += String(format: "<td>%.2f / %.2f / %.2f</td>", mean,
                                              errors[Int(Float(errors.count) * 0.99)], errors.last ?? 0)
                        print(String(format: "GAMUT %@ %@ %@: ΔE mean %.2f p99 %.2f max %.2f", name, stock.id, variantNames[j], mean,
                                     errors[Int(Float(errors.count) * 0.99)], errors.last ?? 0))
                    }
                    let base = "\(name)-\(stock.id)-\(j)"
                    try EditRenderer.context.writeJPEGRepresentation(of: picture.clampedToExtent().cropped(to: e), to: folder.appendingPathComponent(base + ".jpg"),
                                                                     colorSpace: SRGB.space, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
                    try EditRenderer.context.writePNGRepresentation(of: picture.cropped(to: cropRect), to: folder.appendingPathComponent(base + "-crop.png"),
                                                                    format: .RGBA8, colorSpace: SRGB.space)
                    fulls += "<td><img class=full src=\"\(base).jpg\" title=\"\(variantNames[j])\"></td>"
                    crops += "<td><img class=crop src=\"\(base)-crop.png\" title=\"\(variantNames[j])\"></td>"
                }
                html += fulls + "</tr>" + crops + "</tr>"
                differences += "</tr>"
            }
            html += "</table>" + differences + "</table>"
        }
        html += "</body></html>"
        try html.write(to: folder.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print("GAMUT comparison: \(folder.appendingPathComponent("index.html").path)")
    }
    /// Soften through the editor's whole render, as a new edit opens (`unedited`: the default stock
    /// at its Intensity, the edit's decoder), at 0, 50 and 100: full frames and crops, with ΔE2000
    /// against 0 in each crop. Crops are fractions of the frame from the top left; the first is
    /// DSCF2826's leash, the second its faces. LIGHTSMITH_SOFTEN_SHEET: the folder to write to.
    func testSoftenSheet() throws {
        guard let folder = ProcessInfo.processInfo.environment["LIGHTSMITH_SOFTEN_SHEET"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("Set LIGHTSMITH_SOFTEN_SHEET to a folder.")
        }
        let photos: [(path: String, crops: [(String, CGRect)])] = [
            ("samples/edits-excluded/DSCF2826.RAF", [("leash", CGRect(x: 0.44, y: 0.52, width: 0.2, height: 0.2)),
                                                     ("faces", CGRect(x: 0.29, y: 0.13, width: 0.28, height: 0.24))]),
            ("samples/DSCF4887.RAF", [("vest", CGRect(x: 0.28, y: 0.18, width: 0.24, height: 0.3)),
                                      ("water", CGRect(x: 0.1, y: 0.65, width: 0.3, height: 0.3))]),
            ("samples/DSCF8111.RAF", [("car", CGRect(x: 0.36, y: 0.45, width: 0.3, height: 0.3)),
                                      ("faces", CGRect(x: 0.4, y: 0.18, width: 0.28, height: 0.24))]),
        ]
        let amounts = [0.0, EditSettings.defaultSoften, 1.0]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var html = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Soften 0 / 50 / 100</title><style>
        body{font:14px -apple-system,sans-serif;background:#1c1c1e;color:#ddd;margin:24px}
        h2{margin:36px 0 4px}p{color:#999;margin:4px 0 12px}td,th{padding:4px;vertical-align:top;text-align:left;font-weight:normal}
        th{color:#aaa}img{width:440px;display:block}
        </style></head><body><h1>Soften 0 / 50 / 100</h1>
        <p>The whole render as a new edit opens (default stock and Intensity, the edit's decoder), only Soften changed.
        ΔE2000 against Soften 0 in each crop: mean / p99 / max (about 1 is just visible side by side).</p>
        """
        var report = "SOFTEN sheet (ΔE2000 vs 0 in each crop: mean / p99 / max)\n"
        for photo in photos {
            let url = FilmPathProbeTests.repoRoot.appendingPathComponent(photo.path).resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            let base = EditSettings.unedited(source)
            if LibRawBacking.needsPreparing(source.url, base) { _ = try LibRawBacking.prepare(source.url) }
            let scale = source.scale(forLongEdge: 2200)
            html += "<h2>\(name)</h2><table><tr><th></th>" + amounts.map { "<th>Soften \(Int($0 * 100))</th>" }.joined() + "</tr>"
            var pictures: [CIImage] = []
            for a in amounts {
                var s = base
                s.soften = a
                pictures.append(try EditRenderer.render(source, settings: s, scale: scale))
            }
            let e = pictures[0].extent
            var row = "<tr><th>frame</th>"
            for (j, picture) in pictures.enumerated() {
                let file = "\(name)-\(Int(amounts[j] * 100)).jpg"
                try EditRenderer.context.writeJPEGRepresentation(of: picture, to: folder.appendingPathComponent(file), colorSpace: SRGB.space,
                                                                 options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
                row += "<td><img src=\"\(file)\"></td>"
            }
            html += row + "</tr>"
            for (label, f) in photo.crops {
                // Fractions from the top left; Core Image's y runs up.
                let r = CGRect(x: e.minX + f.minX * e.width, y: e.maxY - f.maxY * e.height, width: f.width * e.width, height: f.height * e.height).integral
                let shown = pictures.map { FilmPathProbeTests.displaySRGB($0.cropped(to: r)) }
                row = "<tr><th>\(label)</th>"
                var line = "  \(name) \(label):"
                for (j, picture) in pictures.enumerated() {
                    let file = "\(name)-\(label)-\(Int(amounts[j] * 100)).png"
                    try EditRenderer.context.writePNGRepresentation(of: picture.cropped(to: r), to: folder.appendingPathComponent(file),
                                                                    format: .RGBA8, colorSpace: SRGB.space)
                    var caption = ""
                    if j > 0 {
                        let errors = zip(shown[0], shown[j]).map { Float(ColourMaths.deltaE2000($0, $1)) }.sorted()
                        let mean = errors.reduce(0, +) / Float(errors.count), p99 = errors[Int(Float(errors.count) * 0.99)]
                        // Skin-coloured pixels alone (R > G > B, warm): where Soften must leave faces be.
                        let skin = zip(shown[0], shown[j]).filter { $0.0.x > $0.0.y && $0.0.y > $0.0.z && $0.0.x > 1.15 * $0.0.z }
                            .map { Float(ColourMaths.deltaE2000($0.0, $0.1)) }.sorted()
                        let skinP99 = skin.isEmpty ? 0 : skin[Int(Float(skin.count) * 0.99)]
                        caption = String(format: "ΔE %.2f / %.2f / %.2f · skin-coloured p99 %.2f", mean, p99, errors.last ?? 0, skinP99)
                        line += String(format: "  %d: %.2f / %.2f / %.2f (skin p99 %.2f)", Int(amounts[j] * 100), mean, p99, errors.last ?? 0, skinP99)
                    }
                    row += "<td><img src=\"\(file)\"><p>\(caption)</p></td>"
                }
                html += row + "</tr>"
                report += line + "\n"
            }
            html += "</table>"
        }
        html += "</body></html>"
        try html.write(to: folder.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print(report + "SOFTEN sheet: \(folder.appendingPathComponent("index.html").path)")
    }
    /// Distances (as Soften measures them, at the stock's input) inside crops of DSCF2826: the
    /// leash's red pixels and the faces' skin-coloured ones (R > G > B), as percentiles. Where
    /// Soften's threshold can go before it touches skin.
    func testDistancesOfSkinAndLeash() throws {
        let url = FilmPathProbeTests.repoRoot.appendingPathComponent("samples/edits-excluded/DSCF2826.RAF").resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("No DSCF2826.") }
        let source = try EditRenderer.Source(url: url)
        let light = try Self.decodeLinear(source, settings: .unedited(source), scale: source.scale(forLongEdge: 2200))
        let e = light.extent.integral
        let px = EditRenderer.rgbaFloats(light, bounds: e, colorSpace: EditRenderer.linearSRGB)
        let w = Int(e.width), h = Int(e.height)
        func distances(_ f: CGRect, _ keep: (SIMD3<Float>) -> Bool) -> [Float] {
            var out: [Float] = []
            for y in Int(f.minY * Double(h))..<Int(f.maxY * Double(h)) {
                for x in Int(f.minX * Double(w))..<Int(f.maxX * Double(w)) {
                    let i = (y * w + x) * 4
                    let c = SIMD3(px[i], px[i + 1], px[i + 2]), m = c.max()
                    guard m > 0.01, keep(c) else { continue }
                    out.append(((SIMD3(repeating: m) - c) / m).max())
                }
            }
            return out.sorted()
        }
        func line(_ name: String, _ d: [Float]) -> String {
            guard !d.isEmpty else { return "  \(name): none" }
            func p(_ q: Double) -> Float { d[min(d.count - 1, Int(Double(d.count) * q))] }
            return String(format: "  %@ (%d px): p50 %.2f  p90 %.2f  p99 %.2f  max %.2f", name, d.count, p(0.5), p(0.9), p(0.99), d.last!)
        }
        let leash = distances(CGRect(x: 0.44, y: 0.52, width: 0.2, height: 0.2)) { $0.x > 2 * $0.y && $0.x > 2 * $0.z }
        let skin = distances(CGRect(x: 0.29, y: 0.13, width: 0.28, height: 0.24)) { $0.x > $0.y && $0.y > $0.z && $0.x > 1.15 * $0.z }
        print("SOFTEN distances on DSCF2826 (\(Self.decoderName))\n" + line("leash (red)", leash) + "\n" + line("faces (skin-coloured)", skin))
    }
}
