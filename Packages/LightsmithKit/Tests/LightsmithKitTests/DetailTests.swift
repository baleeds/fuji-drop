import CoreImage
import ImageIO
@testable import LightsmithKit
import XCTest

/// Detail by region (`EditDetail.swift`, `docs/NOISE-PLAN.md`): Texture, edge-aware Clarity and
/// Sharpening in a mask, held back on noisy frames; older edits keep the unsharp Clarity.
final class DetailTests: XCTestCase {
    func testOlderEditsKeepTheUnsharpClarity() throws {
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":12,"sky":{"clarity":0.3}}"#.utf8)))
        XCTAssertTrue(old.unsharpClarity)
        XCTAssertFalse(EditSettings().unsharpClarity)
        var new = EditSettings()
        new[.greenery] = .init(clarity: 0.2, texture: 0.4, sharpening: -0.3)
        let back = try XCTUnwrap(EditSettings.decode(try new.encoded()))
        XCTAssertFalse(back.unsharpClarity)
        XCTAssertEqual(back[.greenery], new[.greenery])
        // An old edit saved again keeps rendering as it did.
        XCTAssertTrue(try XCTUnwrap(EditSettings.decode(try old.encoded())).unsharpClarity)
    }

    func testWholeFrameDetailAndHairAreSavedAndListed() throws {
        var s = EditSettings()
        (s.texture, s.clarity, s.sharpening, s.faceHair) = (0.3, -0.2, 0.4, 0.5)
        let back = try XCTUnwrap(EditSettings.decode(try s.encoded()))
        XCTAssertEqual([back.texture, back.clarity, back.sharpening, back.faceHair], [0.3, -0.2, 0.4, 0.5])
        XCTAssertTrue(s.usesFaces, "Hair needs the face parts")
        XCTAssertFalse(s.usesMasks, "the whole frame's detail needs no masks")
        let changes = AutoAdjust.changes(from: EditSettings(), to: s, asShot: (5000, 0))
        XCTAssertEqual(changes.first { $0.tool == "Detail" && $0.name == "Texture" }?.after, "+30")
        XCTAssertEqual(changes.first { $0.tool == "Face Enhance" && $0.name == "Hair" }?.after, "50")
    }

    /// The Detail tool's Texture acts on the whole frame through the render, less on a noisy one.
    func testWholeFrameTextureInTheRender() throws {
        let picture = ridge(width: 604)
        var s = EditSettings()
        let plain = swing(EditRenderer.finish(picture, settings: s))
        s.texture = 1
        let crisp = swing(EditRenderer.finish(picture, settings: s))
        let noisy = swing(EditRenderer.finish(picture, settings: s, noise: FrameNoise(iso: 6400, points: .standard)))
        XCTAssertGreaterThan(crisp, plain * 1.3)
        XCTAssertLessThan(noisy, crisp)
    }

    /// A mask's detail adds to the whole frame's before the one pass: equal and opposite is none.
    func testMaskDetailAddsToTheWholeFrames() throws {
        let whole = EditSettings.MaskAdjustments(clarity: 0.02, texture: 0.08)
        let sky = EditSettings.MaskAdjustments(clarity: 0.03, texture: -0.05, sharpening: -0.05)
        let net = sky.addingDetail(whole)
        XCTAssertEqual(net.texture, 0.03, accuracy: 1e-12)
        XCTAssertEqual(net.clarity, 0.05, accuracy: 1e-12)
        XCTAssertEqual(net.sharpening, -0.05, accuracy: 1e-12)
        let cancel = EditSettings.MaskAdjustments(texture: -0.08).addingDetail(.init(texture: 0.08))
        XCTAssertFalse(cancel.usesDetail)
        let picture = ridge()
        // Within half-float rounding (the bands hold the picture once, in the working format).
        let cancelled = row(try bands(picture, whole).apply(cancel)), original = row(picture)
        XCTAssertEqual(cancelled.count, original.count)
        XCTAssertLessThan(zip(cancelled, original).map { abs($0 - $1) }.max() ?? 1, 0.001)
    }

