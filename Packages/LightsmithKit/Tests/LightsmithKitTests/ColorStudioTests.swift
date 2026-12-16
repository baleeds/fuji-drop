import CoreImage
@testable import LightsmithKit
import XCTest

/// The colour editor (`ColorStudio`): its kernel against the reference, and what it stores.
final class ColorStudioTests: XCTestCase {
    /// The droppers' shared steps (both apps): a range picked from a colour, the range that takes
    /// a colour, adding past the limit, removing and what's selected after.
    func testPickingAndKeepingRanges() throws {
        XCTAssertNil(ColorRange.picked(linear: [0.2, 0.2, 0.2]), "grey has no hue to pick")
        let orange = SIMD3<Double>(0.6, 0.2, 0.05)
        let picked = try XCTUnwrap(ColorRange.picked(linear: orange))
        XCTAssertEqual(picked.name, ColorRange.name(hue: Oklab.lch(linear: orange).h))

        var studio = ColorStudio()
        XCTAssertNil(studio.range(taking: orange))
        XCTAssertTrue(studio.append(picked))
        XCTAssertEqual(studio.range(taking: orange)?.id, picked.id)
        XCTAssertNil(studio.range(taking: [0.05, 0.2, 0.6]), "blue isn't orange's")
        studio[range: picked.id]?.isEnabled = false
        XCTAssertNil(studio.range(taking: orange), "a range turned off takes nothing")

        while studio.ranges.count < ColorStudio.maxRanges { XCTAssertTrue(studio.append(ColorRange(name: "x", hue: 200))) }
        XCTAssertFalse(studio.append(ColorRange(name: "one too many", hue: 10)))
        let second = studio.ranges[1].id
        XCTAssertEqual(studio.removeRange(picked.id), second, "the next one takes its place")
        let (last, before) = (studio.ranges[studio.ranges.count - 1].id, studio.ranges[studio.ranges.count - 2].id)
        XCTAssertEqual(studio.removeRange(last), before, "the last: the one before")
        XCTAssertNil(studio.removeRange(UUID()))
    }

    /// `LinearPixels`: a small picture read back as linear sRGB, a 3 × 3 mean at a point.
    /// What a touch or dropper reads: no colour editor, and none of the effects after it.
    func testColourEditorInput() {
        var s = EditSettings()
        s.exposure = 0.5
        s.vignette = -0.4
        s.grain = 0.3
        s.halation = 0.2
        _ = s.colorStudio.append(ColorRange(name: "Sky", hue: 0.6))
        let input = s.colourEditorInput
        XCTAssertEqual(input.colorStudio, ColorStudio())
        XCTAssertEqual([input.vignette, input.grain, input.halation], [0, 0, 0])
        XCTAssertEqual(input.exposure, 0.5)
    }

    /// The hue strip's photo colours: a red and grey picture fills only red's bins.
    func testHueHistogram() throws {
        let w = 8, h = 4
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let red = i % w < w / 2
            bytes[i * 4] = red ? 220 : 128
            bytes[i * 4 + 1] = red ? 40 : 128
            bytes[i * 4 + 2] = red ? 40 : 128
            bytes[i * 4 + 3] = 255
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                          space: SRGB.space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let bins = try XCTUnwrap(LinearPixels(image, longEdge: 8)).hueHistogram(bins: 36)
        let full = bins.indices.filter { bins[$0] > 0.5 }
        XCTAssertFalse(full.isEmpty)
        // Red sits near 25–35° in Oklab.
        XCTAssertTrue(full.allSatisfy { (1...4).contains($0) }, "\(full)")
        XCTAssertEqual(bins.max(), 1)
    }

    /// The Selection strip's summary of a range's saturation and lightness limits, and Duplicate.
    func testBandNotesAndDuplicate() {
        var r = ColorRange(name: "Orange", hue: 50)
        XCTAssertEqual(r.bandNotes, [])
        r.chromaLow = 0.096
        XCTAssertEqual(r.bandNotes, ["saturation 30+"])
        r.chromaHigh = 0.256
        r.lightHigh = 0.8
        XCTAssertEqual(r.bandNotes, ["saturation 30–80", "lightness up to 80"])
        let copy = r.duplicated
        XCTAssertNotEqual(copy.id, r.id)
        XCTAssertEqual(copy.name, "Orange Copy")
        XCTAssertEqual(copy.chromaLow, r.chromaLow)
    }

