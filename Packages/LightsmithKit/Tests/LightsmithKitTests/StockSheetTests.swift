import CoreImage
@testable import LightsmithKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Film engine M7: every stock on every sample RAF, for the owner's review. Writes
/// `build/stock-sheets/<sample>/<stock>.jpg` (git-ignored; 480 px, as a new edit opens: the
/// stock at the deterministic start, its effects off at this size) and `index.json` listing
/// them. Needs LIGHTSMITH_SAMPLES=1 (`FilmPathProbeTests.rafs`); skipped otherwise (and on CI).
final class StockSheetTests: XCTestCase {
    func testRenderEveryStockOnTheSamples() throws {
        let urls = FilmPathProbeTests.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF) or LIGHTSMITH_TEST_RAF.") }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root = root.deletingLastPathComponent() }
        let out = root.appendingPathComponent("build/stock-sheets", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        var index: [[String: Any]] = []
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let sample = url.deletingPathExtension().lastPathComponent
            let folder = out.appendingPathComponent(sample, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let start = EditSettings.unedited(source)
            let decoded = try EditRenderer.decode(source, settings: start, scale: source.scale(forLongEdge: 480))
            for stock in StockLibrary.all {
                var s = StockChoice.stock(stock.id).applied(to: start)
                (s.grain, s.halation) = (0, 0)
                let image = EditRenderer.finish(decoded, settings: s)
                let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                                         colorSpace: SRGB.space))
                let file = folder.appendingPathComponent("\(stock.id).jpg")
                let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
                XCTAssertTrue(CGImageDestinationFinalize(dest))
            }
            index.append(["sample": sample, "dr": source.exposurePushStops, "start": start.baseExposure])
        }
        let stocks = StockLibrary.all.map { ["id": $0.id, "name": $0.name, "description": $0.header.description,
                                             "slide": $0.header.isSlide, "paper": $0.header.print ?? ""] as [String: Any] }
        let json = try JSONSerialization.data(withJSONObject: ["samples": index, "stocks": stocks], options: [.prettyPrinted, .sortedKeys])
        try json.write(to: out.appendingPathComponent("index.json"))
        print("Stock sheets: \(out.path) (\(urls.count) samples × \(StockLibrary.all.count) stocks)")
    }
}