    /// The Subject's and the Background's detail stop at skin, so the save measures face parts
    /// (exact skin) as the editor does; scene masks are already less the people.
    func testSubjectDetailMeasuresFaceParts() throws {
        var s = EditSettings()
        s[.sky].texture = 0.3
        XCTAssertFalse(s.needsFaceParts)
        s[.subject].texture = 0.3
        XCTAssertTrue(s.needsFaceParts)
        var b = EditSettings()
        b[.background].sharpening = -0.2
        XCTAssertTrue(b.needsFaceParts)
        // An old edit's mask Clarity is the unsharp one, applied without the carve-out.
        var old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":12,"subject":{"clarity":0.3}}"#.utf8)))
        XCTAssertFalse(old.needsFaceParts)
        old[.subject].texture = 0.1
        XCTAssertTrue(old.needsFaceParts)
    }

    /// A mask's detail leaves skin alone (Face Enhance's) and acts on the rest of the mask; an old
    /// edit's mask Texture goes through the same path.
    func testSubjectDetailStopsAtSkin() throws {
        let picture = ridge()
        let (w, h) = (Int(picture.extent.width), Int(picture.extent.height))
        let whole = EditRenderer.lumaImage([Float](repeating: 1, count: w * h), width: w, height: h)
        // Skin is the textured left half.
        let left = EditRenderer.lumaImage((0..<(w * h)).map { Float($0 % w < w / 2 ? 1 : 0) }, width: w, height: h)
        var masks = EditMasks(people: nil, scene: nil, sceneError: nil)
        masks.subject = SubjectMask(subject: whole, coverage: 1, subjectTones: .empty, backgroundTones: .empty)
        let noSkin = EditRenderer.lumaImage([Float](repeating: 0, count: w * h), width: w, height: h)
        func people(skin: CIImage) -> PeopleMask {
            PeopleMask(person: whole, skin: skin, personCoverage: 1, skinCoverage: 0.5, personTones: .empty)
        }
        var s = EditSettings()
        let plain = swing(EditRenderer.finish(picture, settings: s, masks: masks))
        s[.subject].texture = 1
        masks = EditMasks(people: people(skin: noSkin), scene: nil, sceneError: nil, subject: masks.subject)
        let crisp = swing(EditRenderer.finish(picture, settings: s, masks: masks))
        XCTAssertGreaterThan(crisp, plain * 1.3, "Texture acts where there's no skin")
        masks = EditMasks(people: people(skin: left), scene: nil, sceneError: nil, subject: masks.subject)
        XCTAssertEqual(swing(EditRenderer.finish(picture, settings: s, masks: masks)), plain, accuracy: 0.002,
                       "skin is left alone")
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":12,"subject":{"texture":1}}"#.utf8)))
        XCTAssertTrue(old.unsharpClarity)
        masks = EditMasks(people: people(skin: noSkin), scene: nil, sceneError: nil, subject: masks.subject)
        XCTAssertGreaterThan(swing(EditRenderer.finish(picture, settings: old, masks: masks)), plain * 1.3,
                             "an old edit's mask Texture goes through the bands")
    }

    /// Overlapping masks add up, applied once: two masks of +0.3 over the same pixels are +0.6,
    /// and a mask over half the frame adds only there.
    func testOverlappingMasksDetailAddsUp() throws {
        let picture = ridge()
        let (w, h) = (Int(picture.extent.width), Int(picture.extent.height))
        let all = EditRenderer.lumaImage([Float](repeating: 1, count: w * h), width: w, height: h)
        let third = EditSettings.MaskAdjustments(texture: 0.3), most = EditSettings.MaskAdjustments(texture: 0.6)
        let b = try bands(picture, most)
        var two = DetailAmounts(whole: .init())
        two.masked = b.adding(third, mask: all, to: b.adding(third, mask: all, to: nil))
        var one = DetailAmounts(whole: .init())
        one.masked = b.adding(most, mask: all, to: nil)
        let summed = swing(b.apply(two))
        XCTAssertEqual(summed, swing(b.apply(one)), accuracy: 0.001)
        XCTAssertEqual(summed, swing(b.apply(DetailAmounts(whole: most))), accuracy: 0.001, "the same as the whole frame's")
        XCTAssertGreaterThan(summed, swing(b.apply(DetailAmounts(whole: third))) + 0.005)
    }

