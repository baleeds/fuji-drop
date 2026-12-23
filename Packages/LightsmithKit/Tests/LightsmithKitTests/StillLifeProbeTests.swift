import CoreImage
import Foundation
import XCTest
@testable import LightsmithKit

/// One indoor still life (Dec 20) shot on the iPhone and the X-T1 from the same spot, under one
/// lamp, a grey card left of the laptop, +0 EV on centre-weighted metering: the iPhone's picture
/// beside Auto's, Auto with Highlights at 0 and Auto ⅓ EV brighter (the iPhone was brighter at
/// the top). The white balance picked on the card is printed: here the camera's tint was right.
/// Regions measured in each (L*a*b*); the frames aren't aligned, so each box is placed by hand.
/// Into `build/still-life/index.html`. Needs LIGHTSMITH_SAMPLES=1:
///
///     LIGHTSMITH_GREYCARD_DIR=~/Pictures/grey-card tools/auto-tests.sh StillLifeProbeTests
final class StillLifeProbeTests: XCTestCase {
    /// Normalised, top-left origin: (X-T1 box, iPhone box).
    static let regions: [(String, CGRect, CGRect)] = [
        ("grey card", CGRect(x: 0.400, y: 0.751, width: 0.025, height: 0.024), CGRect(x: 0.382, y: 0.724, width: 0.024, height: 0.028)),
        ("wall", CGRect(x: 0.33, y: 0.29, width: 0.06, height: 0.06), CGRect(x: 0.34, y: 0.29, width: 0.06, height: 0.06)),
        ("desk", CGRect(x: 0.90, y: 0.88, width: 0.04, height: 0.03), CGRect(x: 0.88, y: 0.845, width: 0.05, height: 0.025)),
    ]

    func testStillLife() throws {
        guard let dir = ProcessInfo.processInfo.environment["LIGHTSMITH_GREYCARD_DIR"] else { throw XCTSkip("Set LIGHTSMITH_GREYCARD_DIR.") }
        let folder = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let raf = folder.appendingPathComponent("DSCF3856.RAF"), heic = folder.appendingPathComponent("IMG_3340.HEIC")
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/still-life", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let source = try EditRenderer.Source(url: raf)
        let masks = try EditMasks.measure(source)
        let auto = try AutoAdjust.solve(source, settings: .unedited(source)).withRegions(masks)
        let card = Self.regions[0].1
        var neutral = EditSettings.neutralStart(source)
        neutral.stock = StockLibrary.standardID
        let picked = try XCTUnwrap(EditRenderer.neutralWhiteBalance(source, at: CGPoint(x: card.midX, y: card.midY), settings: neutral))
        var noPull = auto.settings
        noPull.highlights = 0
        var brighter = auto.settings
        brighter.exposure += 1.0 / 3
        let scale = source.scale(forLongEdge: 1600)
        func render(_ s: EditSettings) throws -> CIImage {
            let analysis = EditAnalysis.isNeeded(for: s) ? try EditAnalysis.analyze(source, settings: s) : nil
            return try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
        }
        let phone = try XCTUnwrap(CIImage(contentsOf: heic, options: [.applyOrientationProperty: true]))
        let k = 1600 / max(phone.extent.width, phone.extent.height)
        let pictures: [(String, String, CIImage, Bool)] = [
            ("iphone", "iPhone", phone.transformed(by: CGAffineTransform(scaleX: k, y: k)), false),
            ("auto", String(format: "Auto (%@, %.0f K, tint %+.0f)", auto.settings.stock, source.temperature(of: auto.settings),
                            source.tint(of: auto.settings)), try render(auto.settings), true),
            ("auto-highlights", String(format: "Auto, Highlights 0 (Auto set %+.2f)", auto.settings.highlights), try render(noPull), true),
            ("auto-brighter", String(format: "Auto +⅓ EV (exposure %+.2f)", brighter.exposure), try render(brighter), true),
        ]
        var rows = "", printed: [String] = []
        for (file, title, image, isXT1) in pictures {
            let moved = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(moved, from: moved.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
            try AutoSheetTests.write(cg, to: out.appendingPathComponent("\(file).jpg"))
            var cells = ""
            for (name, xt1, iphone) in Self.regions {
                let l = GreyCardProbeTests.lab(moved, isXT1 ? xt1 : iphone)
                cells += String(format: "<td>%.0f / %+.1f / %+.1f</td>", l.x, l.y, l.z)
                printed.append(String(format: "STILL %-10@ %-10@ L* %5.1f a* %+5.2f b* %+5.2f", file as NSString, name as NSString, l.x, l.y, l.z))
            }
            let lumas = GreyCardProbeTests.lumas(moved)
            cells += String(format: "<td>%.0f · %.0f · %.0f</td>", lumas[0], lumas[1], lumas[2])
            printed.append(String(format: "STILL %-10@ luma p5 %.0f p50 %.0f p95 %.0f", file as NSString, lumas[0], lumas[1], lumas[2]))
            rows += "<tr><td>\(AutoReference.esc(title))</td>\(cells)</tr>"
        }
        let figures = pictures.map { "<figure><img src=\"\($0.0).jpg\"><figcaption>\(AutoReference.esc($0.1))</figcaption></figure>" }.joined()
        let style = "<style>figure{margin:0 0 16px}img{width:100%}td,th{padding:4px 10px;text-align:left}</style>"
        let table = "<table><tr><th></th>" + Self.regions.map { "<th>\($0.0): L* / a* / b*</th>" }.joined()
            + "<th>luma 5th · 50th · 95th (framing differs)</th></tr>\(rows)</table>"
        try AutoReference.page(title: "Still life: iPhone and Auto", body: style + table + figures)
            .write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print(printed.joined(separator: "\n"))
        print(auto.notes.joined(separator: "\n"))
        print(String(format: "STILL picked on the card: %.0f K, tint %+.1f; Auto %.0f K, tint %+.1f; as shot %.0f K, %+.1f", picked.temperature, picked.tint,
                     source.temperature(of: auto.settings), source.tint(of: auto.settings), source.asShotTemperature, source.asShotTint))
    }
}

extension StillLifeProbeTests {
    /// Auto on the X-T1's still life at full size, on its stock and on Neutral, into
    /// LIGHTSMITH_GREYCARD_DIR beside it; LIGHTSMITH_EXPORT (paths, comma-separated) for others.
    func testExportAuto() throws {
        guard let dir = ProcessInfo.processInfo.environment["LIGHTSMITH_GREYCARD_DIR"] else { throw XCTSkip("Set LIGHTSMITH_GREYCARD_DIR.") }
        let folder = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let files = ProcessInfo.processInfo.environment["LIGHTSMITH_EXPORT"].map { $0.split(separator: ",").map { URL(fileURLWithPath: String($0)) } }
            ?? [folder.appendingPathComponent("DSCF3856.RAF")]
        for file in files { try exportAuto(file, into: folder) }
    }

