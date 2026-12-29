import CoreImage
import simd
import XCTest
@testable import LightsmithKit

final class ZoomedRenderTests: XCTestCase {
    /// A small linear DNG with detail everywhere (stripes, a ramp and a bright patch), so a
    /// misplaced region or a short margin shows.
    static func fixture(width w: Int = 600, height h: Int = 400) throws -> EditRenderer.Source {
        let wb: [Float] = [1.9, 1.0, 1.6]
        let xt1: [Float] = [8458, -2451, -855, -4597, 12447, 2407, -1475, 2482, 6526].map { $0 / 10000 }
        var px = [Float16](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let ramp = 0.03 + 0.4 * Float(x) / Float(w)
                let stripe: Float = (x / 7 + y / 11) % 2 == 0 ? 1.3 : 0.7
                let patch: Float = (w * 380 / 600..<w * 440 / 600).contains(x) && (h * 120 / 400..<h * 170 / 400).contains(y) ? 8 : 1
                for c in 0..<3 {
                    let tint: Float = c == 0 ? 1 + Float(y) / Float(h) : c == 2 ? 2 - Float(y) / Float(h) : 1
                    px[(y * w + x) * 3 + c] = Float16(ramp * stripe * patch * tint / wb[c])
                }
            }
        }
        let exif: [String: Any] = [kCGImagePropertyExifISOSpeedRatings as String: [400]]
        let image = LinearImage(width: w, height: h, samples: .half(px), crop: (0, 0, w, h), wb: wb, camXYZ: xt1,
                                make: "FUJIFILM", model: "X-T1", properties: [kCGImagePropertyExifDictionary as String: exif])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dng")
        try DNGWriter.write(image, to: url, baselineExposure: 0, preview: nil)
        return try EditRenderer.Source(url: url)
    }

    static func pixels(_ image: CIImage, _ rect: CGRect) -> [Float] {
        let w = Int(rect.width), h = Int(rect.height)
        var b = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(image, toBitmap: &b, rowBytes: w * 16, bounds: rect, format: .RGBAf,
                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return b
    }

    func testMatchesTheWholeRenderAndReusesItsDecode() throws {
        let source = try Self.fixture()
        var s = EditSettings()
        s.straighten = 4
        s.crop = .init(x: 0.1, y: 0.05, width: 0.8, height: 0.85)
        s.rotation = 1
        s.mirrored = true
        s.shadows = 0.4
        s.highlights = -0.3
        s.halation = 0.6
        s.vignette = -0.4
        s.detail.clarity = 0.5
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let zoomed = ZoomedRender()
        let region = CGRect(x: 0.3, y: 0.2, width: 0.35, height: 0.3)

        func check(_ s: EditSettings, _ label: String) throws {
            let whole = try EditRenderer.render(source, settings: s, analysis: analysis)
            let part = try zoomed.render(source, settings: s, scale: 1, region: region, analysis: analysis, masks: nil)
            XCTAssertEqual(part.image.extent, whole.extent, label)
            let a = Self.pixels(whole, part.rect), b = Self.pixels(part.image, part.rect)
            let worst = zip(a, b).map { abs($0 - $1) }.max() ?? 1
            // Our DNGs get our noise reduction and RAW Sharpening (`Source.developsDetail`), which
            // lift the rounding between the two renders (0.002 without) on the stripes' hard
            // edges to about 0.005; a misplaced region differs by tenths.
            XCTAssertLessThan(worst, 0.006, "\(label): differs from the whole render by \(worst)")
        }
        try check(s, "first")
        XCTAssertEqual(zoomed.decodes, 1)
        var stock = s
        stock.stock = StockLibrary.all.first { $0.id != s.stock }!.id
        stock.contrast = 0.3
        try check(stock, "another stock")
        XCTAssertEqual(zoomed.decodes, 1, "a stock or contrast change reuses the decode")
        var exposure = stock
        exposure.exposure = 0.5
        try check(exposure, "exposure")
        XCTAssertEqual(zoomed.decodes, 1, "exposure develops from the held light (our DNG, as a RAF on LibRaw)")
        var balance = exposure
        balance.temperature = 4500
        try check(balance, "white balance")
        XCTAssertEqual(zoomed.decodes, 2, "white balance decodes again")
        _ = try zoomed.render(source, settings: balance, scale: 1, region: region.offsetBy(dx: 0.3, dy: 0),
                              analysis: nil, masks: nil)
        XCTAssertEqual(zoomed.decodes, 3, "panning past what's held decodes again")
    }

    /// A render nobody wants any more gives way at the next stage: before reading the file, and
    /// (held) before the finish; a wanted one after it still renders.
    func testAbandonsBetweenStages() throws {
        let source = try Self.fixture()
        let s = EditSettings()
        let zoomed = ZoomedRender()
        let region = CGRect(x: 0.3, y: 0.2, width: 0.35, height: 0.3)
        XCTAssertThrowsError(try zoomed.render(source, settings: s, scale: 1, region: region, analysis: nil, masks: nil,
                                               isCurrent: { false })) { XCTAssertTrue($0 is ZoomedRender.Abandoned) }
        XCTAssertEqual(zoomed.decodes, 0, "read the file for a render nobody wants")
        var asked = 0
        XCTAssertThrowsError(try zoomed.render(source, settings: s, scale: 1, region: region, analysis: nil, masks: nil,
                                               isCurrent: { asked += 1; return asked < 2 })) { XCTAssertTrue($0 is ZoomedRender.Abandoned) }
        XCTAssertEqual(zoomed.decodes, 1)
        _ = try zoomed.render(source, settings: s, scale: 1, region: region, analysis: nil, masks: nil)
        XCTAssertEqual(zoomed.decodes, 1, "the decode read before giving way is held")
    }

    /// Holding two decodes, an edit and Before beside it render in turn without decoding again;
    /// panning replaces each one's area rather than pushing the other out.
    func testTwoHeldDecodesDontDecodeOverEachOther() throws {
        let source = try Self.fixture()
        // White balance, not Exposure: our DNG's Exposure develops from the same held light, so
        // an edit and Before differing only in it would share one decode.
        var edit = EditSettings()
        edit.temperature = 4500
        let before = edit.before
        let zoomed = ZoomedRender()
        zoomed.capacity = 2
        let region = CGRect(x: 0.3, y: 0.2, width: 0.35, height: 0.3)
        for s in [edit, before, edit, before] {
            _ = try zoomed.render(source, settings: s, scale: 0.5, region: region, analysis: nil, masks: nil)
        }
        XCTAssertEqual(zoomed.decodes, 2, "each decoded once")
        let panned = region.offsetBy(dx: 0.3, dy: 0)
        for s in [edit, before, edit, before] {
            _ = try zoomed.render(source, settings: s, scale: 0.5, region: panned, analysis: nil, masks: nil)
        }
        XCTAssertEqual(zoomed.decodes, 4, "panning decodes each once more")
        zoomed.capacity = 1
        var warmer = edit
        warmer.temperature = 4000
        _ = try zoomed.render(source, settings: warmer, scale: 0.5, region: panned, analysis: nil, masks: nil)
        _ = try zoomed.render(source, settings: before, scale: 0.5, region: panned, analysis: nil, masks: nil)
        XCTAssertEqual(zoomed.decodes, 6, "back to one: the next decode lets the others go")
    }

    /// A small measured map (60 × 40, as Vision's): 1 where `inside`.
    static func map(_ inside: (Int, Int) -> Bool) -> CIImage {
        let (w, h) = (60, 40)
        return EditRenderer.lumaImage((0..<(w * h)).map { inside($0 % w, $0 / w) ? 1 : 0 }, width: w, height: h)
    }

    /// Masks from small maps: `person`, skin top right, a subject in the middle.
    static func masks(_ person: CIImage) -> EditMasks {
        var m = EditMasks(people: PeopleMask(person: person, skin: map { x, y in x > 40 && y < 20 }, personCoverage: 0.4,
                                             skinCoverage: 0.1, personTones: .empty),
                          scene: nil, sceneError: nil)
        m.subject = SubjectMask(subject: map { x, y in (15..<45).contains(x) && (8..<32).contains(y) }, coverage: 0.4,
                                subjectTones: .empty, backgroundTones: .empty)
        return m
    }

    /// An edit using those masks and the analysis' base layer.
    static var maskedEdit: EditSettings {
        var s = EditSettings()
        s.shadows = 0.3
        s[.person].exposure = 0.6
        s[.subject].saturation = 0.5
        s[.background].exposure = -0.4
        return s
    }

    /// The masks are made once over the held decode and reused by later edits, giving the same
    /// picture as the whole render; new masks are made again.
    func testHoldsItsMasks() throws {
        let source = try Self.fixture()
        let map = Self.map, masks = Self.masks
        let s = Self.maskedEdit
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let zoomed = ZoomedRender()
        let region = CGRect(x: 0.3, y: 0.2, width: 0.45, height: 0.5)

        func check(_ s: EditSettings, _ m: EditMasks, _ label: String) throws {
            let whole = try EditRenderer.render(source, settings: s, analysis: analysis, masks: m)
            let part = try zoomed.render(source, settings: s, scale: 1, region: region, analysis: analysis, masks: m)
            let a = Self.pixels(whole, part.rect), b = Self.pixels(part.image, part.rect)
            let worst = zip(a, b).map { abs($0 - $1) }.max() ?? 1
            // As `testMatchesTheWholeRenderAndReusesItsDecode`, with the masks' own rounding on top.
            XCTAssertLessThan(worst, 0.008, "\(label): differs from the whole render by \(worst)")
        }
        let first = masks(map { x, _ in x > 34 })
        try check(s, first, "first")
        let made = zoomed.mapsMade
        XCTAssertEqual(made, 3, "the base layer and the person and subject masks (the background is the subject's inverse)")
        var stock = s
        stock.stock = StockLibrary.all.first { $0.id != s.stock }!.id
        stock[.person].exposure = -0.3
        stock[.subject].saturation = -0.5
        try check(stock, first, "another stock and other mask sliders")
        XCTAssertEqual(zoomed.mapsMade, made, "slider changes reuse the masks")
        try check(stock, masks(map { x, _ in x > 20 }), "new masks")
        XCTAssertGreaterThan(zoomed.mapsMade, made, "new masks are made again")
    }

    /// Widened after a render, the whole picture and its masks are held: a pan anywhere at the
    /// same scale is finish-only, and matches the whole render.
    func testWidenedPansDontDecodeOrMakeMasks() throws {
        let source = try Self.fixture()
        let masks = Self.masks(Self.map { x, _ in x > 34 })
        var s = Self.maskedEdit
        s.crop = .init(x: 0.05, y: 0.1, width: 0.9, height: 0.8)
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let zoomed = ZoomedRender()
        let region = CGRect(x: 0.35, y: 0.35, width: 0.3, height: 0.3)
        _ = try zoomed.render(source, settings: s, scale: 1, region: region, analysis: analysis, masks: masks)
        XCTAssertEqual(zoomed.decodes, 1)
        let areaBytes = zoomed.heldBytes
        try zoomed.holdWhole(source, settings: s, scale: 1, analysis: analysis, masks: masks)
        XCTAssertEqual(zoomed.decodes, 2, "the whole picture decoded once")
        XCTAssertGreaterThan(zoomed.heldBytes, areaBytes)
        let made = zoomed.mapsMade
        try zoomed.holdWhole(source, settings: s, scale: 1, analysis: analysis, masks: masks)
        XCTAssertEqual(zoomed.decodes, 2, "already whole: nothing to do")

        let whole = try EditRenderer.render(source, settings: s, analysis: analysis, masks: masks)
        for corner in [CGRect(x: 0, y: 0, width: 0.3, height: 0.3), CGRect(x: 0.7, y: 0.7, width: 0.3, height: 0.3)] {
            let part = try zoomed.render(source, settings: s, scale: 1, region: corner, analysis: analysis, masks: masks)
            let a = Self.pixels(whole, part.rect), b = Self.pixels(part.image, part.rect)
            let worst = zip(a, b).map { abs($0 - $1) }.max() ?? 1
            XCTAssertLessThan(worst, 0.006, "\(corner): differs from the whole render by \(worst)")
        }
        XCTAssertEqual(zoomed.decodes, 2, "pans to the corners: no decode")
        XCTAssertEqual(zoomed.mapsMade, made, "nor masks")

        let small = ZoomedRender()
        small.wholeLimit = zoomed.heldBytes / 2
        _ = try small.render(source, settings: s, scale: 1, region: region, analysis: analysis, masks: masks)
        try small.holdWhole(source, settings: s, scale: 1, analysis: analysis, masks: masks)
        XCTAssertEqual(small.decodes, 1, "past its limit: not held whole")

        let ahead = ZoomedRender()
        try ahead.holdWhole(source, settings: s, scale: 1, analysis: analysis, masks: masks)
        XCTAssertEqual(ahead.decodes, 1, "held whole before any render")
        _ = try ahead.render(source, settings: s, scale: 1, region: region, analysis: analysis, masks: masks)
        XCTAssertEqual(ahead.decodes, 1, "the first zoom: finish-only")
    }

    /// On a RAF on LibRaw, a RAW Sharpening change develops the held light again and keeps the
    /// masks laid over it: no mask is made again, and the picture is as one with masks made
    /// afresh. Needs a RAF (LIGHTSMITH_TEST_RAF, or LIGHTSMITH_SAMPLES=1).
    func testRAWSharpeningKeepsTheMasks() throws {
        guard let url = AutoReference.selectedRAFs.first(where: { $0.pathExtension.uppercased() == "RAF" })
        else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
        if LibRawBacking.needsPreparing(url) { _ = try LibRawBacking.prepare(url) }
        let source = try EditRenderer.Source(url: url)
        guard LibRawBacking.uses(url) else { throw XCTSkip("Not on LibRaw.") }
        let masks = try EditMasks.measure(source)
        var s = EditSettings.unedited(source)
        s[.subject].exposure = 0.3
        s[.background].saturation = -0.3
        XCTAssertTrue(s.needsMasks)
        let region = CGRect(x: 0.4, y: 0.4, width: 0.15, height: 0.15)
        let zoomed = ZoomedRender()
        let before = try zoomed.render(source, settings: s, scale: 1, region: region, analysis: nil, masks: masks)
        let made = zoomed.mapsMade, maps = zoomed.lastMaps
        XCTAssertGreaterThan(made, 0)
        var sharper = s
        sharper.noise = (s.noise ?? source.tunedNoise).map { var n = $0; n.sharpness = n.sharpness > 0.5 ? 0.2 : 0.9; return n }
        let kept = try zoomed.render(source, settings: sharper, scale: 1, region: region, analysis: nil, masks: masks)
        XCTAssertEqual(zoomed.decodes, 1, "developed from the held light")
        let sharpened = zip(Self.pixels(before.image, before.rect), Self.pixels(kept.image, before.rect)).map { abs($0 - $1) }.max() ?? 0
        XCTAssertGreaterThan(sharpened, 0.02, "RAW Sharpening changed the picture")
        XCTAssertEqual(zoomed.mapsMade, made, "the masks kept")
        XCTAssertTrue(zoomed.lastMaps === maps)
        let fresh = try ZoomedRender().render(source, settings: sharper, scale: 1, region: region, analysis: nil, masks: masks)
        let a = Self.pixels(kept.image, kept.rect), b = Self.pixels(fresh.image, kept.rect)
        let diffs = zip(a, b).map { abs($0 - $1) }.sorted()
        let p999 = diffs[diffs.count * 999 / 1000]
        XCTAssertLessThan(p999, 1.0 / 255, "the kept masks differ from fresh ones only at a few edge pixels: 99.9th percentile \(p999)")

        var smoother = sharper
        smoother.noise?.luminance += 0.3
        _ = try zoomed.render(source, settings: smoother, scale: 1, region: region, analysis: nil, masks: masks)
        XCTAssertEqual(zoomed.decodes, 1, "developed from the held light")
        XCTAssertFalse(zoomed.lastMaps === maps, "noise reduction changed: the masks made again")
    }

    /// On a RAF on LibRaw, a render that gives way just after reading the file holds the light
    /// it read: the newer render develops from it, and one with the same edit draws as a fresh
    /// one. Needs a RAF (LIGHTSMITH_TEST_RAF, or LIGHTSMITH_SAMPLES=1).
    func testGivingWayAfterReadingHoldsTheLight() throws {
        guard let url = AutoReference.selectedRAFs.first(where: { $0.pathExtension.uppercased() == "RAF" })
        else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
        if LibRawBacking.needsPreparing(url) { _ = try LibRawBacking.prepare(url) }
        let source = try EditRenderer.Source(url: url)
        guard LibRawBacking.uses(url) else { throw XCTSkip("Not on LibRaw.") }
        let s = EditSettings.unedited(source)
        let region = CGRect(x: 0.4, y: 0.4, width: 0.15, height: 0.15)
        let zoomed = ZoomedRender()
        var asked = 0
        XCTAssertThrowsError(try zoomed.render(source, settings: s, scale: 1, region: region, analysis: nil, masks: nil,
                                               isCurrent: { asked += 1; return asked < 2 })) { XCTAssertTrue($0 is ZoomedRender.Abandoned) }
        XCTAssertEqual(zoomed.decodes, 1)
        let same = try zoomed.render(source, settings: s, scale: 1, region: region, analysis: nil, masks: nil)
        var sharper = s
        sharper.noise = (s.noise ?? source.tunedNoise).map { var n = $0; n.sharpness = n.sharpness > 0.5 ? 0.2 : 0.9; return n }
        _ = try zoomed.render(source, settings: sharper, scale: 1, region: region, analysis: nil, masks: nil)
        XCTAssertEqual(zoomed.decodes, 1, "developed from the light read before giving way")
        let fresh = try ZoomedRender().render(source, settings: s, scale: 1, region: region, analysis: nil, masks: nil)
        let worst = zip(Self.pixels(same.image, same.rect), Self.pixels(fresh.image, same.rect)).map { abs($0 - $1) }.max() ?? 1
        // Developed as it's drawn rather than from half floats in memory: within 2/255.
        XCTAssertLessThan(worst, 2.0 / 255, "the same edit draws as a fresh render")
    }
}

