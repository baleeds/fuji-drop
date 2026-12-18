import CoreImage
import XCTest
@testable import LightsmithKit

/// Lens Blur (docs/BOKEH-PLAN.md v1): the blur already there measured (`DefocusMap`), and the
/// bokeh smoothed in proportion to it (`LensBlur`): more where it's out of focus, nothing where
/// it's in focus; over the whole frame (the Detail tool's), each mask adding or taking away, and
/// the subject and the rest gathered apart (depth order).
final class LensBlurTests: XCTestCase {
    // MARK: The setting

    /// Lens Blur saves as version 23, and only edits that use it do.
    func testLensBlurSavesAsVersion23() throws {
        var s = EditSettings()
        s[.background].saturation = 0.2
        XCTAssertLessThan(s.forStorage.version, EditSettings.lensBlurVersion)
        s[.background].lensBlur = 0.6
        XCTAssertEqual(s.forStorage.version, EditSettings.lensBlurVersion)
        XCTAssertTrue(s.usesLensBlur)
        let opened = try XCTUnwrap(EditSettings.decode(try s.encoded()))
        XCTAssertEqual(opened[.background].lensBlur, 0.6)
        s[.background].lensBlur = 0
        XCTAssertLessThan(s.forStorage.version, EditSettings.lensBlurVersion, "back at none")
        s.lensBlur = 0.5
        XCTAssertEqual(s.forStorage.version, EditSettings.lensBlurVersion, "the whole frame's")
        XCTAssertEqual(try XCTUnwrap(EditSettings.decode(try s.encoded())).lensBlur, 0.5)
        XCTAssertTrue(s.usesLensBlur)
        XCTAssertTrue(s.needsMasks, "it needs the Subject, for depth order")
    }

    /// On every mask but Skin (People has it), the Subject's included (it reaches only its soft
    /// parts). A mask's adds to the whole frame's: one that only takes away, with none on the
    /// whole frame, does nothing.
    func testLensBlurIsOnEveryMaskButSkin() {
        XCTAssertFalse(MaskRegion.skin.sliders.contains(.lensBlur))
        for region in MaskRegion.allCases + MaskRegion.drawn where region != .skin {
            XCTAssertTrue(region.sliders.contains(.lensBlur), "\(region)")
        }
        XCTAssertEqual(MaskRegion.background.sliderSections.last?.title, "Detail")
        XCTAssertEqual(MaskRegion.background.sliderSections.last?.sliders.last, .lensBlur, "last of its Detail")
        XCTAssertEqual(MaskRegion.person.sliderSections.last?.title, MaskRegion.lensSection, "the person's on its own")
        var s = EditSettings()
        s.layers = [Mask(mask: AutoMaskRef(.subject), adjustments: .init())]
        s.layers[0].adjustments.lensBlur = -0.5
        XCTAssertFalse(s.usesLensBlur, "only taking away, from none")
        s.lensBlur = 0.3
        XCTAssertTrue(s.usesLensBlur)
        XCTAssertEqual(s.lensBlurMost, 0.3, accuracy: 1e-9)
        s.layers[0].adjustments.lensBlur = 1
        XCTAssertEqual(s.lensBlurMost, 1, accuracy: 1e-9, "clamped")
    }

    // MARK: The blur already there

    /// Sharp edges read as in focus, edges blurred by σ 3 px as about that.
    func testDefocusMapReadsTheBlurThere() {
        let w = 320, h = 96
        let sharp = squareWave(width: w / 2, period: 20, low: 0.2, high: 0.6)
        let soft = blurred(squareWave(width: w / 2, period: 40, low: 0.2, high: 0.6), sigma: 3)
        let row = sharp + soft
        let g = DefocusMap.Plane(width: w, height: h, values: (0..<h).flatMap { _ in row })
        let sigma = DefocusMap.measure(g, matte: nil)
        let left = median(sigma, x: 20..<(w / 2 - 20), h: h), right = median(sigma, x: (w / 2 + 20)..<(w - 20), h: h)
        print("DEFOCUS sharp \(left) px, blurred σ 3: \(right) px")
        XCTAssertLessThan(left, 1, "in focus")
        XCTAssertEqual(right, 3, accuracy: 1.2, "σ 3 read as about that")
    }