    func testTextureAndSharpeningAloneUseTheMasks() {
        var s = EditSettings()
        s[.sky].texture = -0.4
        XCTAssertTrue(s.usesMasks)
        XCTAssertEqual(s.masksInUse, [.sky])
    }

    func testNoisyFramesGetLessDetail() {
        let limit = { (iso: Double?, exposure: Double) in DetailTuning.noiseLimit(iso.map { FrameNoise(iso: $0, points: .standard) }, exposure: exposure) }
        XCTAssertEqual(limit(nil, 0), 1)
        XCTAssertEqual(limit(400, 0), 1)
        XCTAssertEqual(limit(800, 0), 1)
        XCTAssertEqual(limit(800, 1), limit(1600, 0), accuracy: 1e-9, "pushing a stop is a stop more ISO")
        XCTAssertEqual(limit(1600, -1), limit(1600, 0), "darkening doesn't clean it")
        XCTAssertEqual(limit(6400, 0), DetailNoise.standard.noisyShare, accuracy: 1e-9)
        XCTAssertEqual(limit(25600, 0), DetailNoise.standard.noisyShare, accuracy: 1e-9)
        XCTAssertLessThan(limit(3200, 0), limit(1600, 0))
    }

    /// A camera's own points move where detail is held back.
    func testCameraDetailNoisePoints() {
        let clean = DetailNoise(cleanISO: 1600, noisyISO: 12800, noisyShare: 0.3)
        XCTAssertEqual(DetailTuning.noiseLimit(FrameNoise(iso: 1600, points: clean), exposure: 0), 1)
        XCTAssertEqual(DetailTuning.noiseLimit(FrameNoise(iso: 12800, points: clean), exposure: 0), 0.3, accuracy: 1e-9)
        XCTAssertLessThan(DetailTuning.noiseLimit(FrameNoise(iso: 1600, points: .standard), exposure: 0), 1)
    }

