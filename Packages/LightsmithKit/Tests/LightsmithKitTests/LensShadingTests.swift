@testable import LightsmithKit
import CoreImage
import XCTest

/// `LensShading` against Lensfun's own correction (lensfunpy 1.x on the X-T1 and the XF 23mm f/2
/// R WR, a 4896×3264 frame, Dec 20): the gain at the left edge's middle and at the corner. And
/// Vignetting in the edit (`EditSettings.lensShading`).
final class LensShadingTests: XCTestCase {
    static let xf23 = "XF23mmF2 R WR"

    func testMatchesLensfun() throws {
        let edge = 2448 / hypot(2448.0, 1632.0)
        let f2 = try XCTUnwrap(LensShading.correction(lens: Self.xf23, focal: 23, aperture: 2))
        XCTAssertEqual(f2.gain(at: 0), 1, accuracy: 1e-9)
        XCTAssertEqual(f2.gain(at: edge), 2.884, accuracy: 0.002)
        XCTAssertEqual(f2.gain(at: 1), 4.861, accuracy: 0.002)
        let f56 = try XCTUnwrap(LensShading.correction(lens: Self.xf23, focal: 23, aperture: 5.6))
        XCTAssertEqual(f56.gain(at: 1), 1.749, accuracy: 0.002)
        // Between measured apertures: between their gains.
        let f35 = try XCTUnwrap(LensShading.correction(lens: Self.xf23, focal: 23, aperture: 3.5))
        let f28 = try XCTUnwrap(LensShading.correction(lens: Self.xf23, focal: 23, aperture: 2.8)).gain(at: 1)
        let f4 = try XCTUnwrap(LensShading.correction(lens: Self.xf23, focal: 23, aperture: 4)).gain(at: 1)
        XCTAssert((min(f28, f4)...max(f28, f4)).contains(f35.gain(at: 1)))
        XCTAssertNil(LensShading.correction(lens: "Nobody's 31mm f/0.9", focal: 31, aperture: 2))
        XCTAssertNil(LensShading.correction(lens: Self.xf23, focal: 23, aperture: nil))
    }

    /// The whole database: the owner's four lenses, by the name their EXIF gives, spaces and case
    /// aside.
    func testFindsLensesByName() {
        for lens in ["XF14mmF2.8 R", "XF23mmF2 R WR", "XF35mmF1.4 R", "XF56mmF1.2 R", "xf23mm f2 r wr"] {
            XCTAssertNotNil(LensShading.correction(lens: lens, maker: "FUJIFILM", focal: 23, aperture: 4), lens)
        }
        XCTAssertGreaterThan(LensShading.lenses.count, 500)
    }

    /// A zoom between two measured focal lengths: between their gains.
    func testZoomBlendsFocalLengths() throws {
        let zoom = "XF18-55mmF2.8-4 R LM OIS"
        let g = { (f: Double) in try XCTUnwrap(LensShading.correction(lens: zoom, focal: f, aperture: 4)).gain(at: 1) }
        let (at23, at29, at26) = (try g(23.3), try g(28.9), try g(26))
        XCTAssert((min(at23, at29)...max(at23, at29)).contains(at26))
        XCTAssertNotEqual(at23, at29, accuracy: 0.01)
    }

    /// On a smaller sensor the radius is scaled (an APS-C profile on a Micro Four Thirds body
    /// covers its middle); on about the same sensor, no change; on a bigger one (a full frame) its
    /// corners are past what was measured: no correction.
    func testScalesForTheSensor() throws {
        let aps = try XCTUnwrap(LensShading.correction(lens: Self.xf23, focal: 23, focal35: 35, aperture: 4))
        XCTAssertEqual(aps.scale, 1)
        let mft = try XCTUnwrap(LensShading.correction(lens: Self.xf23, focal: 23, focal35: 46, aperture: 4))
        XCTAssertEqual(mft.scale, 1.529 / 2, accuracy: 0.001)
        XCTAssertEqual(mft.gain(at: 1), aps.gain(at: 1.529 / 2), accuracy: 1e-9)
        XCTAssertNil(LensShading.correction(lens: Self.xf23, focal: 23, focal35: 23, aperture: 4))
        XCTAssertNil(LensDistortion.profile(lens: Self.xf23, focal: 23, focal35: 23))
    }