    /// Thin crisp things inside blur (a garland's twigs) are read as the blur round them; a sharp
    /// area of some size stays in focus.
    func testThinSharpThingsInsideBlurReadAsBlurred() {
        let w = 360, h = 120
        // Blurred stripes (σ 4) all along; thin dark lines, two pixels wide, cross the left half
        // every 40 px, in the stripes' middles (not on their edges, where they'd hide the blur's
        // readings) and clear of the frame's edge (a line on it has blur on one side only, not
        // round it); the right fifth is sharp stripes, 72 px wide.
        let soft = blurred(squareWave(width: w, period: 40, low: 0.3, high: 0.6), sigma: 4)
        let crisp = squareWave(width: 72, period: 12, low: 0.2, high: 0.7)
        var values = [Float]()
        for _ in 0..<h {
            for x in 0..<w {
                values.append(x >= w - 72 ? crisp[x - (w - 72)] : x < w / 2 && (x + 10) % 40 < 2 ? 0.05 : soft[x])
            }
        }
        let sigma = DefocusMap.measure(DefocusMap.Plane(width: w, height: h, values: values), matte: nil)
        let twigs = (8..<(w / 2 - 8)).map { median(sigma, x: $0..<($0 + 1), h: h) }.min() ?? 0
        let wide = median(sigma, x: (w - 52)..<(w - 20), h: h)
        print("DEFOCUS thin lines inside blur: at least \(twigs) px; a wide sharp area \(wide) px")
        XCTAssertGreaterThan(twigs, 2, "the twigs read as the blur round them")
        XCTAssertLessThan(wide, 1, "a wide sharp area stays in focus")
    }

    // MARK: Rendering

    private let w = 384, h = 192

    /// A subject on the left quarter (a sharp checkerboard), then stripes out of focus (σ 5 px),
    /// a flat gap, and stripes in focus beside the subject's plane.
    private var scene: (light: CIImage, masks: EditMasks) { makeScene() }

    /// `scene`; with `softSubject`, its subject stripes out of focus (σ 3 px, a far shoulder)
    /// rather than a sharp checkerboard; with `lightBackground`, everything beside the subject 0.4
    /// lighter.
    private func makeScene(softSubject: Bool = false, lightBackground: Bool = false) -> (light: CIImage, masks: EditMasks) {
        let shoulder = blurred(squareWave(width: 96, period: 24, low: 0.20, high: 0.45), sigma: 3)
        var row = [Float](repeating: 0.18, count: w)
        let soft = blurred(squareWave(width: 144, period: 40, low: 0.06, high: 0.30), sigma: 5)
        let crisp = squareWave(width: w - 288, period: 12, low: 0.06, high: 0.30)
        for x in 96..<240 { row[x] = soft[x - 96] }
        for x in 288..<w { row[x] = crisp[x - 288] }
        var values = [Float](), matte = [Float]()
        for y in 0..<h {
            for x in 0..<w {
                values.append(x < 96 ? softSubject ? shoulder[x] : ((x / 4 + y / 4) % 2 == 0 ? 0.06 : 0.30)
                                     : row[x] + (lightBackground ? 0.4 : 0))
                matte.append(x < 96 ? 1 : 0)
            }
        }
        var m = EditMasks(people: nil, scene: nil, sceneError: nil)
        m.subject = SubjectMask(subject: EditRenderer.lumaImage(matte, width: w, height: h), coverage: 0.25,
                                subjectTones: .empty, backgroundTones: .empty)
        return (EditRenderer.lumaImage(values, width: w, height: h), m)
    }

    private func lensBlurred(_ amount: Double) -> (before: CIImage, after: CIImage) {
        var s = EditSettings()
        s[.background].lensBlur = amount
        return lensBlurred(s, scene)
    }

    private func lensBlurred(_ s: EditSettings, _ scene: (light: CIImage, masks: EditMasks)) -> (before: CIImage, after: CIImage) {
        let (light, masks) = scene
        let guide = EditRenderer.maskGuide(light)
        let layers = EditRenderer.MaskResolver(masks: masks, guide: guide)
        return (light, LensBlur.apply(light, settings: s, layers: layers, masks: masks, guide: guide, noise: false))
    }

    /// The out-of-focus stripes smoothed (less contrast), the in-focus ones and the subject as
    /// they were; and more with more Lens Blur.
    func testSmoothsWhatsOutOfFocusOnly() {
        let (before, after) = lensBlurred(1)
        let (_, half) = lensBlurred(0.4)
        let soft = (before: deviation(before, x: 120..<216), after: deviation(after, x: 120..<216), half: deviation(half, x: 120..<216))
        let crisp = (before: deviation(before, x: 300..<372), after: deviation(after, x: 300..<372))
        print("LENS BLUR out of focus \(soft), in focus \(crisp)")
        XCTAssertLessThan(soft.after, 0.85 * soft.before, "out of focus: smoothed")
        XCTAssertLessThan(soft.after, soft.half, "more at 1 than at 0.4")
        XCTAssertLessThan(soft.half, soft.before)
        XCTAssertEqual(crisp.after / crisp.before, 1, accuracy: 0.05, "in focus: as it was, mask or not")
        XCTAssertLessThan(meanDifference(before, after, x: 8..<88), 0.002, "the subject untouched")
    }

