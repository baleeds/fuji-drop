import CoreImage
import XCTest
@testable import FujiDropKit

final class ZoomedRenderTests: XCTestCase {
    /// A small linear DNG with detail everywhere (stripes, a ramp and a bright patch), so a
    /// misplaced region or a short margin shows.
    static func fixture(width w: Int = 600, height h: Int = 400) throws -> EditRenderer.Source {
        let wb: [Float] = [1.9, 1.0, 1.6]
        let xt1: [Float] = [8458, -2451, -855, -4597, 12447, 2407, -1475, 2482, 6526].map { $0 / 10000 }
        var px = [Float16](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let ramp = 0.03 + 0.4 * Float(x) / Float(w)
                let stripe: Float = (x / 7 + y / 11) % 2 == 0 ? 1.3 : 0.7
                let patch: Float = (w * 380 / 600..<w * 440 / 600).contains(x) && (h * 120 / 400..<h * 170 / 400).contains(y) ? 8 : 1
                for c in 0..<3 {
                    let tint: Float = c == 0 ? 1 + Float(y) / Float(h) : c == 2 ? 2 - Float(y) / Float(h) : 1
                    px[(y * w + x) * 3 + c] = Float16(ramp * stripe * patch * tint / wb[c])
                }
            }
        }
        let exif: [String: Any] = [kCGImagePropertyExifISOSpeedRatings as String: [400]]
        let image = LinearImage(width: w, height: h, samples: .half(px), crop: (0, 0, w, h), wb: wb, camXYZ: xt1,
                                make: "FUJIFILM", model: "X-T1", properties: [kCGImagePropertyExifDictionary as String: exif])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dng")
        try DNGWriter.write(image, to: url, baselineExposure: 0, preview: nil)
        return try EditRenderer.Source(url: url)
    }

    static func pixels(_ image: CIImage, _ rect: CGRect) -> [Float] {
        let w = Int(rect.width), h = Int(rect.height)
        var b = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(image, toBitmap: &b, rowBytes: w * 16, bounds: rect, format: .RGBAf,
                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return b
    }

    func testMatchesTheWholeRenderAndReusesItsDecode() throws {
        let source = try Self.fixture()
        var s = EditSettings()
        s.straighten = 4
        s.crop = .init(x: 0.1, y: 0.05, width: 0.8, height: 0.85)
        s.rotation = 1
        s.mirrored = true
        s.shadows = 0.4
        s.highlights = -0.3
        s.halation = 0.6
        s.vignette = -0.4
        s.detail.clarity = 0.5
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let zoomed = ZoomedRender()
        let region = CGRect(x: 0.3, y: 0.2, width: 0.35, height: 0.3)

        func check(_ s: EditSettings, _ label: String) throws {
            let whole = try EditRenderer.render(source, settings: s, analysis: analysis)
            let part = try zoomed.render(source, settings: s, scale: 1, region: region, analysis: analysis, masks: nil)
            XCTAssertEqual(part.image.extent, whole.extent, label)
            let a = Self.pixels(whole, part.rect), b = Self.pixels(part.image, part.rect)
            let worst = zip(a, b).map { abs($0 - $1) }.max() ?? 1
            XCTAssertLessThan(worst, 0.004, "\(label): differs from the whole render by \(worst)")
        }
        try check(s, "first")
        XCTAssertEqual(zoomed.decodes, 1)
        var stock = s
        stock.stock = StockLibrary.all.first { $0.id != s.stock }!.id
        stock.contrast = 0.3
        try check(stock, "another stock")
        XCTAssertEqual(zoomed.decodes, 1, "a stock or contrast change reuses the decode")
        var exposure = stock
        exposure.exposure = 0.5
        try check(exposure, "exposure")
        XCTAssertEqual(zoomed.decodes, 2, "exposure decodes again")
        _ = try zoomed.render(source, settings: exposure, scale: 1, region: region.offsetBy(dx: 0.3, dy: 0),
                              analysis: nil, masks: nil)
        XCTAssertEqual(zoomed.decodes, 3, "panning past what's held decodes again")
    }
}

final class InteractiveRenderTests: XCTestCase {
    /// Renders are exact unless built inside `EditRenderer.interactive`; interactive ones take
    /// shortcuts (Texture and Clarity at a reduced size, a capped upsample) that change the
    /// picture only a little.
    func testInteractiveShortcutsOnlyWhereAsked() throws {
        XCTAssertEqual(EditRenderer.quality, .exact)
        let source = try ZoomedRenderTests.fixture(width: 1600, height: 1066)
        var s = EditSettings()
        s.texture = 0.5
        s.clarity = 0.5
        s.highlights = -0.5
        s.shadows = 0.5
        s.dehaze = 0.4
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let exact = try EditRenderer.render(source, settings: s, analysis: analysis)
        let again = try EditRenderer.$quality.withValue(.exact) { try EditRenderer.render(source, settings: s, analysis: analysis) }
        let interactive = try EditRenderer.interactive {
            XCTAssertEqual(EditRenderer.quality, .interactive)
            return try EditRenderer.render(source, settings: s, analysis: analysis)
        }
        XCTAssertEqual(EditRenderer.quality, .exact, "only inside")
        let e = exact.extent
        let a = ZoomedRenderTests.pixels(exact, e), b = ZoomedRenderTests.pixels(again, e)
        let c = ZoomedRenderTests.pixels(interactive, e)
        XCTAssertEqual(zip(a, b).map { abs($0 - $1) }.max(), 0, "exact is exact")
        let diffs = zip(a, c).enumerated().filter { $0.offset % 4 != 3 }.map { abs($0.element.0 - $0.element.1) }
        let mean = diffs.reduce(0, +) / Float(diffs.count)
        XCTAssertGreaterThan(diffs.max() ?? 0, 0, "the shortcuts were taken")
        XCTAssertLessThan(mean, 1 / 255, "close to exact: under a level on average (\(mean * 255))")
    }
}
