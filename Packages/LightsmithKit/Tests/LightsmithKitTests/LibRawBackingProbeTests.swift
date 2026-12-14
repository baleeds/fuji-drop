import CoreImage
@testable import LightsmithKit
import XCTest

/// SPIKE probe for `LibRawBacking`: for each RAF in LIGHTSMITH_RAFS (colon-separated paths),
/// prepares its LibRaw DNG and compares the editor's decode of it with Core Image's decode of
/// the RAF at as-shot settings: frame size, pixel offset (should be 0,0), brightness and colour
/// (per-channel ratio of means), and the timings. Skipped without LIGHTSMITH_RAFS.
final class LibRawBackingProbeTests: XCTestCase {
    func testBackedDecodeMatchesApple() throws {
        guard let list = ProcessInfo.processInfo.environment["LIGHTSMITH_RAFS"] else {
            throw XCTSkip("Set LIGHTSMITH_RAFS to RAF paths.")
        }
        let was = LibRawBacking.isEnabled
        defer { LibRawBacking.isEnabled = was }
        for path in list.split(separator: ":") {
            let raw = URL(fileURLWithPath: String(path))
            LibRawBacking.isEnabled = true
            if let cached = LibRawBacking.cacheURL(for: raw) { try? FileManager.default.removeItem(at: cached) }
            let (_, report) = try LibRawBacking.prepare(raw)
            print(report)
            let source = try EditRenderer.Source(url: raw)
            var settings = EditSettings()
            settings.noise = nil
            let backed = try EditRenderer.decodeLinear(source, settings: settings)
            LibRawBacking.isEnabled = false
            let apple = try EditRenderer.decodeLinear(source, settings: settings)
            print("  extents: Apple \(apple.extent.size), backed \(backed.extent.size), source \(source.size)")
            XCTAssertEqual(apple.extent.size, backed.extent.size)

            // Offset: luma of a central 256 px patch, searched ±4 px.
            let p = 256, r = 4
            let cx = Int(apple.extent.midX) - p / 2, cy = Int(apple.extent.midY) - p / 2
            let a = luma(apple, CGRect(x: cx, y: cy, width: p, height: p))
            let b = luma(backed, CGRect(x: cx - r, y: cy - r, width: p + 2 * r, height: p + 2 * r))
            var best = (err: Float.infinity, dx: 0, dy: 0)
            for dy in -r...r {
                for dx in -r...r {
                    var err: Float = 0
                    for y in 0..<p { for x in 0..<p {
                        let d = a[y * p + x] - b[(y + dy + r) * (p + 2 * r) + x + dx + r]; err += d * d
                    } }
                    if err < best.err { best = (err, dx, dy) }
                }
            }
            print("  offset (bitmap x, y; 0,0 = aligned): \(best.dx), \(best.dy)")
            XCTAssertEqual(best.dx, 0); XCTAssertEqual(best.dy, 0)

            let ma = mean(apple), mb = mean(backed)
            print(String(format: "  backed/Apple: R %.3f G %.3f B %.3f (%+.2f stops in G); R/G %.3f, B/G %.3f",
                         mb[0] / ma[0], mb[1] / ma[1], mb[2] / ma[2], log2(mb[1] / ma[1]),
                         (mb[0] / mb[1]) / (ma[0] / ma[1]), (mb[2] / mb[1]) / (ma[2] / ma[1])))
        }
    }

    private let ctx = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh])
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private func luma(_ image: CIImage, _ rect: CGRect) -> [Float] {
        var buf = [Float](repeating: 0, count: Int(rect.width * rect.height) * 4)
        ctx.render(image, toBitmap: &buf, rowBytes: Int(rect.width) * 16, bounds: rect, format: .RGBAf, colorSpace: linear)
        return stride(from: 0, to: buf.count, by: 4).map {
            log(1 + 50 * max(0, 0.2126 * buf[$0] + 0.7152 * buf[$0 + 1] + 0.0722 * buf[$0 + 2]))
        }
    }

    private func mean(_ image: CIImage) -> [Float] {
        var px = [Float](repeating: 0, count: 4)
        let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        ctx.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        return px
    }
}