    /// A strong edge (dark ridge against bright sky) with fine texture on the dark side.
    private func ridge(width: Int = 600, height: Int = 200, textured: Bool = true) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let v: Float = x < width / 2 ? 0.04 * (1 + (textured ? 0.5 : 0) * Float((x / 2 + y / 2) % 2)) : 0.6
                (px[i], px[i + 1], px[i + 2]) = (v, v, v)
            }
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                       format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
    }

    /// The fine texture's swing on the dark side, away from the edge.
    private func swing(_ image: CIImage) -> Float { let r = row(image)[40..<200]; return r.max()! - r.min()! }

    /// Encoded luminance along the middle row.
    private func row(_ image: CIImage) -> [Float] {
        let e = image.extent
        let px = EditRenderer.rgbaFloats(image, bounds: CGRect(x: e.minX, y: e.midY.rounded(), width: e.width, height: 1), colorSpace: SRGB.space)
        return stride(from: 0, to: px.count, by: 4).map { 0.2126 * px[$0] + 0.7152 * px[$0 + 1] + 0.0722 * px[$0 + 2] }
    }

    private func bands(_ picture: CIImage, _ a: EditSettings.MaskAdjustments, iso: Double? = nil) throws -> EditRenderer.DetailBands {
        try XCTUnwrap(EditRenderer.DetailBands(picture, using: [a], noiseLimit: DetailTuning.noiseLimit(iso.map { FrameNoise(iso: $0, points: .standard) }, exposure: 0)))
    }

    /// The bright side next to the edge: the unsharp Clarity lifts it (a halo), the edge-aware
    /// one hardly does.
    func testClarityNoLongerHalosAStrongEdge() throws {
        let picture = ridge()
        let a = EditSettings.MaskAdjustments(clarity: 1)
        let before = row(picture), edge = Int(picture.extent.width) / 2
        let classic = row(EditRenderer.clarity(picture, amount: 1))
        let aware = row(try bands(picture, a).apply(a))
        func halo(_ r: [Float]) -> Float { (edge..<(edge + 12)).map { abs(r[$0] - before[$0]) }.max()! }
        print(String(format: "Halo beside the edge: unsharp %.3f, edge-aware %.3f", halo(classic), halo(aware)))
        XCTAssertGreaterThan(halo(classic), 0.02)
        XCTAssertLessThan(halo(aware), halo(classic) / 3)
    }

    /// Fine texture's swing (dark side, away from the edge) grows with Texture, shrinks with
    /// negative Texture, and grows less on a noisy frame.
    func testTextureCrispsAndSoftens() throws {
        let picture = ridge()
        let base = swing(picture)
        let up = EditSettings.MaskAdjustments(texture: 1), down = EditSettings.MaskAdjustments(texture: -1)
        let crisp = swing(try bands(picture, up).apply(up))
        let soft = swing(try bands(picture, down).apply(down))
        let noisy = swing(try bands(picture, up, iso: 6400).apply(up))
        print(String(format: "Texture swing: %.3f, +1 %.3f, −1 %.3f, +1 at ISO 6400 %.3f", base, crisp, soft, noisy))
        XCTAssertGreaterThan(crisp, base * 1.5)
        XCTAssertLessThan(soft, base * 0.6)
        XCTAssertLessThan(noisy, crisp)
        XCTAssertGreaterThan(noisy, base)
    }

    /// Negative Texture evens out small colour blotches but keeps a real colour edge; positive
    /// Texture leaves colour alone.
    func testNegativeTextureEvensOutColourBlotches() throws {
        try blotches(0.004, smoothed: true)
        // Five times stronger: real colour detail, kept.
        try blotches(0.02, smoothed: false)
    }

    private func blotches(_ amplitude: Float, smoothed expectSmoothed: Bool) throws {
        let w = 606 + Int(amplitude * 1000), h = 120
        var px = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                // Left: blue sky with faint colour blotches (2 px cells: the window here is 7 px);
                // right: red.
                let blotch: Float = ((x / 2 + y / 2) % 2 == 0) ? amplitude : -amplitude
                let c: (Float, Float, Float) = x < w / 2 ? (0.20 + blotch, 0.35, 0.60 - blotch) : (0.60, 0.15, 0.12)
                (px[i], px[i + 1], px[i + 2]) = c
            }
        }
        let picture = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16,
                              size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        func redBlue(_ image: CIImage) -> [Float] {
            let e = image.extent
            let p = EditRenderer.rgbaFloats(image, bounds: CGRect(x: e.minX, y: e.midY.rounded(), width: e.width, height: 1), colorSpace: SRGB.space)
            return stride(from: 0, to: p.count, by: 4).map { p[$0] - p[$0 + 2] }
        }
        func swing(_ r: [Float]) -> Float { let part = r[60..<240]; return part.max()! - part.min()! }
        let soft = EditSettings.MaskAdjustments(texture: -0.4), crisp = EditSettings.MaskAdjustments(texture: 0.4)
        let before = redBlue(picture)
        let smoothed = redBlue(try bands(picture, soft).apply(soft))
        let untouched = redBlue(try bands(picture, crisp).apply(crisp))
        print(String(format: "Colour blotches ±%.3f: %.4f, Texture −40 %.4f, +40 %.4f", amplitude, swing(before), swing(smoothed), swing(untouched)))
        if expectSmoothed {
            XCTAssertLessThan(swing(smoothed), swing(before) * 0.5)
        } else {
            XCTAssertGreaterThan(swing(smoothed), swing(before) * 0.8)
        }
        XCTAssertEqual(swing(untouched), swing(before), accuracy: swing(before) * 0.1)
        // The edge between blue and red stays where it was, as sharp.
        let edge = w / 2
        XCTAssertEqual(smoothed[edge] - smoothed[edge - 1], before[edge] - before[edge - 1], accuracy: 0.05)
    }

    func testSharpeningCrispsAndSoftensAndKeepsTheExtent() throws {
        // Its own size: Core Image mixes up same-sized images made from memory across tests.
        let picture = ridge(width: 602, textured: false)
        let up = EditSettings.MaskAdjustments(sharpening: 1), down = EditSettings.MaskAdjustments(sharpening: -1)
        let crisp = try bands(picture, up).apply(up), soft = try bands(picture, down).apply(down)
        let edge = Int(picture.extent.width) / 2
        // The edge's contrast a pixel either side: overshoot raises it, softening lowers it.
        func step(_ image: CIImage) -> Float { let r = row(image); return r[edge] - r[edge - 1] }
        print(String(format: "Edge step: %.3f, sharpened %.3f, softened %.3f", step(picture), step(crisp), step(soft)))
        XCTAssertGreaterThan(step(crisp), step(picture))
        XCTAssertLessThan(step(soft), step(picture))
        XCTAssertEqual(crisp.extent, picture.extent)
    }

    /// Detail blended by a mask: nothing outside it.
    func testDetailActsInsideItsMaskOnly() throws {
        let picture = ridge()
        // A mask that's the top rows only.
        let a = EditSettings.MaskAdjustments(texture: 1)
        let applied = try bands(picture, a).apply(a)
        let mask = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 150, width: 600, height: 50))
            .composited(over: CIImage(color: .black).cropped(to: picture.extent))
        let out = EditRenderer.blend(applied, over: picture, mask: mask)
        XCTAssertEqual(row(out), row(picture), "untouched outside the mask")
    }
}

