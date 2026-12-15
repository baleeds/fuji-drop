import CoreImage
@testable import LightsmithKit
import simd
import XCTest

/// The colour editor (`ColorStudio`) on RAFs, for the Stock Refinery's milestone 2
/// (docs/STOCK-REFINERY-PLAN.md): banding, colours pushed outside sRGB, headroom, and what it
/// costs to render. Prints; asserts only that something was measured.
///
/// Photos: LIGHTSMITH_TEST_RAF, LIGHTSMITH_SAMPLES=1 (samples/*.RAF), or LIGHTSMITH_RAF_DIR, with
/// LIGHTSMITH_ONLY=names. LIGHTSMITH_STUDIO_SHEET: a folder for the crops and an index.html.
final class ColorStudioProbeTests: XCTestCase {
    // MARK: Edits

    static func range(_ preset: ColorRange.Preset, _ change: (inout ColorRange) -> Void) -> ColorRange {
        var r = preset.range
        change(&r)
        return r
    }

    static func studio(_ ranges: [ColorRange] = [], _ change: (inout ColorStudio) -> Void = { _ in }) -> ColorStudio {
        var s = ColorStudio()
        s.ranges = ranges
        change(&s)
        return s
    }

    /// The edits measured: each strong, so what goes wrong shows.
    static let variants: [(name: String, studio: ColorStudio)] = [
        ("Blue Sat +50, Light −50", studio([range(.blue) { $0.saturation = 0.5; $0.lightness = -0.5 }])),
        ("Blue Hue +30°", studio([range(.blue) { $0.hueShift = 1 }])),
        ("Skin Hue +20°, Uniformity 100", studio([range(.skin) {
            $0.hueShift = 1 / 3.0; ($0.hueUniformity, $0.saturationUniformity, $0.lightnessUniformity) = (1, 1, 1)
        }])),
        ("Skin Hue Uniformity 100", studio([range(.skin) { $0.hueUniformity = 1 }])),
        ("Skin Sat Uniformity 100", studio([range(.skin) { $0.saturationUniformity = 1 }])),
        ("Skin Light Uniformity 100", studio([range(.skin) { $0.lightnessUniformity = 1 }])),
        ("Every colour Sat +100", studio(ColorRange.Preset.allCases.filter { $0 != .skin }.map { p in range(p) { $0.saturation = 1 } })),
        ("Every colour Light +1 stop", studio(ColorRange.Preset.allCases.filter { $0 != .skin }.map { p in range(p) { $0.lightness = 1 } })),
        ("Density +100", studio { $0.density = 1 }),
        ("Sat vs Sat ×2 at low chroma", studio { $0[.satSat] = ColorCurve(points: [.init(x: 0, y: 1), .init(x: 0.3, y: 1), .init(x: 0.6, y: 0)]) }),
        ("Warp: blues to teal", studio { s in
            for ring in 1...ColorWarp.rings { s.warp[ColorWarp.Node(spoke: 8, ring: ring)] = SIMD3(-0.03, 0.02 * Double(ring), 0) }
        }),
    ]

    /// Everything at once (8 ranges, every curve, warp, Density, Offset): the most it costs.
    static let heaviest: ColorStudio = studio(ColorRange.Preset.allCases.prefix(8).map { p in
        range(p) { $0.saturation = 0.3; $0.lightness = -0.2; $0.hueShift = 0.1; $0.hueUniformity = 0.3 }
    }) { s in
        for kind in ColorCurve.Kind.allCases { s[kind] = ColorCurve(points: [.init(x: 0.2, y: 0.2), .init(x: 0.7, y: -0.2)]) }
        s.warp[ColorWarp.Node(spoke: 3, ring: 2)] = SIMD3(0.02, 0.01, 0.1)
        s.density = 0.4
        s.master = ColorGrading.Wheel(hue: 40, saturation: 0.1)
    }

    // MARK: Pixels