    /// Nothing at 0.
    func testNothingWithoutLensBlur() {
        let (before, after) = lensBlurred(0)
        XCTAssertLessThan(meanDifference(before, after, x: 0..<w), 1e-6)
    }

    /// The whole frame's, with no mask: what's out of focus smoothed, what's in focus (the sharp
    /// subject included) as it was.
    func testTheWholeFrameSmoothsWhatsOutOfFocusOnly() {
        var s = EditSettings()
        s.lensBlur = 1
        let (before, after) = lensBlurred(s, scene)
        let soft = (before: deviation(before, x: 120..<216), after: deviation(after, x: 120..<216))
        let crisp = (before: deviation(before, x: 300..<372), after: deviation(after, x: 300..<372))
        print("LENS BLUR whole frame: out of focus \(soft), in focus \(crisp)")
        XCTAssertLessThan(soft.after, 0.85 * soft.before, "out of focus: smoothed")
        XCTAssertEqual(crisp.after / crisp.before, 1, accuracy: 0.05, "in focus: as it was")
        XCTAssertLessThan(meanDifference(before, after, x: 8..<88), 0.002, "the sharp subject as it was")
    }

    /// A mask takes it away where it is: the whole frame's 1 and the Background's −1 leave the
    /// background as it was.
    func testAMaskTakesItAway() {
        var s = EditSettings()
        s.lensBlur = 1
        s[.background].lensBlur = -1
        let (before, after) = lensBlurred(s, scene)
        XCTAssertLessThan(meanDifference(before, after, x: 104..<w), 1e-4)
    }

    /// Depth order: a subject that's itself out of focus (its far shoulder) is smoothed from its
    /// own light only, so by its edge it's the same beside a dark background as beside a light
    /// one. (Not the same as before: its own stripes, gathered up to the matte's edge, move it
    /// towards the stripe there, lighter or darker as the stripes fall, by about 0.01.)
    func testASoftSubjectTakesNoBackgroundColour() {
        var s = EditSettings()
        s.lensBlur = 1
        let (before, dark) = lensBlurred(s, makeScene(softSubject: true))
        let (_, light) = lensBlurred(s, makeScene(softSubject: true, lightBackground: true))
        let edge = (before: mean(before, x: 72..<96), dark: mean(dark, x: 72..<96), light: mean(light, x: 72..<96))
        print("LENS BLUR soft subject by the edge: \(edge)")
        XCTAssertNotEqual(edge.dark, edge.before, accuracy: 0.005, "the subject smoothed")
        XCTAssertEqual(edge.light, edge.dark, accuracy: 0.003, "no background on the subject")
    }

    // MARK: The noise put back

    /// `grainDetail` is the grain's, read as the photo's noise is read.
    func testTheGrainsDetailIsAsMeasured() {
        let e = CGRect(x: 0, y: 0, width: 512, height: 512)
        let g = FilmGrain.noise(texel: 1, extent: e, colour: LensBlur.noiseColour)
        let fine = g.clampedToExtent().applyingGaussianBlur(sigma: 1).cropped(to: e)
        let a = EditRenderer.rgbaFloats(g, bounds: e, colorSpace: nil), b = EditRenderer.rgbaFloats(fine, bounds: e, colorSpace: nil)
        func luma(_ p: [Float], _ i: Int) -> Double { Double(0.2126 * p[i] + 0.7152 * p[i + 1] + 0.0722 * p[i + 2]) }
        let d = stride(from: 0, to: a.count, by: 4).map { luma(a, $0) - luma(b, $0) }
        let variance = d.map { $0 * $0 }.reduce(0, +) / Double(d.count)
        XCTAssertEqual(variance / LensBlur.grainDetail, 1, accuracy: 0.1)
    }

