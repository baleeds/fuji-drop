#if canImport(CoreML)
import CoreImage
import CoreML
import ImageIO
import XCTest
@testable import LightsmithKit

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
        for (w, h, gw, gh) in [(512, 768, 64, 96), (600, 600, 64, 64)] {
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
        EditMasks(people: try PeopleMask.measure(image), scene: try SceneMask.measure(image), sceneError: nil)
    }

    func testMeasuresSkyAndItsMidtone() throws {
        let m = try masks(landscape())
        XCTAssertTrue(m.has(.sky))
        XCTAssertEqual(m.coverage(.sky) ?? 0, 0.40, accuracy: 0.05)
        XCTAssertFalse(m.has(.person), "no people in the fixture")
        XCTAssertGreaterThan(m.midtone(.sky), 0.5, "a light blue sky")
        XCTAssertEqual(m.scene?.maps[.sky]?.extent.size, CGSize(width: 96, height: 64))
    }

    func testSkyExposureBrightensOnlyTheSky() throws {
        let cg = try landscape()
        let m = try masks(cg)
        let picture = CIImage(cgImage: cg)
        var s = EditSettings()
        s[.sky].exposure = 1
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
        s[.skin].tint = -0.3
        s[.sky].exposure = -0.5
        s[.greenery].saturation = 0.3
        XCTAssertEqual(s[.person].exposure, 0.5, "people keep their saved keys")
        XCTAssertEqual(s[.skin].tint, -0.3)
        XCTAssertEqual(s.masksInUse, [.person, .skin, .sky, .greenery], "the Masks tool's order")
        XCTAssertTrue(s.usesScene)
        XCTAssertTrue(s.usesPeople)
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        // Older edits have no scene keys; newer versions are refused.
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":2,"peopleContrast":0.4}"#.utf8)))
        XCTAssertEqual(old[.person].contrast, 0.4)
        XCTAssertFalse(old.usesScene)
        XCTAssertNil(EditSettings.decode(Data(#"{"version":\#(EditSettings.currentVersion + 1)}"#.utf8)))
        // Version 9 film edits open as they are (not reset to Standard like pre-film edits).
        let nine = try XCTUnwrap(EditSettings.decode(Data(#"{"version":9,"stock":"portra400","shadows":0.5,"sky":{"exposure":0.3}}"#.utf8)))
        XCTAssertEqual(nine.stock, "portra400")
        XCTAssertEqual(nine.shadows, 0.5)
        XCTAssertEqual(nine[.sky].exposure, 0.3)
        XCTAssertFalse(nine.needsBaseExposure)
    }

    /// The new masks, and Dehaze and Clarity inside one, save and load; each region offers its
    /// own sliders, and only Dehaze needs the analysis.
    func testNewRegionsAndSliders() throws {
        var s = EditSettings()
        s[.mountains].dehaze = 0.5
        s[.buildings].clarity = 0.4
        s[.ground].temperature = 0.2
        s[.subject].exposure = 0.3
        s[.background].clarity = -0.6
        XCTAssertEqual(s.masksInUse, [.subject, .background, .mountains, .ground, .buildings], "the Masks tool's order")
        XCTAssertTrue(s.usesScene)
        XCTAssertTrue(s.usesSubject)
        XCTAssertFalse(s.usesPeople)
        XCTAssertTrue(s.usesMaskDehaze)
        XCTAssertTrue(EditAnalysis.isNeeded(for: s))
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        var clarityOnly = EditSettings()
        clarityOnly[.subject].clarity = 0.5
        XCTAssertFalse(EditAnalysis.isNeeded(for: clarityOnly))
        // People keep their tone and skin its colour: other fields don't stick.
        s[.person].dehaze = 1
        s[.skin].exposure = 1
        XCTAssertTrue(s[.person].isIdentity && s[.skin].isIdentity)
        // Every slider a region offers is one it keeps.
        for region in MaskRegion.allCases {
            for slider in region.sliders {
                var t = EditSettings()
                t[region][keyPath: slider.keyPath] = 0.5
                XCTAssertEqual(t[region][keyPath: slider.keyPath], 0.5, "\(region) \(slider)")
            }
        }
        XCTAssertTrue(MaskRegion.sky.sliders.contains(.dehaze))
        XCTAssertTrue(MaskRegion.mountains.sliders.contains(.dehaze))
        XCTAssertFalse(MaskRegion.person.sliders.contains(.dehaze))
    }

    /// Mountains count only with sky in the picture (a portrait's bokeh reads as mountains);
    /// small detections, and vague ones the model is nowhere sure of, not at all.
    func testMountainsNeedSkyAndGuessesDontCount() {
        func scene(_ coverage: [SceneGroup: Double], confident: [SceneGroup: Double]? = nil) -> SceneMask {
            SceneMask(maps: [:], coverage: coverage, confident: confident ?? coverage, tones: [:], inferenceSeconds: 0)
        }
        XCTAssertFalse(scene([.mountain: 0.5]).has(.mountain))
        XCTAssertTrue(scene([.mountain: 0.3, .sky: 0.2]).has(.mountain))
        XCTAssertFalse(scene([.water: 0.006]).has(.water), "noise")
        XCTAssertFalse(scene([.sky: 0.04], confident: [.sky: 0]).has(.sky), "a vague guess")
        XCTAssertTrue(scene([.window: 0.02], confident: [.window: 0.006]).has(.window), "a room's windows")
    }

    /// The new model's regions: each its own scene group, with its own settings key.
    func testSceneModelRegions() throws {
        XCTAssertEqual(MaskRegion.sceneGroups.count, SceneGroup.allCases.count - 1, "every group but people")
        var s = EditSettings()
        s[.flowers].tint = 0.2
        s[.walls].temperature = -0.3
        s[.windows].exposure = -1
        s[.vehicles].clarity = 0.4
        s[.animals].saturation = 0.1
        XCTAssertEqual(s.masksInUse, [.windows, .flowers, .walls, .vehicles, .animals], "the Masks tool's order")
        XCTAssertEqual(s[.windows].exposure, -1)
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])
        XCTAssertNotNil(saved["layers"])
        XCTAssertTrue(MaskRegion.windows.sliders.contains(.exposure), "Windows brings back a bright view")
        XCTAssertTrue(Acknowledgements.efficientViTLicence.contains("Apache License"), "the model's licence ships")
    }

    /// The background is the subject's inverse, with its own coverage and tones.
    func testBackgroundIsTheSubjectsInverse() throws {
        let w = 64, h = 32
        let values = (0..<(w * h)).map { Float($0 % w < w / 4 ? 1 : 0) }
        let subject = SubjectMask(subject: EditRenderer.lumaImage(values, width: w, height: h), coverage: 0.25,
                                  subjectTones: .empty, backgroundTones: .empty)
        var m = EditMasks(people: nil, scene: nil, sceneError: nil)
        XCTAssertFalse(m.has(.subject) || m.has(.background))
        m.subject = subject
        XCTAssertTrue(m.has(.subject) && m.has(.background))
        XCTAssertEqual(m.coverage(.background) ?? 0, 0.75, accuracy: 1e-9)
        let guide = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let fg = try XCTUnwrap(EditRenderer.maskImage(.subject, masks: m, guide: guide))
        let bg = try XCTUnwrap(EditRenderer.maskImage(.background, masks: m, guide: guide))
        let a = EditRenderer.rgbaFloats(fg, bounds: guide.extent, colorSpace: nil)
        let b = EditRenderer.rgbaFloats(bg, bounds: guide.extent, colorSpace: nil)
        for i in stride(from: 0, to: a.count, by: 4) { XCTAssertEqual(a[i] + b[i], 1, accuracy: 0.02) }
    }

    /// Dehaze in the sky mask clears the sky and leaves the beach alone.
    func testSkyDehazeActsOnlyInTheSky() throws {
        let cg = try landscape()
        let m = try masks(cg)
        let picture = CIImage(cgImage: cg)
        var s = EditSettings()
        s[.sky].dehaze = 1
        let analysis = EditAnalysis.analyze(decoded: picture, settings: s)
        let plain = EditRenderer.finish(picture, settings: EditSettings())
        let edited = EditRenderer.finish(picture, settings: s, analysis: analysis, masks: m)
        let sky = band(edited, from: 0.05, to: 0.25) / band(plain, from: 0.05, to: 0.25)
        let beach = band(edited, from: 0.8, to: 0.95) / band(plain, from: 0.8, to: 0.95)
        XCTAssertLessThan(sky, 0.97, "haze taken off the sky darkens it")
        XCTAssertEqual(beach, 1, accuracy: 0.03, "beach unchanged")
    }

    /// Clarity adds local contrast (a band's spread grows) and negative Clarity softens it.
    func testClarityAddsAndSoftensLocalContrast() throws {
        let picture = CIImage(cgImage: try landscape())
        func spread(_ image: CIImage) -> Float {
            let e = image.extent
            let rect = CGRect(x: e.minX + e.width * 0.25, y: e.minY + e.height * 0.05, width: e.width * 0.5, height: e.height * 0.15).integral
            let px = EditRenderer.rgbaFloats(image, bounds: rect, colorSpace: SRGB.space)
            let lumas: [Float] = stride(from: 0, to: px.count, by: 4).map { (i: Int) -> Float in
                let r: Float = px[i], g: Float = px[i + 1], b: Float = px[i + 2]
                return 0.2126 * r + 0.7152 * g + 0.0722 * b
            }
            let mean: Float = lumas.reduce(0, +) / Float(lumas.count)
            let variance: Float = lumas.map { (l: Float) -> Float in (l - mean) * (l - mean) }.reduce(0, +) / Float(lumas.count)
            return variance.squareRoot()
        }
        let base = spread(picture)
        XCTAssertGreaterThan(spread(EditRenderer.clarity(picture, amount: 1)), base * 1.05)
        XCTAssertLessThan(spread(EditRenderer.clarity(picture, amount: -1)), base * 0.95)
        XCTAssertEqual(EditRenderer.clarity(picture, amount: 1).extent, picture.extent)
    }

    /// The scene model's input is metered from the RAW: a scene's log-average goes to the
    /// target, within the range; the RAW path makes one.
    func testSceneModelInputIsMetered() throws {
        func flat(_ y: Double) -> CIImage {
            CIImage(color: CIColor(red: y, green: y, blue: y, colorSpace: EditRenderer.linearSRGB)!).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        XCTAssertEqual(SceneModelInput.stops(flat(0.03)), log2(SceneModelInput.target / 0.03), accuracy: 0.05)
        XCTAssertEqual(SceneModelInput.stops(flat(0.0005)), SceneModelInput.range.upperBound, "a black frame isn't pushed past the range")
        let image = try XCTUnwrap(SceneModelInput.make(try EditRendererTests().fixture()))
        XCTAssertLessThanOrEqual(max(image.width, image.height), Int(SceneModelInput.longEdge) + 1)
    }

    /// The full RAW path (decode, measure, finish) runs with mask settings on the grey DNG.
    func testRenderFromRAWWithMaskSettings() throws {
        let src = try EditRendererTests().fixture()
        var s = EditSettings()
        s[.sky].exposure = 1
        s[.greenery].temperature = 0.5
        let plain = try EditRenderer.render(src, settings: EditSettings())
        let edited = try EditRenderer.render(src, settings: s)
        XCTAssertEqual(edited.extent, plain.extent)
    }
}
#endif