    /// Auto on `file` at full size, on its stock and on Neutral, as `<name>-auto.jpg` and
    /// `<name>-auto-neutral.jpg` in `folder`.
    func exportAuto(_ file: URL, into folder: URL) throws {
        let source = try EditRenderer.Source(url: file)
        let masks = try EditMasks.measure(source)
        let auto = try AutoAdjust.solve(source, settings: .unedited(source)).withRegions(masks).settings
        var neutral = auto
        neutral.stock = StockLibrary.standardID
        for (name, s) in [("auto", auto), ("auto-neutral", neutral)] {
            let analysis = EditAnalysis.isNeeded(for: s) ? try EditAnalysis.analyze(source, settings: s) : nil
            let image = try EditRenderer.render(source, settings: s, scale: 1, analysis: analysis, masks: masks)
            let moved = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(moved, from: moved.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
            try AutoSheetTests.write(cg, to: folder.appendingPathComponent("\(file.deletingPathExtension().lastPathComponent)-\(name).jpg"))
            print(String(format: "EXPORTED %@ %@ on %@: exposure %+.2f, %.0f K, tint %+.0f", file.lastPathComponent, name, s.stock, s.exposure,
                         source.temperature(of: s), source.tint(of: s)))
        }
    }
}

extension GreyCardProbeTests {
    /// Luma (Rec.709 of the sRGB picture, 0–100) at the 5th, 50th and 95th percentiles, every
    /// fourth pixel.
    static func lumas(_ image: CIImage) -> [Double] {
        let e = image.extent.integral
        let (w, h) = (Int(e.width), Int(e.height))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: e, format: .RGBA8, colorSpace: SRGB.space)
        let l = stride(from: 0, to: w * h, by: 4).map { AutoAdjust.Scene.luma(px, $0) }
        return [0.05, 0.5, 0.95].map { Double(percentile(l, $0)) }
    }
}