    /// The photo's noise is read where it's out of focus: grain of a known strength on grey reads
    /// as that, even with fine detail over a third of it, and nothing where nothing is out of focus.
    func testThePhotosNoiseIsMeasured() throws {
        let e = CGRect(x: 0, y: 0, width: 512, height: 512)
        let k = 0.5, grey = 0.25
        let noisy = EditRenderer.channelMatrix(FilmGrain.noise(texel: 1, extent: e, colour: LensBlur.noiseColour),
                                               scale: SIMD3(repeating: k), bias: SIMD3(repeating: grey - 0.5 * k))
        // 2 px stripes, ±0.05, over the left third.
        let stripes = try XCTUnwrap(CIFilter(name: "CIStripesGenerator", parameters: [
            "inputColor0": CIColor(red: 0.05, green: 0.05, blue: 0.05), "inputColor1": CIColor(red: 0, green: 0, blue: 0),
            "inputWidth": 1.0, "inputSharpness": 1.0])?.outputImage).cropped(to: CGRect(x: 0, y: 0, width: 171, height: 512))
        let detailed = stripes.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: noisy])
        func read(_ light: CIImage, _ focus: Double) -> Double {
            LensBlur.measuredNoise(light, focus: CIImage(color: CIColor(red: focus, green: focus, blue: focus)).cropped(to: e))
        }
        let expected = k * k * LensBlur.grainDetail / grey
        XCTAssertEqual(read(noisy, 1) / expected, 1, accuracy: 0.15)
        XCTAssertEqual(read(detailed, 1) / expected, 1, accuracy: 0.15, "the detail isn't read as noise")
        XCTAssertEqual(read(noisy, 0), 0)
    }

    /// Show Blur Map: what's out of focus coloured, what's in focus (the sharp subject, the
    /// sharp stripes) not, and dimmed.
    func testTheBlurMapTintsWhatsOutOfFocus() throws {
        let (light, masks) = scene
        let guide = EditRenderer.maskGuide(light)
        let shown = try XCTUnwrap(MaskOverlay.blurMap.tint(masks, guide: guide))
        // How coloured: each pixel's most channel less its least.
        func colour(_ x: Range<Int>) -> Float {
            let px = EditRenderer.rgbaFloats(shown, bounds: CGRect(x: x.lowerBound, y: 8, width: x.count, height: h - 16), colorSpace: nil)
            let spread = stride(from: 0, to: px.count, by: 4).map { max(px[$0], px[$0 + 1], px[$0 + 2]) - min(px[$0], px[$0 + 1], px[$0 + 2]) }
            return spread.reduce(0, +) / Float(spread.count)
        }
        let soft = colour(120..<216), sharp = colour(300..<372), subject = colour(8..<88)
        print("BLUR MAP colour: out of focus \(soft), in focus \(sharp), the subject \(subject)")
        XCTAssertGreaterThan(soft, 0.3, "out of focus: coloured")
        XCTAssertLessThan(abs(sharp), 0.02, "in focus: grey")
        XCTAssertLessThan(abs(subject), 0.02, "the sharp subject: grey")
    }

    // MARK: Helpers

    private func squareWave(width: Int, period: Int, low: Float, high: Float) -> [Float] {
        (0..<width).map { ($0 / (period / 2)) % 2 == 0 ? low : high }
    }

    /// `row` Gaussian-blurred by `sigma` px, its ends extended.
    private func blurred(_ row: [Float], sigma: Float) -> [Float] {
        let r = Int(3 * sigma)
        let k = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let total = k.reduce(0, +)
        return row.indices.map { x in
            (-r...r).reduce(Float(0)) { $0 + row[min(max(x + $1, 0), row.count - 1)] * k[$1 + r] } / total
        }
    }

    private func median(_ p: DefocusMap.Plane, x: Range<Int>, h: Int) -> Float {
        let values = (10..<(h - 10)).flatMap { y in x.map { p.v[y * p.w + $0] } }.sorted()
        return values[values.count / 2]
    }

    /// The green channel's values over columns `x`, rows clear of the edges.
    private func greens(_ image: CIImage, x: Range<Int>) -> [Float] {
        let rect = CGRect(x: x.lowerBound, y: 8, width: x.count, height: h - 16)
        let px = EditRenderer.rgbaFloats(image, bounds: rect, colorSpace: nil)
        return stride(from: 1, to: px.count, by: 4).map { px[$0] }
    }

    private func deviation(_ image: CIImage, x: Range<Int>) -> Float {
        let v = greens(image, x: x)
        let mean = v.reduce(0, +) / Float(v.count)
        return (v.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(v.count)).squareRoot()
    }

    private func mean(_ image: CIImage, x: Range<Int>) -> Float {
        let v = greens(image, x: x)
        return v.reduce(0, +) / Float(v.count)
    }

    private func meanDifference(_ a: CIImage, _ b: CIImage, x: Range<Int>) -> Float {
        let va = greens(a, x: x), vb = greens(b, x: x)
        return zip(va, vb).reduce(0) { $0 + abs($1.0 - $1.1) } / Float(va.count)
    }
}