/// Detail at 100 % on the owner's landscapes, for looking at: each variant side by side in a
/// few crops (`build/detail-sheets/`). Needs LIGHTSMITH_SAMPLES=1.
final class DetailSheetTests: XCTestCase {
    func testDetailSheets() throws {
        let urls = DetailSamples.urls(default: "DSCF0176,DSCF3099,DSCF2828,DSCF1737")
        try XCTSkipIf(urls.isEmpty, "no samples (LIGHTSMITH_SAMPLES=1)")
        let landscape: [MaskRegion] = [.greenery, .ground, .mountains, .subject]
        let variants: [(String, (inout EditSettings) -> Void)] = [
            ("none", { _ in }),
            ("texture +60", { s in for r in landscape { s[r].texture = 0.6 } }),
            ("sharpening +60", { s in for r in landscape { s[r].sharpening = 0.6 } }),
            ("clarity +50 unsharp", { s in s.unsharpClarity = true; for r in landscape { s[r].clarity = 0.5 } }),
            ("clarity +50 edge-aware", { s in for r in landscape { s[r].clarity = 0.5 } }),
            ("sky texture −60", { s in s[.sky].texture = -0.6 }),
            ("everywhere texture −60, sharpening −60", { s in
                for r in MaskRegion.allCases where r.sliders.contains(.texture) { s[r].detail = .init(texture: -0.6, sharpening: -0.6) }
            }),
            ("hair 100", { s in s.faceHair = 1 }),
            ("all three +50", { s in for r in landscape { s[r].detail = .init(clarity: 0.5, texture: 0.5, sharpening: 0.5) } }),
        ]
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let start = AutoReference.edit(for: url) ?? EditSettings.unedited(source)
            let masks = try EditMasks.measure(source)
            print("\(url.lastPathComponent): ISO \(source.iso ?? 0), noise limit \(DetailTuning.noiseLimit(source.frameNoise, exposure: start.exposure))")
            var renders: [CIImage] = []
            for (name, change) in variants {
                var s = start
                change(&s)
                let t0 = Date()
                let image = try EditRenderer.render(source, settings: s, masks: masks).insertingIntermediate()
                _ = EditRenderer.cgImage(image)  // the whole frame, for its time
                renders.append(image)
                print(String(format: "  %@: %.2f s", name, Date().timeIntervalSince(t0)))
            }
            var centres = [(0.5, 0.39), (0.3, 0.55), (0.7, 0.7)]
            if let hair = DetailSamples.faceTop(masks, down: 0) { centres.append(hair) }
            for (i, centre) in centres.enumerated() {
                try DetailSamples.writeStrip(renders, at: centre, side: 200, name: "\(url.deletingPathExtension().lastPathComponent)-\(i)")
            }
        }
        print("Columns: " + variants.map(\.0).joined(separator: " | "))
    }
}

