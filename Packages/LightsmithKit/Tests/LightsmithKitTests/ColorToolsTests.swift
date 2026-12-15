import CoreImage
@testable import LightsmithKit
import XCTest

/// The Color tool's mixer and wheels (`ColorTools`).
final class ColorToolsTests: XCTestCase {
    /// A flat sRGB-encoded colour through the kernel, read back sRGB-encoded (extended).
    func kernel(_ c: SIMD3<Double>, mixer: ColorMixer = ColorMixer(), grading: ColorGrading = ColorGrading()) -> SIMD3<Double> {
        let image = CIImage(color: CIColor(red: c.x, green: c.y, blue: c.z, alpha: 1, colorSpace: SRGB.extended)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        let out = ColorTools.apply(image, mixer: mixer, grading: grading)
        var px = [Float](repeating: 0, count: 4)
        EditRenderer.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 1, y: 1, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: SRGB.extended)
        return SIMD3(Double(px[0]), Double(px[1]), Double(px[2]))
    }

    func assertClose(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ accuracy: Double = 0.004, _ label: String = "",
                     file: StaticString = #filePath, line: UInt = #line) {
        for i in 0..<3 { XCTAssertEqual(a[i], b[i], accuracy: accuracy, "\(label) channel \(i)", file: file, line: line) }
    }

    /// Hue on the wheel, as the mixer measures it.
    func hue(_ c: SIMD3<Double>) -> Double {
        let h = atan2(0.8660254 * (c.y - c.z), c.x - 0.5 * (c.y + c.z)) * 180 / .pi
        return h < 0 ? h + 360 : h
    }

    var sampleMixer: ColorMixer {
        var m = ColorMixer()
        m[.orange] = .init(hue: 0.3, saturation: -0.2, luminance: 0.4)
        m[.blue] = .init(hue: -0.5, saturation: 0.6, luminance: -0.8)
        m[.green] = .init(saturation: -1)
        return m
    }

    var sampleGrading: ColorGrading {
        var g = ColorGrading()
        g.shadows = .init(hue: 200, saturation: 0.4, luminance: 0.1)
        g.midtones = .init(hue: 40, saturation: 0.2)
        g.highlights = .init(hue: 50, saturation: 0.3, luminance: -0.2)
        g.balance = 0.3
        return g
    }

    func testKernelMatchesReference() {
        let colours: [SIMD3<Double>] = [
            [0.8, 0.5, 0.3], [0.2, 0.4, 0.9], [0.3, 0.7, 0.2], [0.9, 0.1, 0.6], [0.05, 0.05, 0.08],
            [0.95, 0.9, 0.7], [1.3, 1.1, 0.9], [0.5, 0.5, 0.5],
        ]
        for c in colours {
            assertClose(kernel(c, mixer: sampleMixer), ColorTools.reference(c, mixer: sampleMixer), 0.004, "mixer \(c)")
            assertClose(kernel(c, grading: sampleGrading), ColorTools.reference(c, grading: sampleGrading), 0.004, "grading \(c)")
            assertClose(kernel(c, mixer: sampleMixer, grading: sampleGrading),
                        ColorTools.reference(c, mixer: sampleMixer, grading: sampleGrading), 0.004, "both \(c)")
        }
    }

    func testMixerLeavesGreysAndOtherColoursAlone() {
        var m = ColorMixer()
        m[.blue] = .init(hue: 1, saturation: 1, luminance: -1)
        for v in [0.1, 0.5, 0.9, 1.2] {
            assertClose(ColorTools.reference(SIMD3(repeating: v), mixer: m), SIMD3(repeating: v), 1e-9, "grey \(v)")
        }
        // Red and yellow are two colours away from blue: untouched.
        for c: SIMD3<Double> in [[0.9, 0.2, 0.1], [0.8, 0.8, 0.1]] {
            assertClose(ColorTools.reference(c, mixer: m), c, 1e-9, "\(c)")
        }
    }

