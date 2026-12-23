import CoreImage
import Foundation
import XCTest
@testable import LightsmithKit

/// A grey card under one lamp (Dec 20), shot on the X-T1 (RAW) and the iPhone, both on Auto white
/// balance: the card's colour (L*a*b* of the sRGB picture) as shot, with Auto, and with the white
/// balance picked on the card, through each stock. Picked on the card, the linear light is grey by
/// construction: what's left on the card after it is the rendering's own (the stock's) colour.
///
/// LIGHTSMITH_GREYCARD_DIR (`~/Pictures/grey-card`) with one RAF and one iPhone picture; the card's
/// box in each is given below (normalised, top-left origin). Needs LIGHTSMITH_SAMPLES=1:
///
///     LIGHTSMITH_GREYCARD_DIR=~/Pictures/grey-card tools/auto-tests.sh GreyCardProbeTests
final class GreyCardProbeTests: XCTestCase {
    static let rafCard = CGRect(x: 0.44, y: 0.43, width: 0.13, height: 0.11)
    static let phoneCard = CGRect(x: 0.32, y: 0.42, width: 0.34, height: 0.13)

    /// Mean L*a*b* of `image` (sRGB working output) inside `box`.
    static func lab(_ image: CIImage, _ box: CGRect) -> SIMD3<Double> {
        let e = image.extent
        // Top-left origin to Core Image's bottom-left.
        let r = CGRect(x: e.minX + box.minX * e.width, y: e.minY + (1 - box.maxY) * e.height,
                       width: box.width * e.width, height: box.height * e.height).integral
        var px = [UInt8](repeating: 0, count: Int(r.width) * Int(r.height) * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: Int(r.width) * 4, bounds: r, format: .RGBA8, colorSpace: SRGB.space)
        var sum = SIMD3<Double>(repeating: 0)
        let n = Int(r.width) * Int(r.height)
        for i in 0..<n { sum += SRGB.lab(Double(px[i * 4]) / 255, Double(px[i * 4 + 1]) / 255, Double(px[i * 4 + 2]) / 255) }
        return sum / Double(n)
    }

    static func line(_ name: String, _ l: SIMD3<Double>, _ extra: String = "") -> String {
        String(format: "CARD %-34@ L* %5.1f  a* %+5.2f  b* %+5.2f  %@", name as NSString, l.x, l.y, l.z, extra)
    }

    func testGreyCard() throws {
        guard let dir = ProcessInfo.processInfo.environment["LIGHTSMITH_GREYCARD_DIR"] else { throw XCTSkip("Set LIGHTSMITH_GREYCARD_DIR.") }
        let folder = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let raf = try XCTUnwrap(files.first { $0.pathExtension.uppercased() == "RAF" })
        var out: [String] = []

        if let phone = files.first(where: { ["HEIC", "JPG", "JPEG"].contains($0.pathExtension.uppercased()) }),
           let image = CIImage(contentsOf: phone, options: [.applyOrientationProperty: true]) {
            out.append(Self.line("iPhone (its own processing)", Self.lab(image, Self.phoneCard)))
        }

        let source = try EditRenderer.Source(url: raf)
        let scale = source.scale(forLongEdge: 1200)
        func render(_ s: EditSettings, masks: EditMasks? = nil) throws -> CIImage {
            let analysis = EditAnalysis.isNeeded(for: s) ? try EditAnalysis.analyze(source, settings: s) : nil
            return try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
        }
        var neutral = EditSettings.neutralStart(source)
        neutral.stock = StockLibrary.standardID
        out.append(Self.line("X-T1 as shot, Neutral", Self.lab(try render(neutral), Self.rafCard),
                             String(format: "(as shot %.0f K, tint %+.1f)", source.asShotTemperature, source.asShotTint)))

        let masks = try EditMasks.measure(source)
        let auto = try AutoAdjust.solve(source, settings: .unedited(source)).withRegions(masks)
        out.append(Self.line("X-T1 Auto (\(auto.settings.stock))", Self.lab(try render(auto.settings, masks: masks), Self.rafCard),
                             String(format: "(%.0f K, tint %+.1f)", source.temperature(of: auto.settings), source.tint(of: auto.settings))))
        var autoNeutral = auto.settings
        autoNeutral.stock = StockLibrary.standardID
        out.append(Self.line("X-T1 Auto on Neutral", Self.lab(try render(autoNeutral, masks: masks), Self.rafCard)))

        let picked = try XCTUnwrap(EditRenderer.neutralWhiteBalance(source, at: CGPoint(x: Self.rafCard.midX, y: Self.rafCard.midY),
                                                                    settings: neutral))
        out.append(String(format: "CARD picked on the card: %.0f K, tint %+.1f (as shot %.0f K, %+.1f)", picked.temperature, picked.tint,
                          source.asShotTemperature, source.asShotTint))
        // The linear light, picked: grey by construction (a check on the box and the picker).
        var p = neutral
        (p.temperature, p.tint) = (picked.temperature, picked.tint)
        let linear = try EditRenderer.decode(source, settings: p, scale: scale)
        out.append(Self.line("X-T1 picked, linear decode", Self.lab(linear, Self.rafCard)))
        for stock in StockLibrary.all {
            var s = p
            (s.stock, s.stockAmount) = (stock.id, 1)
            out.append(Self.line("X-T1 picked, \(stock.name)", Self.lab(try render(s), Self.rafCard)))
        }
        print(out.joined(separator: "\n"))
    }
}