/// How much noise each sample has after Apple's tuned noise reduction (`NoiseTuning`), by ISO:
/// in the flattest 32 px blocks of three full-size crops, the spread of encoded luminance less
/// its 3×3 mean. For per-region noise reduction's threshold. Needs LIGHTSMITH_SAMPLES=1.
final class NoiseProbeTests: XCTestCase {
    func testNoiseByISO() throws {
        let urls = AutoReference.rafs.filter { $0.pathExtension.uppercased() == "RAF" }
        try XCTSkipIf(urls.count < 2, "no samples (LIGHTSMITH_SAMPLES=1)")
        let rows: [(String, Double, Double, Double)] = try AutoReference.eachPhoto(urls) { url in
            let source = try EditRenderer.Source(url: url)
            let s = EditSettings.unedited(source)
            let image = try EditRenderer.render(source, settings: s)
            let e = image.extent, side = 768.0
            let encoded = image.applyingFilter("CILinearToSRGBToneCurve")
            let residual = encoded.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            var blocks: [Float] = []
            for (cx, cy) in [(0.5, 0.25), (0.3, 0.5), (0.7, 0.75)] {
                let crop = CGRect(x: e.minX + e.width * cx - side / 2, y: e.minY + e.height * cy - side / 2, width: side, height: side).integral
                let px = EditRenderer.rgbaFloats(residual, bounds: crop, colorSpace: nil)
                let w = Int(crop.width)
                func l(_ x: Int, _ y: Int) -> Float { px[(y * w + x) * 4 + 1] }
                for by in stride(from: 1, to: w - 33, by: 32) {
                    for bx in stride(from: 1, to: w - 33, by: 32) {
                        var sum: Float = 0, sq: Float = 0, mean: Float = 0
                        for y in by..<(by + 32) {
                            for x in bx..<(bx + 32) {
                                var m: Float = 0
                                for dy in -1...1 { for dx in -1...1 { m += l(x + dx, y + dy) } }
                                let r = l(x, y) - m / 9
                                (sum, sq, mean) = (sum + r, sq + r * r, mean + l(x, y))
                            }
                        }
                        let n: Float = 1024
                        // Mid-tones only: clipped blocks have no noise to see.
                        if mean / n > 0.15, mean / n < 0.9 { blocks.append((sq / n - (sum / n) * (sum / n)).squareRoot()) }
                    }
                }
            }
            blocks.sort()
            let flat = blocks.isEmpty ? 0 : Double(blocks[blocks.count / 10])
            // The residual of a 3×3 mean keeps √(8/9) of white noise's spread.
            return (url.deletingPathExtension().lastPathComponent, source.iso ?? 0, s.exposure, flat / (8.0 / 9).squareRoot())
        }
        for r in rows.sorted(by: { $0.1 < $1.1 }) {
            print(String(format: "%@ ISO %5.0f: noise σ %.4f (encoded luminance)", r.0, r.1, r.3))
        }
    }
}

