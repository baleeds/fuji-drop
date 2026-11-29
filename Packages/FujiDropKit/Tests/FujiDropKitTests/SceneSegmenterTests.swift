#if canImport(CoreML)
import CoreImage
import CoreML
import ImageIO
import XCTest
@testable import FujiDropKit

/// The fixture photo (a beach under a clear sky), as RGBA8 sRGB like the editor's fixed decode.
private func landscape() throws -> CGImage {
    let url = try XCTUnwrap(Bundle.module.url(forResource: "scene-landscape", withExtension: "jpg", subdirectory: "Fixtures"))
    let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
    let jpeg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    return try XCTUnwrap(redraw(jpeg, width: jpeg.width, height: jpeg.height))
}

private func redraw(_ image: CGImage, width: Int, height: Int) -> CGImage? {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: SRGB.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context?.makeImage()
}

/// Checks the converted Core ML model against PyTorch's output for the same photo
/// (Fixtures/scene-landscape.reference.json, written by tools/scene-segmentation/convert.py).
/// Catches conversion bugs such as swapped colour channels or wrong normalization.
final class SceneSegmenterTests: XCTestCase {
    private struct Reference: Decodable {
        let groups: [String]
        let coverage: [String: Float]
        let argmax: [[Int]]
    }

    func testFunctionFollowsAspect() {
        XCTAssertEqual(SceneSegmenter.function(for: 1920, 1280).name, "landscape")
        XCTAssertEqual(SceneSegmenter.function(for: 1280, 1920).name, "portrait")
        XCTAssertEqual(SceneSegmenter.function(for: 1000, 1000).name, "square")
    }

    func testMatchesPyTorchReference() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "scene-landscape.reference", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        let segmenter = try SceneSegmenter(computeUnits: .cpuOnly)
        XCTAssertEqual(segmenter.groups.map(\.rawValue), reference.groups)

        let masks = try segmenter.segment(landscape())
        guard masks.height == reference.argmax.count, masks.width == reference.argmax.first?.count else {
            return XCTFail("grid \(masks.width)×\(masks.height) doesn't match the reference")
        }
        let coverage = masks.coverage
        for (name, expected) in reference.coverage {
            let group = try XCTUnwrap(SceneGroup(rawValue: name))
            XCTAssertEqual(coverage[group] ?? -1, expected, accuracy: 0.02, "coverage of \(name)")
        }

        // Dominant group per cell must agree almost everywhere (fp16 vs fp32 differs at edges).
        var agree = 0
        for y in 0..<masks.height {
            for x in 0..<masks.width {
                let i = y * masks.width + x
                let probs = segmenter.groups.map { masks.probabilities[$0]![i] }
                let best = probs.indices.max { probs[$0] < probs[$1] }!
                let label = probs[best] > 1 - probs.reduce(0, +) ? best : -1
                if label == reference.argmax[y][x] { agree += 1 }
            }
        }
        let agreement = Double(agree) / Double(masks.width * masks.height)
        print(String(format: "SceneSegmenter parity: %.2f%% of cells agree", agreement * 100))
        XCTAssertGreaterThan(agreement, 0.97)
    }

    /// The portrait and square functions load and produce grids of the right size.
    func testOtherAspects() throws {
        let segmenter = try SceneSegmenter(computeUnits: .cpuOnly)
        let image = try landscape()
        for (w, h, gw, gh) in [(512, 768, 128, 192), (600, 600, 128, 128)] {
            let masks = try segmenter.segment(try XCTUnwrap(redraw(image, width: w, height: h)))
            XCTAssertEqual(masks.width, gw)
            XCTAssertEqual(masks.height, gh)
        }
    }

    /// Prints the median prediction time; a CI VM has no Neural Engine, so only CPU is meaningful there.
    func testTiming() throws {
        let image = try landscape()
        let segmenter = try SceneSegmenter.shared()
        _ = try segmenter.segment(image) // warm-up
        let times = try (0..<5).map { _ in try segmenter.segment(image).inferenceSeconds }.sorted()
        print(String(format: "SceneSegmenter: median %.0f ms", times[2] * 1000))
    }
}

