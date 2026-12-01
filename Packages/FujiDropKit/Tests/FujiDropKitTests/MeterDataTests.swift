import CoreImage
@testable import FujiDropKit
import Vision
import XCTest

/// Data for designing Auto's matrix meter (`docs/AUTO-PLAN.md`): per owner's edit, the meter's
/// grid (`AutoAdjust.Meter.Grid`) of the linear decode's log luminance (stops from 0.18, at the
/// edit's base exposure and white balance: what a meter reads; exposure adds to it exactly) with
/// the masks on the same grid, Vision's scene labels, and the owner's exposure. Weightings are
/// then tried offline. Writes `build/auto-data/meter-data.json`. Needs FUJIDROP_SAMPLES=1.
final class MeterDataTests: XCTestCase {
    func testDumpMeterData() throws {
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits and FUJIDROP_SAMPLES=1.") }
        var rows: [[String: Any]] = []
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let owner = try XCTUnwrap(AutoReference.edit(for: url))
            let base = AutoAdjust.Scene.decodeSettings(for: owner)
            let decoded = try EditRenderer.decode(source, settings: base, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
            let e = decoded.extent.integral
            let grid = AutoAdjust.Meter.Grid(decoded)
            let masks = try EditMasks.measure(source, baseExposure: owner.baseExposure)
            // Vision's scene labels, for the scene's key (snow, beach, night…).
            var labels: [String: Double] = [:]
            if let cg = EditRenderer.context.createCGImage(decoded, from: e, format: .RGBA8, colorSpace: SRGB.space) {
                let request = VNClassifyImageRequest()
                try? VNImageRequestHandler(cgImage: cg).perform([request])
                for o in request.results ?? [] where o.confidence > 0.1 { labels[o.identifier] = Double(o.confidence) }
            }
            rows.append([
                "sample": url.deletingPathExtension().lastPathComponent, "gw": grid.width, "gh": grid.height,
                "logY": grid.means, "maxLogY": grid.tops,
                "subject": grid.average(masks.subject?.subject), "person": grid.average(masks.people?.person),
                "skin": grid.average(masks.faces?.mask(.skin)), "sky": grid.average(masks.scene?.maps[.sky]),
                "labels": labels, "ownerExposure": owner.exposure,
                "ownerHighlights": owner.highlights, "ownerShadows": owner.shadows,
                "dr": source.dynamicRangeStops, "iso": source.iso ?? 0,
            ])
            print("\(url.lastPathComponent): \(grid.width)×\(grid.height), subject \(masks.subject != nil), sky \(masks.scene?.maps[.sky] != nil)")
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
            .write(to: try AutoReference.dataFile("meter-data.json"))
    }
}