final class InteractiveRenderTests: XCTestCase {
    /// Renders are exact unless built inside `EditRenderer.interactive`; interactive ones take
    /// shortcuts (Texture and Clarity at a reduced size, a capped upsample) that change the
    /// picture only a little.
    func testInteractiveShortcutsOnlyWhereAsked() throws {
        XCTAssertEqual(EditRenderer.quality, .exact)
        let source = try ZoomedRenderTests.fixture(width: 1600, height: 1066)
        var s = EditSettings()
        s.texture = 0.5
        s.clarity = 0.5
        s.highlights = -0.5
        s.shadows = 0.5
        s.dehaze = 0.4
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let exact = try EditRenderer.render(source, settings: s, analysis: analysis)
        let again = try EditRenderer.$quality.withValue(.exact) { try EditRenderer.render(source, settings: s, analysis: analysis) }
        let interactive = try EditRenderer.interactive {
            XCTAssertEqual(EditRenderer.quality, .interactive)
            return try EditRenderer.render(source, settings: s, analysis: analysis)
        }
        XCTAssertEqual(EditRenderer.quality, .exact, "only inside")
        let e = exact.extent
        let a = ZoomedRenderTests.pixels(exact, e), b = ZoomedRenderTests.pixels(again, e)
        let c = ZoomedRenderTests.pixels(interactive, e)
        XCTAssertEqual(zip(a, b).map { abs($0 - $1) }.max(), 0, "exact is exact")
        let diffs = zip(a, c).enumerated().filter { $0.offset % 4 != 3 }.map { abs($0.element.0 - $0.element.1) }
        let mean = diffs.reduce(0, +) / Float(diffs.count)
        XCTAssertGreaterThan(diffs.max() ?? 0, 0, "the shortcuts were taken")
        XCTAssertLessThan(mean, 1 / 255, "close to exact: under a level on average (\(mean * 255))")
    }
}