/// The Masks tool: measuring, rendering inside a region, and settings.
final class MaskRegionTests: XCTestCase {
    /// Mean linear luminance of a horizontal band (0 = top, 1 = bottom), middle half of the width.
    private func band(_ image: CIImage, from top: Double, to bottom: Double) -> Float {
        let e = image.extent
        let rect = CGRect(x: e.minX + e.width * 0.25, y: e.maxY - e.height * bottom,
                          width: e.width * 0.5, height: e.height * (bottom - top)).integral
        let px = EditRenderer.rgbaFloats(image, bounds: rect, colorSpace: EditRenderer.linearSRGB)
        var sum: Float = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += 0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2] }
        return sum / Float(px.count / 4)
    }

    private func masks(_ image: CGImage) throws -> EditMasks {
        EditMasks(people: try PeopleMask.measure(image), scene: try SceneMask.measure(image), sceneError: nil, baseExposure: 0)
    }

    func testMeasuresSkyAndItsMidtone() throws {
        let m = try masks(landscape())
        XCTAssertTrue(m.has(.sky))
        XCTAssertEqual(m.coverage(.sky) ?? 0, 0.40, accuracy: 0.05)
        XCTAssertFalse(m.has(.person), "no people in the fixture")
        XCTAssertGreaterThan(m.midtone(.sky), 0.5, "a light blue sky")
        XCTAssertEqual(m.scene?.maps[.sky]?.extent.size, CGSize(width: 192, height: 128))
    }

    func testSkyExposureBrightensOnlyTheSky() throws {
        let cg = try landscape()
        let m = try masks(cg)
        let picture = CIImage(cgImage: cg)
        var s = EditSettings()
        s.sky.exposure = 1
        let plain = EditRenderer.finish(picture, settings: EditSettings())
        let edited = EditRenderer.finish(picture, settings: s, masks: m)
        // Top of the fixture is sky, bottom is a pebble beach.
        let skyGain = band(edited, from: 0.05, to: 0.25) / band(plain, from: 0.05, to: 0.25)
        let beachGain = band(edited, from: 0.8, to: 0.95) / band(plain, from: 0.8, to: 0.95)
        XCTAssertGreaterThan(skyGain, 1.6, "sky about one stop brighter")
        XCTAssertEqual(beachGain, 1, accuracy: 0.05, "beach unchanged")
        // Without measured masks, mask sliders change nothing.
        XCTAssertEqual(band(EditRenderer.finish(picture, settings: s), from: 0.05, to: 0.25),
                       band(plain, from: 0.05, to: 0.25), accuracy: 1e-4)
    }

    func testRegionsMapOntoSettings() throws {
        var s = EditSettings()
        s[.person].exposure = 0.5
        s[.skin].hue = -0.3
        s[.sky].exposure = -0.5
        s[.greenery].saturation = 0.3
        XCTAssertEqual(s.peopleExposure, 0.5, "people keep their saved keys")
        XCTAssertEqual(s.skinHue, -0.3)
        XCTAssertEqual(s.masksInUse, [.sky, .greenery, .person, .skin])
        XCTAssertTrue(s.usesScene)
        XCTAssertTrue(s.usesPeople)
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        // Older edits have no scene keys; newer versions are refused.
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":2,"peopleContrast":0.4}"#.utf8)))
        XCTAssertEqual(old[.person].contrast, 0.4)
        XCTAssertFalse(old.usesScene)
        XCTAssertNil(EditSettings.decode(Data(#"{"version":\#(EditSettings.currentVersion + 1)}"#.utf8)))
    }

    /// The full RAW path (decode, measure, finish) runs with mask settings on the grey DNG.
    func testRenderFromRAWWithMaskSettings() throws {
        let src = try EditRendererTests().fixture()
        var s = EditSettings()
        s.sky.exposure = 1
        s.greenery.warmth = 0.5
        let plain = try EditRenderer.render(src, settings: EditSettings())
        let edited = try EditRenderer.render(src, settings: s)
        XCTAssertEqual(edited.extent, plain.extent)
    }
}
#endif
