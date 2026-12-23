import CoreImage
@testable import LightsmithKit
import XCTest

/// Data for designing Auto's matrix meter (`docs/AUTO-PLAN.md`): per owner's edit, the meter's
/// grid (`AutoAdjust.Meter.Grid`) of the linear decode's log luminance (stops from 0.18, at the
/// edit's base exposure and white balance: what a meter reads; exposure adds to it exactly) with
/// the masks on the same grid, Vision's scene labels, and the owner's exposure. Weightings are
/// then tried offline. Writes `build/auto-data/meter-data.json`. Needs LIGHTSMITH_SAMPLES=1.
final class MeterDataTests: XCTestCase {
    func testDumpMeterData() throws {
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits and LIGHTSMITH_SAMPLES=1.") }
        var rows: [[String: Any]] = []
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let owner = try XCTUnwrap(AutoReference.edit(for: url))
            let base = AutoAdjust.Scene.decodeSettings(for: owner, on: source)
            let decoded = try EditRenderer.decode(source, settings: base, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
            let e = decoded.extent.integral
            let grid = AutoAdjust.Meter.Grid(decoded)
            let masks = try EditMasks.measure(source)
            // Vision's scene labels, for the scene's key (snow, beach, night…).
            let labels = EditRenderer.context.createCGImage(decoded, from: e, format: .RGBA8, colorSpace: SRGB.space)
                .map { (SceneClassifier.visionLabels($0) ?? [:]).filter { $0.value > 0.1 } } ?? [:]
            rows.append([
                "sample": url.deletingPathExtension().lastPathComponent, "gw": grid.width, "gh": grid.height,
                "logY": grid.means, "maxLogY": grid.tops,
                "subject": grid.average(masks.subject?.subject), "person": grid.average(masks.people?.person),
                "skin": grid.average(masks.faces?.mask(.skin)), "sky": masks.scene?.maps[.sky].map { grid.average(map: $0) } ?? grid.average(nil),
                "labels": labels, "ownerExposure": owner.exposure,
                "ownerHighlights": owner.highlights, "ownerShadows": owner.shadows,
                "dr": source.exposurePushStops, "iso": source.iso ?? 0,
            ])
            print("\(url.lastPathComponent): \(grid.width)×\(grid.height), subject \(masks.subject != nil), sky \(masks.scene?.maps[.sky] != nil)")
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
            .write(to: try AutoReference.dataFile("meter-data.json"))
    }
}
