import CoreImage
@testable import LightsmithKit
import XCTest

/// The colour wheels (`ColorTools`).
final class ColorToolsTests: XCTestCase {
    /// A flat sRGB-encoded colour through the kernel, read back sRGB-encoded (extended).
    func kernel(_ c: SIMD3<Double>, grading: ColorGrading) -> SIMD3<Double> {
        let image = CIImage(color: CIColor(red: c.x, green: c.y, blue: c.z, alpha: 1, colorSpace: SRGB.extended)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        let out = ColorTools.apply(image, grading: grading)
        var px = [Float](repeating: 0, count: 4)
        EditRenderer.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 1, y: 1, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: SRGB.extended)
        return SIMD3(Double(px[0]), Double(px[1]), Double(px[2]))
    }

    func assertClose(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ accuracy: Double = 0.004, _ label: String = "",
                     file: StaticString = #filePath, line: UInt = #line) {
        for i in 0..<3 { XCTAssertEqual(a[i], b[i], accuracy: accuracy, "\(label) channel \(i)", file: file, line: line) }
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
            assertClose(kernel(c, grading: sampleGrading), ColorTools.reference(c, grading: sampleGrading), 0.004, "grading \(c)")
        }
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
        var g = ColorGrading()
        g.highlights = .init(hue: 30, saturation: 0.2)
        let bright = SIMD3<Double>(1.4, 1.2, 1.0)
        XCTAssertGreaterThan(kernel(bright, grading: g).x, 1.2, "values over white aren't clipped")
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
