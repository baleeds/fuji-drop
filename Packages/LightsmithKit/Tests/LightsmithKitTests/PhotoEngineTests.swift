import CoreImage
import XCTest
@testable import LightsmithKit

/// The shared editing engine (`PhotoEngine`, `PhotoEngines`, `RenderLoop`, `EnginePriority`),
/// on the zoomed-render fixture (a small linear DNG) made larger than the analysis size, so
/// preview sizes matter.
final class PhotoEngineTests: XCTestCase {
    private static func source() throws -> EditRenderer.Source {
        try ZoomedRenderTests.fixture(width: 2400, height: 1600)
    }

    /// Dehaze and Highlights/Shadows: both need the analysis.
    private static func edit(_ source: EditRenderer.Source) -> EditSettings {
        var s = EditSettings.unedited(source)
        s.dehaze = 0.4
        s.highlights = -0.5
        s.shadows = 0.3
        return s
    }

    /// `image`'s pixels as 8-bit Display P3 RGBA.
    static func bytes(_ image: CGImage) -> [UInt8] {
        let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                            space: EditRenderer.displayP3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: p, count: image.width * image.height * 4))
    }

    private func maxDifference(_ a: CGImage, _ b: CGImage) -> Int {
        guard a.width == b.width, a.height == b.height else { return .max }
        return zip(Self.bytes(a), Self.bytes(b)).map { abs(Int($0) - Int($1)) }.max() ?? 0
    }

    /// An exact render is the finish of a fresh decode with the settings' own analysis: what
    /// `EditRenderer` gives without the engine, whatever was rendered before (a drag of other
    /// values in between leaves nothing behind).
    func testAnExactRenderDependsOnlyOnTheSettings() throws {
        let source = try Self.source()
        let s = Self.edit(source)
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure)

        let first = try XCTUnwrap(engine.render(.init(settings: s)))
        var dragged = s
        dragged.exposure = 0.8
        dragged.temperature = 4000
        _ = engine.render(.init(settings: dragged, quality: .interactive, allowDecode: false))
        _ = engine.render(.init(settings: dragged))
        let again = try XCTUnwrap(engine.render(.init(settings: s)))
        XCTAssertEqual(maxDifference(first.image, again.image), 0)

        let decoded = try EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let direct = try XCTUnwrap(EditRenderer.cgImage(EditRenderer.finish(decoded, settings: s, analysis: analysis,
                                                                              noise: source.frameNoise)))
        XCTAssertLessThanOrEqual(maxDifference(first.image, direct), 1, "engine against EditRenderer directly")
    }

    /// The preview holds its masks with its decode (`HeldMaps`): made by the first render, reused
    /// by a drag and the exact render after (made at full quality even mid-drag), and the same
    /// picture as `EditRenderer` making them afresh.
    func testThePreviewHoldsItsMasks() throws {
        let source = try Self.source()
        let masks = ZoomedRenderTests.masks(ZoomedRenderTests.map { x, _ in x > 34 })
        var s = ZoomedRenderTests.maskedEdit
        s.baseExposure = EditSettings.unedited(source).baseExposure
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure)
        // A drag first: its maps are still the exact ones.
        var dragged = s
        dragged[.person].exposure = -0.2
        _ = engine.render(.init(settings: dragged, quality: .interactive, masks: masks))
        let made = engine.previewMapsMade
        XCTAssertEqual(made, 3, "the base layer and the person and subject masks")
        let exact = try XCTUnwrap(engine.render(.init(settings: s, masks: masks)))
        XCTAssertEqual(engine.previewMapsMade, made, "the drag's masks reused")

        let decoded = try EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let direct = try XCTUnwrap(EditRenderer.cgImage(EditRenderer.finish(decoded, settings: s, analysis: analysis, masks: masks,
                                                                              noise: source.frameNoise)))
        XCTAssertLessThanOrEqual(maxDifference(exact.image, direct), 2, "held masks against masks made afresh")
    }

    /// The analysis comes from a decode at `EditAnalysis.decodeLongEdge` at every preview size,
    /// so Dehaze and Highlights/Shadows (and Auto) measure the same on the iPhone and a Mac: to
    /// the last bit, whether it's the reading's (the settings decode as it does) or the engine's
    /// own (they don't: Exposure moved).
    func testThePreviewSizeDoesntChangeTheAnalysis() throws {
        let source = try Self.source()
        var moved = Self.edit(source)
        moved.exposure = 0.7
        for (name, s) in [("reading's", Self.edit(source)), ("own", moved)] {
            var reference: EditAnalysis?
            for edge in [EditAnalysis.decodeLongEdge, 1000, 2400] {
                let engine = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: edge)
                let result = try XCTUnwrap(engine.render(.init(settings: s)))
                let label = "\(name) analysis, preview at \(edge)"
                XCTAssertEqual(Double(max(result.image.width, result.image.height)), edge, accuracy: 2, label)
                let analysis = try XCTUnwrap(result.analysis, label)
                XCTAssertTrue(analysis.matches(s), label)
                // At the analysis size the preview's decode is measured; at others, one of its own.
                XCTAssertEqual(engine.analysisDecodeCount, name == "own" && edge != EditAnalysis.decodeLongEdge ? 1 : 0, label)
                guard let ref = reference else { reference = analysis; continue }
                XCTAssertEqual(analysis.airlight, ref.airlight, label)
                XCTAssertEqual(analysis.blackStops, ref.blackStops, label)
                for (map, refMap) in [(analysis.base, ref.base), (analysis.darkChannel, ref.darkChannel)] {
                    XCTAssertEqual(map.extent, refMap.extent, label)
                    let a = EditRenderer.rgbaFloats(map, bounds: map.extent, colorSpace: nil)
                    let b = EditRenderer.rgbaFloats(refMap, bounds: refMap.extent, colorSpace: nil)
                    XCTAssertEqual(zip(a, b).map { abs($0 - $1) }.max() ?? 1, 0, label)
                }
            }
        }
    }

    /// A Mac's zoomed preview made ahead (`preparePreview`) and kept beside the fitted one:
    /// zooming in and back out neither decodes nor makes masks, and the zoomed picture is the
    /// same as one decoded on the spot.
    func testAPreparedZoomedPreviewIsUsedAndKept() throws {
        let source = try Self.source()
        let masks = ZoomedRenderTests.masks(ZoomedRenderTests.map { x, _ in x > 34 })
        var s = ZoomedRenderTests.maskedEdit
        s.baseExposure = EditSettings.unedited(source).baseExposure
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 1800)
        engine.keptPreviewEdges = [1800, 2200]
        _ = try XCTUnwrap(engine.render(.init(settings: s, masks: masks)))
        engine.preparePreview(longEdge: 2200, settings: s, masks: masks, isCurrent: { true })
        let decodes = engine.decodes
        engine.previewLongEdge = 2200
        let zoomed = try XCTUnwrap(engine.render(.init(settings: s, masks: masks)))
        XCTAssertEqual(engine.decodes, decodes, "zoomed in: decoded again")
        XCTAssertEqual(engine.previewMapsMade, 3, "zoomed in: masks made again (beyond the prepared ones)")
        engine.previewLongEdge = 1800
        _ = try XCTUnwrap(engine.render(.init(settings: s, masks: masks)))
        XCTAssertEqual(engine.decodes, decodes, "zoomed out: the fitted decode wasn't kept")

        let fresh = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 2200)
        let direct = try XCTUnwrap(fresh.render(.init(settings: s, masks: masks)))
        XCTAssertEqual(maxDifference(zoomed.image, direct.image), 0, "prepared against decoded on the spot")
    }

    /// A new preview size decodes once, at the next render that may decode; a drag meanwhile
    /// resamples what's held rather than decoding.
    func testANewPreviewSizeDecodesOnceAndNotWhileDragging() throws {
        let source = try Self.source()
        let s = EditSettings.unedited(source)
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure)
        _ = try XCTUnwrap(engine.render(.init(settings: s)))
        XCTAssertEqual(engine.decodes, 1)

        engine.previewLongEdge = 2000
        let dragging = try XCTUnwrap(engine.render(.init(settings: s, quality: .interactive, allowDecode: false)))
        XCTAssertEqual(engine.decodes, 1, "a drag doesn't decode")
        XCTAssertEqual(Double(max(dragging.image.width, dragging.image.height)), 2000, accuracy: 2, "resampled to the new size")

        let exact = try XCTUnwrap(engine.render(.init(settings: s)))
        XCTAssertEqual(engine.decodes, 2)
        XCTAssertEqual(Double(max(exact.image.width, exact.image.height)), 2000, accuracy: 2)
        _ = engine.render(.init(settings: s, scopeRegion: CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)))
        engine.previewLongEdge = 2000
        _ = engine.render(.init(settings: s))
        XCTAssertEqual(engine.decodes, 2, "same size, same decode")
    }

    /// A photo loaded ahead (`preload`) shows without decoding or rendering again.
    func testAPreloadedPhotoRendersWithoutDecoding() throws {
        let source = try Self.source()
        let s = Self.edit(source)
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure)
        engine.preload(settings: s, prime: [.analysis])
        XCTAssertEqual(engine.decodes, 1)
        let shown = try XCTUnwrap(engine.render(.init(settings: s)))
        XCTAssertEqual(engine.decodes, 1)
        let reference = try XCTUnwrap(PhotoEngine(source: source, baseExposure: s.baseExposure).render(.init(settings: s)))
        XCTAssertEqual(maxDifference(shown.image, reference.image), 0)
        XCTAssertGreaterThan(engine.memoryCost, 0)
        engine.releaseMemory()
        XCTAssertLessThan(engine.memoryCost, 30_000_000, "the reading's decode stays; the preview's goes")
    }

    /// Past its budget the pool drops the least recently used engines, never the last used.
    func testThePoolDropsTheLeastRecentlyUsed() throws {
        let urls = try (0..<3).map { _ in try ZoomedRenderTests.fixture(width: 1200, height: 800).url }
        let pool = PhotoEngines(memoryBudget: .max)
        for url in urls {
            let engine = try pool.engine(for: url, baseExposure: { EditSettings.unedited($0).baseExposure })
            _ = engine.render(.init(settings: .unedited(engine.source), scopes: false))
        }
        XCTAssertEqual(pool.loaded, urls)
        _ = pool.engine(for: urls[0])  // used again: now the most recent
        XCTAssertEqual(pool.loaded, [urls[1], urls[2], urls[0]])

        let each = try XCTUnwrap(pool.engine(for: urls[0])).memoryCost
        pool.memoryBudget = each * 2 + each / 2
        XCTAssertEqual(pool.loaded, [urls[2], urls[0]], "the least recent dropped")
        pool.memoryBudget = 0
        XCTAssertEqual(pool.loaded, [urls[0]], "the last used stays whatever it costs")
    }

    /// Prepared at full size, a zoom to "100 %" that asks for a touch less (the view's rounding
    /// and margins) uses it: no file read.
    func testNearlyFullSizeZoomUsesThePreparedFrame() throws {
        let source = try Self.source()
        let s = Self.edit(source)
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure)
        let analysis = engine.analysis(for: s)
        engine.prepareFullSize(settings: s, analysis: analysis, masks: nil, isCurrent: { true })
        let read = engine.zoomedDecodes
        let region = CGRect(x: 0.3, y: 0.2, width: 0.4, height: 0.4)
        let full = s.finishedSize(of: source.size)
        let longEdge = 0.98 * max(region.width * full.width, region.height * full.height)
        _ = try XCTUnwrap(engine.renderDetail(settings: s, region: region, longEdge: longEdge, analysis: analysis, masks: nil))
        XCTAssertEqual(engine.zoomedDecodes, read, "read the file again at 98 % of full size")
    }

    /// The zoomed-in area: the same as rendering the region through `ZoomedRender`, and skipped
    /// when a newer one is wanted.
    func testDetailMatchesTheZoomedRenderAndSkipsStaleOnes() throws {
        let source = try Self.source()
        let s = Self.edit(source)
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure)
        let region = CGRect(x: 0.3, y: 0.2, width: 0.4, height: 0.4)
        XCTAssertNil(engine.renderDetail(settings: s, region: region, analysis: nil, masks: nil, isCurrent: { false }))
        let analysis = engine.analysis(for: s)
        let detail = try XCTUnwrap(engine.renderDetail(settings: s, region: region, analysis: analysis, masks: nil))
        let (finished, px) = try ZoomedRender().render(source, settings: s, scale: 1, region: region, analysis: analysis, masks: nil)
        let direct = try XCTUnwrap(EditRenderer.cgImage(finished.cropped(to: px)))
        XCTAssertEqual(maxDifference(detail.image, direct), 0)
        XCTAssertEqual(detail.rect.minX, region.minX, accuracy: 0.002)
        XCTAssertNotNil(detail.waveformTrace)
    }

    /// A scope area within the zoomed area is measured from its pixels alone; one outside it
    /// isn't measured at all.
    func testDetailMeasuresOnlyItsScopeArea() throws {
        let source = try Self.source()
        let s = Self.edit(source)
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure)
        let region = CGRect(x: 0.3, y: 0.2, width: 0.4, height: 0.4)
        let analysis = engine.analysis(for: s)
        let whole = try XCTUnwrap(engine.renderDetail(settings: s, region: region, analysis: analysis, masks: nil))
        let area = CGRect(x: 0.4, y: 0.3, width: 0.02, height: 0.02)
        let part = try XCTUnwrap(engine.renderDetail(settings: s, region: region, analysis: analysis, masks: nil,
                                                     scopeRegion: area))
        let (wholeCount, partCount) = try (XCTUnwrap(whole.histogram).luma.reduce(0, +), XCTUnwrap(part.histogram).luma.reduce(0, +))
        XCTAssertLessThan(partCount, wholeCount, "fewer pixels measured")
        let outside = try XCTUnwrap(engine.renderDetail(settings: s, region: region, analysis: analysis, masks: nil,
                                                        scopeRegion: CGRect(x: 0.05, y: 0.05, width: 0.1, height: 0.1)))
        XCTAssertNil(outside.histogram)
    }

    /// Background work waits while interactive renders run, and a little after.
    func testBackgroundWorkGivesWayToInteractiveRenders() {
        let started = expectation(description: "render started")
        let renderEnds = Date().addingTimeInterval(0.4)
        DispatchQueue.global().async {
            EnginePriority.interactive {
                started.fulfill()
                Thread.sleep(until: renderEnds)
            }
        }
        wait(for: [started], timeout: 2)
        XCTAssertTrue(EnginePriority.interactiveInFlight)
        // Not background: doesn't wait.
        let t0 = Date()
        EnginePriority.yield()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.05)
        // Background: waits for the render, then `quiet`.
        EnginePriority.background { EnginePriority.yield() }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(renderEnds), EnginePriority.quiet - 0.02)
        XCTAssertFalse(EnginePriority.interactiveInFlight)
    }

    /// The newest state wins: requests made while a render runs become one more render, of the
    /// state at that moment.
    @MainActor
    func testTheRenderLoopRendersTheNewestState() async {
        var state = 0
        var delivered: [Int] = []
        let done = expectation(description: "last state rendered")
        let loop = RenderLoop<Int>(
            makeJob: {
                let value = state
                return {
                    Thread.sleep(forTimeInterval: 0.05)
                    return value
                }
            },
            deliver: { value in
                delivered.append(value)
                if value == 10 { done.fulfill() }
            })
        for i in 1...10 {
            state = i
            loop.setNeedsRender()
            try? await Task.sleep(for: .milliseconds(5))
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(delivered.last, 10)
        XCTAssertLessThan(delivered.count, 6, "states in between skipped: \(delivered)")
        XCTAssertEqual(delivered, delivered.sorted())
    }
}

