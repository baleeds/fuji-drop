import CoreImage
import Vision
import XCTest
@testable import FujiDropKit

/// How Vision's horizon (`VNDetectHorizonRequest`) compares with the owner's Straighten, for Auto
/// (docs/AUTO-PLAN.md, Straightening; A6's gate: the owner's straightened frames within 0.5°, the
/// rest left alone). Each sample with an edit (`samples/edits/`, `samples/auto-export-*/`; the
/// newest edit of a name) is rendered unedited, straighten and crop off, at 1024 px, and measured.
/// Prints a line per photo and writes `build/auto-data/horizon.json`. Run with FUJIDROP_SAMPLES=1.
/// FUJIDROP_TEST_OUT: also writes each photo at 1400 px as shot (`<name>-shot.jpg`), turned as
/// Vision would (`-vision.jpg`), as the line meter would (`-lines.jpg`; with its Vertical too,
/// `-both.jpg`) and as the owner did (`-owner.jpg`), when they would.
final class HorizonProbeTests: XCTestCase {
    struct Row: Codable {
        let name: String
        let owner: Double
        /// Vision's angle in degrees, nil when it saw no horizon.
        let vision: Double?
        let confidence: Double?
        /// The line meter (`UprightMeter`): Straighten from its level and upright lines, each, and
        /// together; Vertical from the upright lines.
        let lines: Double?
        let level: Double?
        let upright: Double?
        let vertical: Double?
        /// The meter's segments, for drawing (y down, in the measured picture's pixels).
        let width: Int
        let segments: [UprightMeter.Segment]
        let levelLines: [UprightMeter.Segment]
        let uprightLines: [UprightMeter.Segment]
        /// Whether the scene model found sky.
        let hasSky: Bool
    }

    func testHorizonAgainstTheOwner() throws {
        guard ProcessInfo.processInfo.environment["FUJIDROP_SAMPLES"] == "1" else { throw XCTSkip("Set FUJIDROP_SAMPLES=1.") }
        let photos = try AutoReference.newestEdits()
        let names = photos.keys.sorted()
        guard !names.isEmpty else { throw XCTSkip("No samples with edits.") }
        let rows = try AutoReference.eachPhoto(names.map { photos[$0]!.raf }) { raf -> Row in
            let name = raf.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: raf)
            let owner = photos[name]!.edit.straighten
            // The Sky map, for weighting level lines by the sky's edge.
            let sky = try EditMasks.measure(source, faces: false, subject: false).scene?.maps[.sky]
            let (meter, image) = try AutoUpright.lines(source, sky: sky)
            let request = VNDetectHorizonRequest()
            try VNImageRequestHandler(cgImage: try XCTUnwrap(EditRenderer.cgImage(image))).perform([request])
            let horizon = request.results?.first
            let vision = horizon.map { Double($0.angle) * 180 / .pi }
            if let out = ProcessInfo.processInfo.environment["FUJIDROP_TEST_OUT"] {
                let folder = URL(fileURLWithPath: out, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let turns = [("shot", 0.0), ("vision", vision ?? 0), ("owner", owner), ("lines", meter.straighten ?? 0),
                             ("both", meter.straighten ?? 0)]
                for (label, degrees) in turns where label == "shot" || abs(degrees) > 0.001 {
                    var turned = EditSettings.unedited(source)
                    turned.straighten = degrees
                    // Roll and Vertical together, where the upright lines gave a tip.
                    if label == "both" {
                        guard let tip = meter.vertical else { continue }
                        (turned.vertical, turned.focal35) = (tip, source.focal35)
                    }
                    let picture = try EditRenderer.render(source, settings: turned, scale: source.scale(forLongEdge: 1400))
                    try AutoSheetTests.write(try XCTUnwrap(EditRenderer.cgImage(picture)),
                                             to: folder.appendingPathComponent("\(name)-\(label).jpg"))
                }
            }
            return Row(name: name, owner: owner, vision: vision, confidence: horizon.map { Double($0.confidence) },
                       lines: meter.straighten, level: meter.level, upright: meter.upright, vertical: meter.vertical,
                       width: Int(image.extent.width), segments: meter.segments, levelLines: meter.levelLines,
                       uprightLines: meter.uprightLines, hasSky: sky != nil)
        }
        for r in rows {
            let confidence = r.confidence.map { String(format: "%.2f", $0) } ?? "-"
            func deg(_ v: Double?) -> String { v.map { String(format: "%+6.2f°", $0) } ?? "   none" }
            print("HORIZON \(r.name) owner \(deg(r.owner)) vision \(deg(r.vision)) confidence \(confidence) lines \(deg(r.lines))"
                  + " level \(deg(r.level)) upright \(deg(r.upright)) vertical \(deg(r.vertical))")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(rows).write(to: AutoReference.dataFile("horizon.json"))
    }
}
