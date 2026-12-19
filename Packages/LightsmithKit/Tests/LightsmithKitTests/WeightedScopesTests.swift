import CoreGraphics
import Foundation
import XCTest
@testable import LightsmithKit

/// Claude's measuring through a mask or a person (docs/CLAUDE-TOOLS-PLAN.md, "Measuring a mask or
/// a person"): each pixel weighed by the mask, the numbers added, and the targets as asked.
final class WeightedScopesTests: XCTestCase {
    /// `width` × `height`, sRGB, left half `left`, right half `right` (each r, g, b, a, 0…1).
    private func halves(_ left: [CGFloat], _ right: [CGFloat], width: Int = 64, height: Int = 32) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: SRGB.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(colorSpace: SRGB.space, components: left)!)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(colorSpace: SRGB.space, components: right)!)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private let black: [CGFloat] = [0, 0, 0, 1], white: [CGFloat] = [1, 1, 1, 1]

    func testOnlyWhatTheMaskCoversIsMeasured() throws {
        let picture = try halves(black, white)
        let rightOnly = try halves([0, 0, 0, 0], white)
        let m = try XCTUnwrap(WeightedScopes.measure(picture, weight: rightOnly))
        XCTAssertEqual(m.coverage, 0.5, accuracy: 0.02)
        XCTAssertEqual(m.meanLinearY, 1, accuracy: 0.01)
        let o = WeightedScopes.describe(m)
        XCTAssertEqual(o["coveragePercent"]?.double ?? 0, 50, accuracy: 2)
        XCTAssertEqual(o["luma"]?["p1"]?.double, 255)
        XCTAssertEqual(o["meanStopsFromMidGray"]?.double ?? 0, log2(1 / 0.18), accuracy: 0.02)

        // A weight at another size is drawn to the picture's (its edge blurred a little).
        let smaller = try XCTUnwrap(WeightedScopes.measure(picture, weight: try halves([0, 0, 0, 0], white, width: 32, height: 16)))
        XCTAssertEqual(smaller.coverage, 0.5, accuracy: 0.03)
        XCTAssertEqual(smaller.meanLinearY, 1, accuracy: 0.05)

        // Unweighted: both halves.
        let all = try XCTUnwrap(WeightedScopes.measure(picture, weight: nil))
        XCTAssertEqual(all.coverage, 1, accuracy: 1e-9)
        XCTAssertEqual(all.meanLinearY, 0.5, accuracy: 0.02)
    }

    func testASoftEdgeCountsAsMuchAsItsThere() throws {
        let picture = try halves(black, white)
        let soft = try halves([0, 0, 0, 0.5], white)
        let m = try XCTUnwrap(WeightedScopes.measure(picture, weight: soft))
        XCTAssertEqual(m.coverage, 0.75, accuracy: 0.01)
        // Black weighs half what white does: a third of what's measured.
        XCTAssertEqual(m.meanLinearY, 2.0 / 3, accuracy: 0.01)
        let total = Double(m.histogram.luma.reduce(0) { $0 + UInt64($1) })
        XCTAssertEqual(Double(m.histogram.luma[0]) / total, 1.0 / 3, accuracy: 0.01)
    }

    func testARegionIsMeasuredAlone() throws {
        let picture = try halves(black, white)
        let m = try XCTUnwrap(WeightedScopes.measure(picture, weight: nil, region: CGRect(x: 0, y: 0, width: 0.5, height: 1)))
        XCTAssertEqual(m.meanLinearY, 0, accuracy: 1e-6)
        XCTAssertEqual(WeightedScopes.describe(m)["clippedBlackPercent"], nil, "per channel, not at the top")
        XCTAssertEqual(WeightedScopes.describe(m)["luma"]?["clippedBlackPercent"]?.double, 100)
    }

    func testNothingCoveredSaysSo() throws {
        let picture = try halves(black, white)
        let none = try halves([0, 0, 0, 0], [0, 0, 0, 0])
        let m = try XCTUnwrap(WeightedScopes.measure(picture, weight: none))
        XCTAssertEqual(m.coverage, 0)
        XCTAssertEqual(WeightedScopes.describe(m)["coveragePercent"], 0)
        XCTAssertNil(WeightedScopes.describe(m)["luma"])
    }

    func testColourAgainstTheSkinLine() throws {
        let red: [CGFloat] = [1, 0, 0, 1], yellowish: [CGFloat] = [0.85, 0.65, 0.5, 1]
        let r = WeightedScopes.describe(try XCTUnwrap(WeightedScopes.measure(try halves(red, red), weight: nil)))
        XCTAssertEqual(r["color"]?["hueDegrees"]?.double ?? 0, 103, accuracy: 1.5)
        XCTAssertLessThan(r["color"]?["skinLineOffsetDegrees"]?.double ?? 0, -15, "red is redder than skin")
        XCTAssertEqual(r["color"]?["saturationPercent"]?.double ?? 0, 100, accuracy: 4)

        // A skin-like colour sits near the line.
        let skin = WeightedScopes.describe(try XCTUnwrap(WeightedScopes.measure(try halves(yellowish, yellowish), weight: nil)))
        XCTAssertEqual(skin["color"]?["skinLineOffsetDegrees"]?.double ?? 99, 0, accuracy: 15)

        // Grey has no hue to speak of, and a low saturation says so.
        let grey = WeightedScopes.describe(try XCTUnwrap(WeightedScopes.measure(try halves([0.5, 0.5, 0.5, 1], [0.5, 0.5, 0.5, 1]), weight: nil)))
        XCTAssertLessThan(grey["color"]?["saturationPercent"]?.double ?? 99, 1)
    }

    func testTargetsAsAsked() throws {
        XCTAssertEqual(try ScopeTarget.parse([:]), [ScopeTarget(.whole)])
        let targets = try ScopeTarget.parse(["targets": [[:], ["mask": "Sky"], ["person": 2, "skin_only": true], ["person": "all"]]])
        XCTAssertEqual(targets.map(\.kind), [.whole, .mask("Sky"), .person(.number(2), skinOnly: true), .person(.all, skinOnly: false)])

        XCTAssertThrowsError(try ScopeTarget.parse(["targets": [["mask": "Sky", "person": 1]]]))
        XCTAssertThrowsError(try ScopeTarget.parse(["targets": [["skin_only": true]]]))
        XCTAssertThrowsError(try ScopeTarget.parse(["targets": [["person": 1.5]]]))
        XCTAssertThrowsError(try ScopeTarget.parse(["targets": []]))
        XCTAssertThrowsError(try ScopeTarget.parse(["targets": .array(Array(repeating: [:], count: ScopeTarget.most + 1))]))
    }

    func testWhereEachTargetMeasures() throws {
        var s = EditSettings()
        s[.sky].highlights = -0.3
        let sky = try XCTUnwrap(s.layerIndex(.sky).map { s.layers[$0] })

        let whole = try ScopeTarget(.whole).resolve(settings: s, masks: nil, masksFinding: false, faces: [])
        XCTAssertNil(whole.mask)
        // A region with a layer is its layer, as the edit has it; by its id too.
        XCTAssertEqual(try ScopeTarget(.mask("sky")).resolve(settings: s, masks: nil, masksFinding: false, faces: []).mask?.id, sky.id)
        XCTAssertEqual(try ScopeTarget(.mask(sky.id.uuidString)).resolve(settings: s, masks: nil, masksFinding: false, faces: []).mask?.id, sky.id)

        func refusal(_ target: ScopeTarget, finding: Bool) -> String {
            do {
                _ = try target.resolve(settings: s, masks: nil, masksFinding: finding, faces: [])
                return ""
            } catch { return (error as? MCPToolError)?.message ?? "\(error)" }
        }
        XCTAssertTrue(refusal(ScopeTarget(.mask("Water")), finding: true).contains("still being found"))
        XCTAssertTrue(refusal(ScopeTarget(.mask("Water")), finding: false).contains("wasn't found"))
        XCTAssertTrue(refusal(ScopeTarget(.mask("Nowhere")), finding: false).contains("Not a mask"))
        XCTAssertTrue(refusal(ScopeTarget(.person(.number(1), skinOnly: false)), finding: true).contains("still being found"))
        XCTAssertTrue(refusal(ScopeTarget(.person(.all, skinOnly: true)), finding: false).contains("No people"))
    }
}