    func testLinearPixels() throws {
        let image = CIImage(color: CIColor(red: 0.5, green: 0.25, blue: 1, colorSpace: SRGB.space)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 40, height: 20))
        let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBAh,
                                                                   colorSpace: EditRenderer.linearSRGB))
        let pixels = try XCTUnwrap(LinearPixels(cg, longEdge: 10))
        XCTAssertEqual(pixels.width, 10)
        XCTAssertEqual(pixels.height, 5)
        let c = try XCTUnwrap(pixels.color(at: CGPoint(x: 0.5, y: 0.5)))
        XCTAssertEqual(c.x, SRGB.decode(0.5), accuracy: 0.01)
        XCTAssertEqual(c.y, SRGB.decode(0.25), accuracy: 0.01)
        XCTAssertNil(pixels.color(at: CGPoint(x: 1.2, y: 0.5)))
    }

    /// A flat linear sRGB colour through the kernel, read back linear.
    func kernel(_ c: SIMD3<Double>, _ studio: ColorStudio) -> SIMD3<Double> { Self.kernel(c, studio.apply) }

    /// A flat linear sRGB colour through `apply`, read back linear.
    static func kernel(_ c: SIMD3<Double>, _ apply: (CIImage) -> CIImage) -> SIMD3<Double> {
        let image = CIImage(color: CIColor(red: c.x, green: c.y, blue: c.z, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        let out = apply(image)
        var px = [Float](repeating: 0, count: 4)
        EditRenderer.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 1, y: 1, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        return SIMD3(Double(px[0]), Double(px[1]), Double(px[2]))
    }

    func assertClose(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ accuracy: Double = 0.004, _ label: String = "",
                     file: StaticString = #filePath, line: UInt = #line) {
        for i in 0..<3 { XCTAssertEqual(a[i], b[i], accuracy: accuracy, "\(label) channel \(i)", file: file, line: line) }
    }

    static let colours: [SIMD3<Double>] = [
        [0.6, 0.25, 0.1], [0.05, 0.15, 0.7], [0.1, 0.45, 0.05], [0.7, 0.02, 0.3], [0.004, 0.004, 0.006],
        [0.85, 0.75, 0.45], [1.6, 1.2, 0.8], [0.2, 0.2, 0.2], [0.55, 0.32, 0.22],
    ]

    let sample: ColorStudio = {
        var s = ColorStudio()
        var skin = ColorRange.Preset.skin.range
        (skin.hueUniformity, skin.saturationUniformity, skin.lightnessUniformity) = (0.6, 0.4, 0.3)
        skin.lightness = 0.2
        var blue = ColorRange.Preset.blue.range
        (blue.hueShift, blue.saturation, blue.lightness) = (-0.3, 0.4, -0.5)
        blue.lightLow = 0.2
        s.ranges = [skin, blue]
        s[.hueSat] = ColorCurve(points: [.init(x: 0.1, y: 0.3), .init(x: 0.4, y: -0.5), .init(x: 0.75, y: 0.2)])
        s[.satLum] = ColorCurve(points: [.init(x: 0, y: 0), .init(x: 1, y: -0.4)])
        s[.hueHue] = ColorCurve(points: [.init(x: 0.38, y: 0.25), .init(x: 0.6, y: 0)])
        s.warp[ColorWarp.Node(spoke: 4, ring: 2)] = [0.02, -0.03, 0.2]
        s.warp[ColorWarp.Node(spoke: 1, ring: 1)] = [-0.01, 0.015, 0]
        s.density = 0.4
        s.master = .init(hue: 40, saturation: 0.1, luminance: 0.05)
        return s
    }()

    func testKernelMatchesReference() {
        let s = sample
        for c in Self.colours {
            assertClose(kernel(c, s), s.reference(linear: c), 0.006 * max(1, c.max()), "\(c)")
        }
    }

    func testShowRangeMatchesReference() {
        var s = sample
        s.showing = s.ranges[1].id
        for c in Self.colours { assertClose(kernel(c, s), s.reference(linear: c), 0.006 * max(1, c.max()), "\(c)") }
    }

    func testNeutralChangesNothing() {
        var s = ColorStudio()
        s.ranges = [ColorRange.Preset.red.range]
        s[.hueLum] = ColorCurve(points: [.init(x: 0.2, y: 0)])
        XCTAssertTrue(s.isNeutral)
        let image = CIImage(color: .red)
        XCTAssertTrue(s.apply(image) === image)
    }

    func testRangeTouchesOnlyItsColours() {
        var s = ColorStudio()
        var red = ColorRange.Preset.red.range
        red.saturation = -1
        s.ranges = [red]
        let grey = SIMD3<Double>(0.3, 0.3, 0.3), blue = SIMD3<Double>(0.05, 0.1, 0.8), redish = SIMD3<Double>(0.7, 0.05, 0.04)
        assertClose(s.reference(linear: grey), grey, 1e-6)
        assertClose(s.reference(linear: blue), blue, 1e-6)
        let out = Oklab.lch(linear: s.reference(linear: redish))
        XCTAssertLessThan(out.c, 0.01)
    }

    func testUniformityPullsTowardTarget() {
        var s = ColorStudio()
        var r = ColorRange.picked(SIMD3(0.86, 0.64, 0.52))
        (r.hueUniformity, r.saturationUniformity, r.lightnessUniformity) = (1, 1, 1)
        (r.width, r.falloff) = (40, 30)
        s.ranges = [r]
        let near = SIMD3<Double>(SRGB.decode(0.9), SRGB.decode(0.6), SRGB.decode(0.45))
        let before = Oklab.lch(linear: near), after = Oklab.lch(linear: s.reference(linear: near))
        XCTAssertLessThan(abs(after.h - r.hue), abs(before.h - r.hue))
        XCTAssertLessThan(abs(after.c - r.targetChroma), abs(before.c - r.targetChroma) + 1e-9)
        XCTAssertLessThan(abs(after.l - r.targetLightness), abs(before.l - r.targetLightness) + 1e-9)
    }

    func testCurvesWrapAndDontOvershoot() {
        let c = ColorCurve(points: [.init(x: 0.1, y: 0.5), .init(x: 0.3, y: 0), .init(x: 0.9, y: 0)])
        XCTAssertEqual(c.value(at: 0.1, periodic: true), 0.5, accuracy: 1e-9)
        XCTAssertEqual(c.value(at: 1.1, periodic: true), 0.5, accuracy: 1e-9)
        XCTAssertEqual(c.value(at: 0.6, periodic: true), 0, accuracy: 1e-9)
        for v in c.samples(200, periodic: true) { XCTAssertLessThanOrEqual(v, 0.5 + 1e-9); XCTAssertGreaterThanOrEqual(v, -1e-9) }
        XCTAssertEqual(c.value(at: 0.98, periodic: false), 0, accuracy: 1e-9)
        XCTAssertEqual(c.value(at: 0.0, periodic: false), 0.5, accuracy: 1e-9)
    }

    func testStoredAndVersioned() throws {
        var s = EditSettings()
        XCTAssertNil(s.studio)
        XCTAssertLessThan(s.forStorage.version, EditSettings.studioVersion)
        s.colorStudio = sample
        XCTAssertEqual(s.forStorage.version, EditSettings.studioVersion)
        let back = try XCTUnwrap(EditSettings.decode(s.encoded()))
        XCTAssertEqual(back.colorStudio, sample.forPhoto, "a photo keeps no curves or warp (the Refinery's)")
        // Show Range isn't saved.
        var shown = sample
        shown.showing = shown.ranges[0].id
        s.colorStudio = shown
        XCTAssertNil(try XCTUnwrap(EditSettings.decode(s.encoded())).colorStudio.showing)
    }

    func testColorPartCopiesIt() {
        var a = EditSettings()
        a.colorStudio = sample
        var b = EditSettings()
        b.copy(.color, from: a)
        XCTAssertEqual(b.colorStudio, sample.forPhoto)
        XCTAssertTrue(a.differs(in: .color, from: EditSettings()))
    }

    func testPartsInWords() {
        XCTAssertEqual(ColorStudio().parts, [])
        XCTAssertEqual(sample.parts, ["2 ranges", "curves", "warp", "Density", "Offset"])
        XCTAssertEqual(sample.forPhoto.parts, ["2 ranges", "Density", "Offset"])
    }
}

/// The wheels drawn as the vectorscope (`WheelLayout`).
final class WheelLayoutTests: XCTestCase {
    func scopeAngle(_ r: Double, _ g: Double, _ b: Double) -> Double {
        let p = Scopes.vectorPosition(r, g, b)
        let a = atan2(p.y, p.x) * 180 / .pi
        return a < 0 ? a + 360 : a
    }

    func angleOff(_ a: Double, _ b: Double) -> Double { abs(ColorStudio.hueOffset(a / 360, b / 360) * 360) }

    func testMapsOnlyRiseAndRoundTrip() {
        for map in [WheelLayout.Map { WheelLayout.scopeAngle(tintHue: $0) }, WheelLayout.Map { WheelLayout.scopeAngle(oklabHue: $0) }] {
            for i in 0..<360 { XCTAssertGreaterThan(map.angles[i + 1], map.angles[i]) }
            XCTAssertEqual(map.angles[360] - map.angles[0], 360, accuracy: 0.5)
        }
        for h in stride(from: 0.0, to: 360, by: 7.3) {
            XCTAssertLessThan(angleOff(WheelLayout.tintHue(scopeAngle: WheelLayout.scopeAngle(tintHue: h)), h), 0.01)
            XCTAssertLessThan(angleOff(WheelLayout.oklabHue(scopeAngle: WheelLayout.scopeAngle(oklabHue: h)), h), 0.01)
        }
    }

    /// A wheel's tint lands where the scope shows that colour.
    func testTintsLandOnTheScope() {
        let primaries: [(Double, SIMD3<Double>)] = [(0, [1, 0, 0]), (60, [1, 1, 0]), (120, [0, 1, 0]),
                                                    (180, [0, 1, 1]), (240, [0, 0, 1]), (300, [1, 0, 1])]
        for (hue, c) in primaries {
            XCTAssertLessThan(angleOff(WheelLayout.scopeAngle(tintHue: hue), scopeAngle(c.x, c.y, c.z)), 1, "tint \(hue)")
        }
        XCTAssertEqual(WheelLayout.scopeAngle(tintHue: 0), 103, accuracy: 1)
    }

    /// The photo's colours (muted ones, and skin) land on the editor's wheel where the scope shows
    /// them. Pure sRGB primaries drift (blue most: Oklab bends it toward purple), as measured.
    func testOklabColoursLandOnTheScope() {
        let colours: [SIMD3<Double>] = [[0.86, 0.64, 0.52], [0.6, 0.3, 0.25], [0.55, 0.6, 0.3], [0.3, 0.5, 0.35],
                                        [0.35, 0.55, 0.6], [0.4, 0.45, 0.7], [0.55, 0.4, 0.6], [0.7, 0.55, 0.3]]
        for c in colours {
            XCTAssertLessThan(angleOff(WheelLayout.scopeAngle(oklabHue: Oklab.lch(encoded: c).h), scopeAngle(c.x, c.y, c.z)), 4, "\(c)")
        }
        let skin = Oklab.lch(encoded: [0.86, 0.64, 0.52]).h
        XCTAssertEqual(WheelLayout.scopeAngle(oklabHue: skin), Scopes.skinToneAngle, accuracy: 4)
    }
}

final class ScrubDragTests: XCTestCase {
    func testScrubDragMovesByDistanceNotPress() {
        var drag = ScrubDrag(value: 0.2, x: 100)
        // The press itself changes nothing, wherever it is.
        XCTAssertEqual(drag.value(at: 100, current: 0.2, width: 200, range: -1...1), 0.2, accuracy: 1e-9)
        // Half the width: half the range (2 / 2 = 1).
        XCTAssertEqual(drag.value(at: 200, current: 0.2, width: 200, range: -1...1), 1, accuracy: 1e-9)
        XCTAssertEqual(drag.value(at: 50, current: 0.2, width: 200, range: -1...1), -0.3, accuracy: 1e-9)
        // Slower from here on: a fifth as far, carrying on from the value it's at.
        XCTAssertEqual(drag.value(at: 50, speed: 0.2, current: -0.3, width: 200, range: -1...1), -0.3, accuracy: 1e-9)
        XCTAssertEqual(drag.value(at: 150, speed: 0.2, current: -0.3, width: 200, range: -1...1), -0.1, accuracy: 1e-9)
        // Held within the range.
        XCTAssertEqual(drag.value(at: 5000, speed: 0.2, current: -0.1, width: 200, range: -1...1), 1, accuracy: 1e-9)
    }

    func testScrubHalvesWellBelowTheRow() {
        XCTAssertEqual([0, 89, 90, 400, -90, -400].map { ScrubDrag.speed(forDistance: $0) }, [1, 1, 0.5, 0.5, 1, 1])
    }

    func testSliderTracksAreNeverBlackOrWhite() {
        for track in [SliderTrack.plain, .reversed, .temperature, .tint, .saturation, .hue] {
            for s in track.stops { XCTAssert(s.max() < 0.95 && s.max() > 0.25, "\(track)") }
        }
        XCTAssertEqual(SliderTrack.reversed.stops, SliderTrack.plain.stops.reversed())
    }
}