/// Auto's detail at 100 %, for judging whether it looks overcooked: untouched | Auto without
/// its detail | Auto, at 2× (`build/detail-sheets/auto-*.png`), in the middle of the sky,
/// greenery and mountains and at the top of the first face. Needs LIGHTSMITH_SAMPLES=1.
final class AutoDetailSheetTests: XCTestCase {
    func testAutoDetailSheets() throws {
        let urls = DetailSamples.urls(default: DetailSamples.autoPhotos)
        try XCTSkipIf(urls.isEmpty, "no samples (LIGHTSMITH_SAMPLES=1)")
        for url in urls {
            let name = url.deletingPathExtension().lastPathComponent
            let (source, start, masks, auto) = try DetailSamples.auto(url)
            var plain = auto.settings
            (plain.detail, plain.faceHair) = (.init(), 0)
            for r in MaskRegion.allCases { plain[r].detail = .init() }
            let renders = try [start, plain, auto.settings].map {
                try EditRenderer.render(source, settings: $0, masks: masks).insertingIntermediate()
            }
            print("\(name): " + (auto.notes.last ?? ""))
            var centres: [(String, (Double, Double))] = []
            for (label, group) in [("sky", SceneGroup.sky), ("greenery", .vegetation), ("mountains", .mountain)] {
                if let map = masks.scene?.maps[group], let cell = DetailSamples.surestCell(map) { centres.append((label, cell)) }
            }
            if let hair = DetailSamples.faceTop(masks, down: 0.1) { centres.append(("hair", hair)) }
            for (label, centre) in centres {
                try DetailSamples.writeStrip(renders, at: centre, side: 240, name: "auto-\(name)-\(label)")
            }
        }
    }
}

/// Full-size JPEGs of Auto's edit (`build/detail-sheets/auto-full-*.jpg`), as a save would
/// render them, for looking at whole. DETAIL_PHOTOS picks the photos. Needs LIGHTSMITH_SAMPLES=1.
final class AutoFullSizeTests: XCTestCase {
    func testAutoFullSize() throws {
        let urls = DetailSamples.urls(default: DetailSamples.autoPhotos)
        try XCTSkipIf(urls.isEmpty, "no samples (LIGHTSMITH_SAMPLES=1)")
        // One at a time: each full-size render holds a few hundred MB.
        for url in urls {
            let (source, _, masks, auto) = try DetailSamples.auto(url)
            let cg = try XCTUnwrap(EditRenderer.cgImage(try EditRenderer.render(source, settings: auto.settings, masks: masks)))
            let out = try DetailSamples.folder().appendingPathComponent("auto-full-\(url.deletingPathExtension().lastPathComponent).jpg")
            try RAWRenderer.writeJPEG(cg, metadataFrom: url, to: out, quality: 0.92)
            print("\(out.lastPathComponent): \(cg.width)×\(cg.height); " + auto.notes.joined(separator: "; "))
        }
    }
}

/// The sky's mottling in Auto's picture: brightness vs colour, in the surest sky cell's 240 px
/// crop at full size: the spread of L* and of a*b* at blotch size (a 3 px mean less a 25 px one).
/// DETAIL_PHOTOS picks the photos. Needs LIGHTSMITH_SAMPLES=1.
final class SkyMottleProbeTests: XCTestCase {
    func testSkyMottle() throws {
        let urls = DetailSamples.urls(default: "DSCF0176,DSCF1945")
        try XCTSkipIf(urls.isEmpty, "no samples (LIGHTSMITH_SAMPLES=1)")
        for url in urls {
            let (source, start, masks, result) = try DetailSamples.auto(url)
            let auto = result.settings
            guard let map = masks.scene?.maps[.sky], let (cx, cy) = DetailSamples.surestCell(map, floor: 0) else { continue }
            var plainSky = auto, noSat = auto, soft = auto
            plainSky[.sky] = .init()
            noSat[.sky].saturation = 0
            soft[.sky].texture = -0.4
            let variants = [("untouched", start), ("Auto, sky untouched", plainSky), ("Auto", auto),
                            ("Auto, sky saturation 0", noSat), ("Auto, sky texture -40", soft)]
            for (label, s) in variants {
                let image = try EditRenderer.render(source, settings: s, masks: masks)
                let e = image.extent, side = 240.0
                let crop = CGRect(x: e.minX + e.width * cx - side / 2, y: e.minY + e.height * (1 - cy) - side / 2, width: side, height: side).integral
                func lab(_ radius: Double) -> [SIMD3<Double>] {
                    let px = EditRenderer.rgbaFloats(image.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: radius]).cropped(to: e),
                                                     bounds: crop, colorSpace: SRGB.space)
                    return stride(from: 0, to: px.count, by: 4).map { SRGB.lab(Double(px[$0]), Double(px[$0 + 1]), Double(px[$0 + 2])) }
                }
                let blotches = zip(lab(3), lab(25)).map { $0 - $1 }
                func sd(_ v: [Double]) -> Double { let m = v.reduce(0, +) / Double(v.count); return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot() }
                print(String(format: "%@ %@: blotches L* ± %.2f, a*b* ± %.2f", url.deletingPathExtension().lastPathComponent, label,
                             sd(blotches.map(\.x)), hypot(sd(blotches.map(\.y)), sd(blotches.map(\.z)))))
            }
        }
    }
}