    func testMixerHueSaturationLuminance() {
        // On Blue's own hue (240°), so none of Aqua's or Purple's mixes in.
        let blue = ColorTools.hueDirection(240) * 0.5 + SIMD3(repeating: 0.45)
        var m = ColorMixer()
        m[.blue].hue = 1
        let turned = ColorTools.reference(blue, mixer: m)
        XCTAssertEqual(hue(turned) - hue(blue), 30, accuracy: 0.5, "Hue +1 on blue turns it 30° toward purple")
        XCTAssertEqual(turned.sum(), blue.sum(), accuracy: 1e-9, "the mean stays")

        m = ColorMixer()
        m[.blue].saturation = -1
        let grey = ColorTools.reference(blue, mixer: m)
        XCTAssertEqual(grey.max() - grey.min(), 0, accuracy: 1e-9, "Saturation −1 is grey")

        m = ColorMixer()
        m[.blue].luminance = -1
        let darker = ColorTools.reference(blue, mixer: m)
        XCTAssertLessThan(darker.max(), blue.max() * 0.75)
        XCTAssertEqual(hue(darker), hue(blue), accuracy: 0.1, "Luminance keeps the hue")
    }

    func testMixerBlendsBetweenNeighbours() {
        var m = ColorMixer()
        m[.red].saturation = -1
        // Halfway from red to orange (15°): half of red's.
        let c = ColorTools.hueDirection(15) * 0.5 + SIMD3(repeating: 0.5)
        let out = ColorTools.reference(c, mixer: m)
        XCTAssertEqual((out.max() - out.min()) / (c.max() - c.min()), 0.5, accuracy: 0.01)
    }

    func testWheelsTintByTone() {
        var g = ColorGrading()
        g.shadows = .init(hue: 240, saturation: 1)
        let dark = ColorTools.reference(SIMD3(repeating: 0.05), grading: g)
        let light = ColorTools.reference(SIMD3(repeating: 0.95), grading: g)
        XCTAssertGreaterThan(dark.z - dark.x, 0.15, "shadows turn blue")
        XCTAssertLessThan(light.z - light.x, 0.01, "highlights hardly")
        // Balance toward the highlights shrinks the shadows' reach.
        g.balance = 1
        let mid = ColorTools.reference(SIMD3(repeating: 0.4), grading: g)
        g.balance = 0
        XCTAssertLessThan(mid.z - mid.x, ColorTools.reference(SIMD3(repeating: 0.4), grading: g).z - mid.x)
    }

    func testHeadroomKept() {
        var m = ColorMixer()
        m[.orange].hue = 0.2
        let bright = SIMD3<Double>(1.4, 1.2, 1.0)
        XCTAssertGreaterThan(kernel(bright, mixer: m).x, 1.2, "values over white aren't clipped")
    }

    func testBalanceAloneDoesNotNeedTheColorToolsVersion() throws {
        var s = EditSettings()
        s.colorGrading.balance = 0.2
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])
        XCTAssertLessThan(saved["version"] as? Int ?? 99, EditSettings.colorToolsVersion, "it renders as before")
        XCTAssertEqual(EditSettings.decode(try s.encoded())?.colorGrading.balance, 0.2)
    }

        func testSettingsRoundTripAndVersion() throws {
        var s = EditSettings()
        s.colorGrading = sampleGrading
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])
        XCTAssertEqual(saved["version"] as? Int, EditSettings.colorToolsVersion)

        // Set back to nothing, an edit stores none and saves as before.
        s.colorGrading = ColorGrading()
        XCTAssertEqual(s, EditSettings())
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])
        XCTAssertNil(plain["mixer"])
        XCTAssertNil(plain["grading"])
        XCTAssertEqual(plain["version"] as? Int, EditSettings.orientationVersion - 1)
    }

    /// The whole frame's old mixer is dropped (version 30's note): an edit with one opens without
    /// it, keeps its wheels, and saves without it.
    func testTheWholeFramesOldMixerIsDropped() throws {
        var old = EditSettings()
        old.colorGrading = sampleGrading
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: old.encoded()) as? [String: Any])
        json["mixer"] = ["orange": ["hue": 0.4, "saturation": -0.3]]
        let s = try XCTUnwrap(EditSettings.decode(JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(s, old, "opens without the mixer, the wheels kept")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])
        XCTAssertNil(saved["mixer"])
    }

    func testColorPartResetsThem() {
        var s = EditSettings()
        s.colorStudio.ranges = [ColorRange.Preset.aqua.range]
        s.colorStudio.ranges[0].hueShift = 0.5
        s.colorGrading.midtones.saturation = 0.3
        XCTAssertTrue(s.differs(in: .color, from: EditSettings()))
        s.copy(.color, from: EditSettings())
        XCTAssertEqual(s, EditSettings())
    }
}