final class DehazeKernelTests: XCTestCase {
    /// The one-pass Dehaze is the formula, pixel by pixel: d = min(haze map, own haze),
    /// g = 1 / max(1 − ω·d, 0.35) (removing) or 1 − k·d (adding), out = colour·g + A·(1 − g).
    /// (The separate filters it replaced were up to ~3 levels off where removing haze: their
    /// colour curve gave a slightly different g.)
    func testOnePassIsTheFormula() throws {
        let source = try ZoomedRenderTests.fixture()
        var s = EditSettings()
        s.dehaze = 0.5
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let light = try EditRenderer.decode(source, settings: s)
        let haze = EditRenderer.upsample(analysis.darkChannel, guide: light)
        let a = analysis.airlight
        func at(_ image: CIImage, _ x: Int, _ y: Int) -> SIMD3<Double> {
            var b = [Float](repeating: 0, count: 4)
            EditRenderer.context.render(image, toBitmap: &b, rowBytes: 16, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                        format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
            return SIMD3(Double(b[0]), Double(b[1]), Double(b[2]))
        }
        for amount in [0.8, 0.3, -0.5] {
            let out = EditRenderer.dehaze(light, amount: amount, analysis: analysis)
            for (x, y) in [(50, 50), (300, 200), (410, 250), (550, 350), (100, 380)] {
                let c = at(light, x, y), map = at(haze, x, y).x
                let d = min(map, c.x / a.x, c.y / a.y, c.z / a.z)
                let g = amount > 0 ? 1 / max(1 - 0.92 * amount * min(max(d, 0), 1), 0.35) : 1 - 0.6 * -amount * d
                let expected = c * g + a * (1 - g), got = at(out, x, y)
                XCTAssertLessThan(simd_reduce_max(simd_abs(got - expected)), 0.002, "Dehaze \(amount) at (\(x), \(y))")
            }
        }
        // Adding haze has no curve: the same as the filters.
        let e = light.extent
        let kernel = ZoomedRenderTests.pixels(EditRenderer.dehaze(light, amount: -0.5, analysis: analysis), e)
        let filters = ZoomedRenderTests.pixels(EditRenderer.dehazeWithFilters(light, amount: -0.5, analysis: analysis), e)
        XCTAssertLessThan(zip(kernel, filters).map { abs($0 - $1) }.max() ?? 1, 0.25 / 255)
    }
}

final class BlackFrameCheckTests: XCTestCase {
    private static func image(_ r: Double, _ g: Double, _ b: Double, format: CIFormat = .RGBA8) -> CGImage {
        let e = CGRect(x: 0, y: 0, width: 64, height: 48)
        let colour = CIImage(color: CIColor(red: r, green: g, blue: b)).cropped(to: e)
        return EditRenderer.context.createCGImage(colour, from: e, format: format, colorSpace: EditRenderer.displayP3)!
    }

    /// Core Image's black frames read as black; a dark picture, one bright spot, or a half-float
    /// decode with something in it don't.
    func testOnlyAllBlackIsBlack() {
        XCTAssertTrue(ZoomedRender.isBlack(Self.image(0, 0, 0)))
        XCTAssertTrue(ZoomedRender.isBlack(Self.image(0, 0, 0, format: .RGBAh)))
        XCTAssertFalse(ZoomedRender.isBlack(Self.image(0.03, 0.03, 0.03)))
        XCTAssertFalse(ZoomedRender.isBlack(Self.image(0, 0, 0.2, format: .RGBAh)))
        let e = CGRect(x: 0, y: 0, width: 64, height: 48)
        let spot = CIImage(color: .white).cropped(to: CGRect(x: 20, y: 20, width: 8, height: 8))
            .composited(over: CIImage(color: .black).cropped(to: e))
        XCTAssertFalse(ZoomedRender.isBlack(EditRenderer.context.createCGImage(spot, from: e, format: .RGBA8,
                                                                                colorSpace: EditRenderer.displayP3)!))
    }
}