    /// The picture's pixels, linear sRGB (extended), row 0 at the top.
    struct Pixels {
        let width: Int, height: Int
        let rgb: [SIMD3<Float>]

        init(_ image: CIImage) {
            let e = image.extent.integral
            (width, height) = (Int(e.width), Int(e.height))
            var px = [Float](repeating: 0, count: width * height * 4)
            EditRenderer.context.render(image, toBitmap: &px, rowBytes: width * 16, bounds: e, format: .RGBAf,
                                        colorSpace: EditRenderer.linearSRGB)
            rgb = (0..<width * height).map { SIMD3(px[$0 * 4], px[$0 * 4 + 1], px[$0 * 4 + 2]) }
        }

        /// Oklab of each pixel.
        var lab: [SIMD3<Float>] {
            rgb.map { c in
                let l = Oklab.fromLinear(SIMD3(Double(c.x), Double(c.y), Double(c.z)))
                return SIMD3(Float(l.x), Float(l.y), Float(l.z))
            }
        }
    }

    /// A smooth neighbour pair (Oklab distance under `smooth` before the edit) that becomes a step:
    /// over `step` after it and over three times what it was.
    static let smooth: Float = 0.003, step: Float = 0.006

    struct Banding {
        /// Steps per thousand smooth pairs.
        var perMille: Double
        /// The 64-px block with the most steps (x, y from the top left), and how many.
        var worst: (x: Int, y: Int, count: Int)
    }

    static func banding(before: [SIMD3<Float>], after: [SIMD3<Float>], width: Int, height: Int) -> Banding {
        let block = 64, bw = (width + block - 1) / block
        var counts = [Int](repeating: 0, count: bw * ((height + block - 1) / block))
        var (smoothPairs, steps) = (0, 0)
        for y in 0..<height - 1 {
            for x in 0..<width - 1 {
                let i = y * width + x
                for j in [i + 1, i + width] {
                    let b = distance(before[i], before[j])
                    guard b < smooth else { continue }
                    smoothPairs += 1
                    let a = distance(after[i], after[j])
                    if a > step && a > 3 * b {
                        steps += 1
                        counts[(y / block) * bw + x / block] += 1
                    }
                }
            }
        }
        let worst = counts.indices.max { counts[$0] < counts[$1] } ?? 0
        return Banding(perMille: smoothPairs == 0 ? 0 : 1000 * Double(steps) / Double(smoothPairs),
                       worst: ((worst % bw) * block, (worst / bw) * block, counts[worst]))
    }

    struct Gamut {
        /// Per mille of pixels outside sRGB (a channel under 0 or over 1 while under its white).
        var outside: Double
        /// Per mille pushed outside that were inside before.
        var pushed: Double
        /// Of the pixels over white before (max channel > 1), the share still over it, and the
        /// brightest channel before and after.
        var headroomKept: Double, brightestBefore: Float, brightestAfter: Float
    }

    static func gamut(before: [SIMD3<Float>], after: [SIMD3<Float>]) -> Gamut {
        func outside(_ c: SIMD3<Float>) -> Bool { c.min() < -0.002 || (c.max() > 1.002 && c.min() < 0.998) }
        var (out, pushed, over, kept) = (0, 0, 0, 0)
        for (b, a) in zip(before, after) {
            if outside(a) { out += 1; if !outside(b) { pushed += 1 } }
            if b.max() > 1 { over += 1; if a.max() > 1 { kept += 1 } }
        }
        let n = Double(before.count)
        return Gamut(outside: 1000 * Double(out) / n, pushed: 1000 * Double(pushed) / n,
                     headroomKept: over == 0 ? .nan : Double(kept) / Double(over),
                     brightestBefore: before.map { $0.max() }.max() ?? 0, brightestAfter: after.map { $0.max() }.max() ?? 0)
    }