/// The sample-photo probes' shared parts.
private enum DetailSamples {
    static let autoPhotos = "DSCF0176,DSCF3099,DSCF1945,DSCF4840,DSCF0267,DSCF9535"

    /// The samples DETAIL_PHOTOS names (comma-separated), else `names`.
    static func urls(default names: String) -> [URL] {
        let photos = (ProcessInfo.processInfo.environment["DETAIL_PHOTOS"] ?? names).split(separator: ",").map(String.init)
        return AutoReference.rafs.filter { photos.contains($0.deletingPathExtension().lastPathComponent) }
    }

    /// `build/detail-sheets/`, made if needed.
    static func folder() throws -> URL {
        let folder = FilmPathProbeTests.repoRoot.appendingPathComponent("build/detail-sheets", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Auto on the unedited photo, with the masks it used.
    static func auto(_ url: URL) throws -> (EditRenderer.Source, EditSettings, EditMasks, AutoAdjust.Result) {
        let source = try EditRenderer.Source(url: url)
        let start = EditSettings.unedited(source)
        let masks = try EditMasks.measure(source)
        return (source, start, masks, try AutoAdjust.solve(source, settings: start).withRegions(masks))
    }

    /// The middle of a scene map's surest area (the cell whose 5×5 neighbourhood's lowest is
    /// highest), 0…1 with a top-left origin; nil if that's under `floor`.
    static func surestCell(_ map: CIImage, floor: Float = 0.8) -> (Double, Double)? {
        let e = map.extent, w = Int(e.width), h = Int(e.height)
        let px = EditRenderer.rgbaFloats(map, bounds: e, colorSpace: nil)
        var best: (low: Float, x: Int, y: Int)?
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                let low = (-2...2).flatMap { dy in (-2...2).map { dx in px[((y + dy) * w + x + dx) * 4] } }.min()!
                if low >= floor, low > best?.low ?? -1 { best = (low, x, y) }
            }
        }
        return best.map { ((Double($0.x) + 0.5) / Double(w), (Double($0.y) + 0.5) / Double(h)) }
    }

    /// The top of the first face (`down` of its height below its top), 0…1 with a top-left origin.
    static func faceTop(_ masks: EditMasks, down: Double) -> (Double, Double)? {
        guard let parts = masks.faces, let face = parts.faces.first, let any = parts.masks.values.first else { return nil }
        return (Double(face.bounds.midX) / Double(any.extent.width),
                Double(face.bounds.minY + face.bounds.height * down) / Double(any.extent.height))
    }

    /// Each render's `side` px square at `centre` (0…1, top-left origin), side by side at 2×
    /// (nearest, so single pixels show), as `build/detail-sheets/<name>.png`.
    static func writeStrip(_ renders: [CIImage], at centre: (Double, Double), side: Double, name: String) throws {
        let e = renders[0].extent, zoom = 2.0
        let crop = CGRect(x: e.minX + e.width * centre.0 - side / 2, y: e.minY + e.height * (1 - centre.1) - side / 2,
                          width: side, height: side).integral.intersection(e)
        var strip = CIImage.empty()
        for (j, r) in renders.enumerated() {
            strip = r.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)).samplingNearest()
                .transformed(by: CGAffineTransform(scaleX: zoom, y: zoom).concatenating(CGAffineTransform(translationX: CGFloat(j) * (side * zoom + 8), y: 0)))
                .composited(over: strip)
        }
        let out = try folder().appendingPathComponent("\(name).png")
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(strip, from: strip.extent, format: .RGBA8, colorSpace: SRGB.space))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(out as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest), out.lastPathComponent)
    }
}