    /// Ours to correct: camera RAWs and our own DNGs, not other DNGs (their own correction).
    func testCorrectsCameraRawsAndOurDNGs() {
        XCTAssertTrue(LensShading.corrects(URL(fileURLWithPath: "/a/DSCF0001.RAF"), software: "Digital Camera X-T1 Ver5.10"))
        XCTAssertTrue(LensShading.corrects(URL(fileURLWithPath: "/a/MERGED.dng"), software: "Lightsmith (merge, 5.80 frames of light)"))
        XCTAssertTrue(LensShading.corrects(URL(fileURLWithPath: "/a/old.DNG"), software: "Keepers (merge, 3.00 frames of light)"))
        XCTAssertFalse(LensShading.corrects(URL(fileURLWithPath: "/a/IMG_0001.DNG"), software: "17.2"))
        XCTAssertFalse(LensShading.corrects(URL(fileURLWithPath: "/a/IMG_0001.DNG"), software: nil))
    }

    func testApplyBrightensTheCorners() throws {
        let c = try XCTUnwrap(LensShading.correction(lens: Self.xf23, focal: 23, aperture: 2))
        let grey = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)).cropped(to: CGRect(x: 0, y: 0, width: 300, height: 200))
        let grey0 = EditRenderer.rgbaFloats(grey, bounds: CGRect(x: 150, y: 100, width: 1, height: 1), colorSpace: EditRenderer.linearSRGB)[1]
        func at(_ image: CIImage, _ x: Int, _ y: Int) -> Float {
            EditRenderer.rgbaFloats(image, bounds: CGRect(x: x, y: y, width: 1, height: 1), colorSpace: EditRenderer.linearSRGB)[1]
        }
        let out = c.apply(grey, amount: 1)
        XCTAssertEqual(out.extent, grey.extent)
        // The centre is left as it is; the edge's middle (half a texel in) by about Lensfun's gain.
        XCTAssertEqual(at(out, 150, 100), grey0, accuracy: 0.0005)
        XCTAssertEqual(Double(at(out, 0, 100) / grey0), 2.884, accuracy: 0.1)
        XCTAssertGreaterThan(at(out, 0, 0), at(out, 0, 100))
        // Half the amount: half the stops.
        XCTAssertEqual(Double(at(c.apply(grey, amount: 0.5), 0, 100) / grey0), 2.884.squareRoot(), accuracy: 0.06)
        XCTAssertEqual(at(c.apply(grey, amount: 0), 0, 100), grey0, accuracy: 0.0005)
    }

    /// New edits start with all of it; earlier edits (no key) open with none, so render as they
    /// did; only edits that use it are saved as 36; it's the Detail tool's.
    func testVignettingInTheEdit() throws {
        XCTAssertEqual(EditSettings().lensShading, 0)
        XCTAssertEqual(EditSettings().cleared.lensShading, 0, "no profile: none, and not saved as 36")
        var profiled = EditSettings()
        profiled.shadingProfile = LensShading.correction(lens: Self.xf23, focal: 23, aperture: 2)
        XCTAssertEqual(profiled.cleared.lensShading, EditSettings.defaultLensShading)
        XCTAssertEqual(profiled.cleared.shadingProfile, profiled.shadingProfile)
        let old = try JSONDecoder().decode(EditSettings.self, from: Data(#"{"version": 35, "exposure": 0.3}"#.utf8))
        XCTAssertEqual(old.lensShading, 0)
        XCTAssertLessThan(old.forStorage.version, 36)
        var s = profiled
        s.lensShading = 0.8
        XCTAssertEqual(s.forStorage.version, 36)
        let back = try JSONDecoder().decode(EditSettings.self, from: try JSONEncoder().encode(s))
        XCTAssertEqual(back.lensShading, 0.8)
        XCTAssertEqual(back.shadingProfile, s.shadingProfile)
        var unprofiled = EditSettings()
        unprofiled.lensShading = 1
        XCTAssertLessThan(unprofiled.forStorage.version, 36, "an amount with no profile does nothing")
        XCTAssertTrue(s.differs(in: .detail, from: EditSettings()))
        XCTAssertFalse(s.differs(in: .light, from: EditSettings()))
        XCTAssertFalse(s.sameDecode(as: EditSettings()))
    }
}

extension LensShadingTests {
    /// Pasting Detail keeps the target's Vignetting (its own lens), as it keeps its noise reduction.
    func testPasteKeepsTheTargetsVignetting() throws {
        var source = EditSettings()
        (source.texture, source.lensShading) = (0.4, 0)
        var target = EditSettings().cleared
        target.lensShading = 0.7
        let only = Dictionary(uniqueKeysWithValues: EditSettings.Group.allCases.map { ($0, $0 == .detail ? GroupMode.fixed : .off) })
        let pasted = try CopiedEdit(settings: source).applied(onto: PasteTarget(settings: target), choices: PasteChoices(only))
        XCTAssertEqual(pasted.texture, 0.4)
        XCTAssertEqual(pasted.lensShading, 0.7)
    }
}

extension LensShadingTests {
    /// A picture approximated from a decode at another Vignetting (a drag, a Stock thumbnail) gets
    /// the gain to the new amount from the old: the corner of a flat grey moves as a re-decode's.
    func testApproximateFollowsVignetting() throws {
        var old = EditSettings()
        old.shadingProfile = LensShading.correction(lens: Self.xf23, focal: 23, aperture: 2)
        old.lensShading = 1
        var new = old
        new.lensShading = 0
        XCTAssertFalse(new.sameDecode(as: old))
        let grey = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)).cropped(to: CGRect(x: 0, y: 0, width: 300, height: 200))
        let corrected = try XCTUnwrap(old.shadingProfile).apply(grey, amount: 1)
        // Any photo: only its white balance's reading is asked, and white balance doesn't move.
        guard let url = AutoReference.rafs.first else { throw XCTSkip("No sample RAF.") }
        let source = try EditRenderer.Source(url: url)
        let back = EditRenderer.approximate(corrected, decodedWith: old, as: new, source: source)
        func at(_ image: CIImage, _ x: Int, _ y: Int) -> Float {
            EditRenderer.rgbaFloats(image, bounds: CGRect(x: x, y: y, width: 1, height: 1), colorSpace: EditRenderer.linearSRGB)[1]
        }
        XCTAssertEqual(at(back, 0, 100), at(grey, 0, 100), accuracy: 0.001)
        XCTAssertGreaterThan(at(corrected, 0, 100), at(grey, 0, 100) * 2)
    }

    /// Auto, the masks and the analysis measure the light the picture shows: with the lens's
    /// vignetting corrected when it has a profile, and the same decode for all three.
    func testMeasuringCorrectsTheLensVignetting() throws {
        guard let path = ProcessInfo.processInfo.environment["LIGHTSMITH_TEST_RAF"] else {
            throw XCTSkip("Set LIGHTSMITH_TEST_RAF to an X-T1 RAF to run this test.")
        }
        let source = try EditRenderer.Source(url: URL(fileURLWithPath: path))
        try XCTSkipIf(source.shadingProfile == nil, "The test RAF's lens has no profile.")
        let reading = PhotoReading(reference: source)
        XCTAssertTrue(reading.settings.usesLensShading)
        XCTAssertEqual(reading.settings.lensShading, EditSettings.defaultLensShading)
        XCTAssertTrue(reading.settings.sameDecode(as: ReferenceDecode.settings(for: source)))
        let auto = AutoAdjust.Scene.decodeSettings(for: EditSettings.unedited(source), on: source)
        XCTAssertTrue(auto.sameDecode(as: reading.settings))
    }
}