    /// `settings` with `studio` as the photo's, or, when it uses curves or the warp (which a photo
    /// can't), as a refined stock's on the same base.
    static func settings(_ settings: EditSettings, with studio: ColorStudio) -> EditSettings {
        var s = settings
        guard studio.forPhoto != studio else {
            s.colorStudio = studio
            return s
        }
        let version = StockVersion(stock: UUID(), base: settings.stock, baseAmount: settings.stockAmount, studio: studio)
        RefinedStocks.shared.register(version)
        return StockChoice.refined(version.id).applied(to: s)
    }

    // MARK: Banding, gamut, headroom

    /// Each photo at half size, unedited, against each variant: banding, sRGB's edge, headroom,
    /// and how far the picture moved (mean ΔE in Oklab ×100 over the pixels that moved).
    func testBandingGamutHeadroom() throws {
        let urls = try AutoReference.dataRAFs()
        let sheet = ProcessInfo.processInfo.environment["LIGHTSMITH_STUDIO_SHEET"].map { URL(fileURLWithPath: $0) }
        if let sheet { try FileManager.default.createDirectory(at: sheet, withIntermediateDirectories: true) }
        var report = "COLOUR EDITOR ON RAFs (half size; banding ‰ of smooth pairs; outside sRGB ‰ of pixels)\n"
        var totals = [String: [Double]]()
        var html = ""
        for url in urls {
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            let settings = EditSettings.unedited(source)
            let decoded = try GamutProbeTests.decodeLinear(source, settings: settings, scale: 0.5)
            let baseImage = EditRenderer.finish(decoded, settings: settings)
            let base = Pixels(baseImage)
            let baseLab = base.lab
            let baseGamut = Self.gamut(before: base.rgb, after: base.rgb)
            report += String(format: "\n%@ %d×%d  unedited: outside sRGB %.1f‰, over white %.1f‰ (brightest %.2f)\n",
                             name, base.width, base.height, baseGamut.outside,
                             1000 * Double(base.rgb.filter { $0.max() > 1 }.count) / Double(base.rgb.count), baseGamut.brightestBefore)
            report += "  " + "edit".padding(toLength: 32, withPad: " ", startingAt: 0)
                + "  bands‰  worst blk  outside‰ pushed‰  headroom kept  brightest  moved ΔE\n"
            var row = "<tr><th>\(name)</th>"
            for (label, studio) in Self.variants {
                let s = Self.settings(settings, with: studio)
                let image = EditRenderer.finish(decoded, settings: s)
                let after = Pixels(image)
                let lab = after.lab
                let band = Self.banding(before: baseLab, after: lab, width: base.width, height: base.height)
                let g = Self.gamut(before: base.rgb, after: after.rgb)
                let moved = zip(baseLab, lab).map { distance($0, $1) }.filter { $0 > 0.005 }
                let movedMean = moved.isEmpty ? 0 : 100 * Double(moved.reduce(0, +)) / Double(moved.count)
                report += "  " + label.padding(toLength: 32, withPad: " ", startingAt: 0)
                    + String(format: "  %6.2f  %9d  %8.1f %7.1f  %13@  %4.2f→%4.2f  %5.1f (%.0f%%)\n",
                             band.perMille, band.worst.count, g.outside, g.pushed,
                             g.headroomKept.isNaN ? "—" : String(format: "%.0f%%", 100 * g.headroomKept),
                             g.brightestBefore, g.brightestAfter, movedMean, 100 * Double(moved.count) / Double(lab.count))
                totals[label, default: []].append(band.perMille)
                if let sheet {
                    // The worst block's neighbourhood, 2× with no smoothing, before and after.
                    let size = 192
                    let x = min(max(band.worst.x + 32 - size / 2, 0), base.width - size)
                    let yTop = min(max(band.worst.y + 32 - size / 2, 0), base.height - size)
                    let e = baseImage.extent
                    let rect = CGRect(x: e.minX + CGFloat(x), y: e.maxY - CGFloat(yTop + size), width: CGFloat(size), height: CGFloat(size))
                    let file = "\(name)-\(Self.variants.firstIndex { $0.name == label }!)"
                    for (suffix, picture) in [("a", baseImage), ("b", image)] {
                        let crop = picture.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                            .samplingNearest().transformed(by: CGAffineTransform(scaleX: 2, y: 2))
                        try GamutProbeTests.writePNG(crop, sheet.appendingPathComponent("\(file)\(suffix).png"))
                    }
                    row += "<td><img src=\"\(file)a.png\"><img src=\"\(file)b.png\"><br>"
                        + String(format: "%.2f‰", band.perMille) + "</td>"
                }
            }
            html += row + "</tr>"
            if let sheet {
                let thumb = baseImage.transformed(by: CGAffineTransform(scaleX: 900 / baseImage.extent.width, y: 900 / baseImage.extent.width))
                try GamutProbeTests.writeJPEG(thumb, sheet.appendingPathComponent("\(name).jpg"))
            }
        }
        report += "\nBANDING, median / max ‰ over \(urls.count) photos\n"
        for (label, _) in Self.variants {
            let v = totals[label] ?? []
            report += "  " + label.padding(toLength: 32, withPad: " ", startingAt: 0)
                + String(format: "  %.2f / %.2f\n", FilmPathProbeTests.median(v), v.max() ?? 0)
        }
        if let sheet {
            let head = "<tr><th></th>" + Self.variants.map { "<th>\(AutoReference.esc($0.name))</th>" }.joined() + "</tr>"
            try GamutProbeTests.page(title: "Colour editor on RAFs: banding", intro:
                "Each cell: the 192 px around the 64 px block with the most new steps, unedited then edited, 2× without smoothing.",
                body: "<table>\(head)\(html)</table>", imageWidth: 192)
                .write(to: sheet.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
            report += "\nSHEET: \(sheet.appendingPathComponent("index.html").path)\n"
        }
        print(report)
        XCTAssertFalse(totals.isEmpty)
    }

    // MARK: Render cost

    /// What the editor adds to a render, on the full-size frame and the zoomed area, exact and
    /// interactive: none, one range, the heaviest photo edit, and a refined stock under it.
    func testRenderCost() throws {
        let p = try RenderCostProbeTests.Photo()
        let stock = StockVersion(stock: UUID(), base: "classic", baseAmount: 0.8, studio: Self.heaviest)
        RefinedStocks.shared.register(stock)
        var none = p.settings
        none.colorStudio = ColorStudio()
        let edits: [(String, EditSettings)] = [
            ("no colour editor", none),
            ("one range", { var s = none; s.colorStudio = Self.variants[0].studio; return s }()),
            ("heaviest photo edit (8 ranges, Density, Offset)", { var s = none; s.colorStudio = Self.heaviest; return s }()),
            ("stock with curves + warp, heaviest photo edit", { var s = StockChoice.refined(stock.id).applied(to: none); s.colorStudio = Self.heaviest; return s }()),
            ("no colour editor, again (the noise)", none),
        ]
        var report = "COLOUR EDITOR RENDER COST \(p.source.url.lastPathComponent), ms (median of 3)\n"
            + String(format: "frame %.0f×%.0f; area %.0f×%.0f\n", p.extent.width, p.extent.height, p.area.width, p.area.height)
        for (label, rect) in [("whole frame", p.extent), ("area", p.area)] {
            report += "\n\(label)        exact   interactive\n"
            var first: (Double, Double)?
            for (name, s) in edits {
                let exact = RenderCostProbeTests.time(rect) { p.finish(s, masks: p.masks) }
                let fast = RenderCostProbeTests.time(rect) { EditRenderer.interactive { p.finish(s, masks: p.masks) } }
                let added = first.map { String(format: "   (+%.0f, +%.0f)", exact - $0.0, fast - $0.1) } ?? ""
                first = first ?? (exact, fast)
                report += "  " + name.padding(toLength: 38, withPad: " ", startingAt: 0) + String(format: "%6.0f  %8.0f", exact, fast) + added + "\n"
            }
        }
        print(report)
    }
}