final class AnalysisDetailTests: XCTestCase {
    /// On a RAF on LibRaw, the analysis' decode is too small for our noise reduction and RAW
    /// Sharpening: it fits settings that differ only in those, and in nothing else that decodes.
    /// Needs a RAF (LIGHTSMITH_TEST_RAF, or LIGHTSMITH_SAMPLES=1).
    func testRAFAnalysisFitsRAWSharpeningAndNoiseReduction() throws {
        guard let url = AutoReference.selectedRAFs.first(where: { $0.pathExtension.uppercased() == "RAF" })
        else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
        if LibRawBacking.needsPreparing(url) { _ = try LibRawBacking.prepare(url) }
        let source = try EditRenderer.Source(url: url)
        XCTAssertTrue(source.analysisSkipsDetail)
        var s = EditSettings.unedited(source)
        s.noise = source.tunedNoise
        let analysis = try EditAnalysis.analyze(source, settings: s)
        var sharper = s
        sharper.noise?.sharpness = 0.95
        sharper.noise?.radius = 1.4
        sharper.noise?.luminance = 0.6
        XCTAssertTrue(analysis.matches(sharper), "RAW Sharpening and noise reduction: measures the same")
        var colour = s
        colour.noise?.color = (s.noise?.color ?? 0) + 0.3
        XCTAssertFalse(analysis.matches(colour), "colour noise reduction reaches the small decode")
        var brighter = sharper
        brighter.exposure += 0.5
        XCTAssertFalse(analysis.matches(brighter))
    }

    /// Anything else (here a linear DNG) is measured again for any noise change.
    func testOtherRAWsMeasureAgain() throws {
        let source = try ZoomedRenderTests.fixture()
        XCTAssertFalse(source.analysisSkipsDetail)
        var s = EditSettings.unedited(source)
        s.noise = EditSettings.Noise(luminance: 0.2, color: 0.3, sharpness: 0.2)
        let analysis = try EditAnalysis.analyze(source, settings: s)
        var sharper = s
        sharper.noise?.sharpness = 0.9
        XCTAssertFalse(analysis.matches(sharper))
    }
}
