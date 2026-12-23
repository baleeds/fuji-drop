@testable import LightsmithKit
import CoreImage
import XCTest

/// `LensDistortion` against Lensfun's own mapping (lensfunpy 1.18 on the X-T1, a 4896×3264 frame,
/// scale 1, Dec 21): where a pixel of the corrected picture is taken from. Lensfun's pixel (x, y)
/// is our (x + ½, y + ½).
final class LensDistortionTests: XCTestCase {
    static let frame = CGRect(x: 0, y: 0, width: 4896, height: 3264)
    static let xf23 = "XF23mmF2 R WR", zoom = "XF18-55mmF2.8-4 R LM OIS"

    func warp(_ lens: String, focal: Double, amount: Double = 1, scale: Double? = 1) throws -> LensDistortion.Warp {
        let profile = try XCTUnwrap(LensDistortion.profile(lens: lens, maker: "FUJIFILM", focal: focal))
        return try XCTUnwrap(LensDistortion.Warp(profile: profile, amount: amount, extent: Self.frame, scale: scale))
    }

    func check(_ w: LensDistortion.Warp, _ cases: [((Double, Double), (Double, Double))], accuracy: Double, file: StaticString = #filePath, line: UInt = #line) {
        for ((x, y), (sx, sy)) in cases {
            let q = w.source(CGPoint(x: x + 0.5, y: y + 0.5))
            XCTAssertEqual(q.x, sx + 0.5, accuracy: accuracy, "x of (\(x), \(y))", file: file, line: line)
            XCTAssertEqual(q.y, sy + 0.5, accuracy: accuracy, "y of (\(x), \(y))", file: file, line: line)
        }
    }

    func testMatchesLensfun() throws {
        // Corner, long edge's middle, short edge's middle (r = 1: unmoved), between.
        check(try warp(Self.xf23, focal: 23), [((0, 0), (-21.01, -14.0)), ((0, 1632), (4.81, 1632.03)), ((2448, 0), (2447.98, 0)),
                                               ((3672, 1632), (3677.28, 1632.03)), ((1000, 800), (1000.5, 800.34))], accuracy: 0.1)
        check(try warp(Self.zoom, focal: 18), [((0, 0), (111.67, 74.44)), ((0, 1632), (75.03, 1632.01)), ((2448, 0), (2447.98, -0.01)),
                                               ((3672, 1632), (3687.35, 1632.04)), ((1000, 800), (1001.9, 801.15))], accuracy: 0.1)
    }

    /// Between measured focal lengths (22.3 and 27.7 on the zoom) we blend linearly; Lensfun
    /// interpolates its own way. Within a few pixels on a 4896-pixel frame.
    func testZoomBetweenFocalLengths() throws {
        check(try warp(Self.zoom, focal: 26), [((0, 0), (-19.64, -13.09)), ((0, 1632), (1.48, 1632.03)), ((3672, 1632), (3673.29, 1632.03))],
              accuracy: 4)
    }

    func testRoundTrip() throws {
        let w = try warp(Self.zoom, focal: 18, scale: nil)
        for p in [CGPoint(x: 10, y: 20), CGPoint(x: 2448, y: 1632), CGPoint(x: 4800, y: 3000), CGPoint(x: 1234, y: 3200)] {
            let back = w.output(w.source(p))
            XCTAssertEqual(back.x, p.x, accuracy: 0.01)
            XCTAssertEqual(back.y, p.y, accuracy: 0.01)
        }
    }

    /// Enlarged just enough that every edge point comes from inside the photo: the XF 23mm's
    /// corners reach 25 px out (about 0.9 %).
    func testFillsTheFrame() throws {
        let w = try warp(Self.xf23, focal: 23, scale: nil)
        XCTAssertEqual(w.scale, 1.009, accuracy: 0.003)
        let e = Self.frame
        for p in [CGPoint(x: 0, y: 0), CGPoint(x: e.maxX, y: e.maxY), CGPoint(x: 0, y: e.midY), CGPoint(x: e.midX, y: 0)] {
            XCTAssert(e.insetBy(dx: -1.01, dy: -1.01).contains(w.source(p)), "\(p) → \(w.source(p))")
        }
        // Half the amount: about half the move.
        let half = try warp(Self.xf23, focal: 23, amount: 0.5)
        let full = try warp(Self.xf23, focal: 23)
        let p = CGPoint(x: 0.5, y: 0.5)
        XCTAssertEqual(half.source(p).x - p.x, (full.source(p).x - p.x) / 2, accuracy: 0.05)
    }

    /// The kernel takes each pixel from `source`: on a ramp whose red is x / width (green: down from
    /// the top), a pixel's red is its source's x / width.
    func testKernelTakesPixelsFromTheirSource() throws {
        let (wd, ht) = (600, 400)
        var px = [Float](repeating: 1, count: wd * ht * 4)
        for y in 0..<ht {
            for x in 0..<wd {
                let i = (y * wd + x) * 4
                (px[i], px[i + 1], px[i + 2]) = ((Float(x) + 0.5) / Float(wd), (Float(y) + 0.5) / Float(ht), 0)
            }
        }
        let ramp = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: wd * 16,
                           size: CGSize(width: wd, height: ht), format: .RGBAf, colorSpace: nil)
        let profile = try XCTUnwrap(LensDistortion.profile(lens: Self.zoom, maker: "FUJIFILM", focal: 18))
        let w = try XCTUnwrap(LensDistortion.Warp(profile: profile, amount: 1, extent: ramp.extent))
        let out = w.apply(ramp)
        XCTAssertEqual(out.extent, ramp.extent)
        for (x, y) in [(5, 5), (5, 200), (300, 5), (590, 390), (150, 100), (300, 200)] {
            let v = EditRenderer.rgbaFloats(out, bounds: CGRect(x: x, y: y, width: 1, height: 1), colorSpace: EditRenderer.linearSRGB)
            let q = w.source(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
            XCTAssertEqual(Double(v[0]), min(max(q.x / Double(wd), 0.5 / Double(wd)), 1 - 0.5 / Double(wd)), accuracy: 0.002, "(\(x), \(y))")
            // A bitmap's first row is the top; Core Image's y counts from the bottom.
            XCTAssertEqual(Double(v[1]), 1 - min(max(q.y / Double(ht), 0.5 / Double(ht)), 1 - 0.5 / Double(ht)), accuracy: 0.003, "(\(x), \(y))")
        }
    }

    /// A point drawn on the finished picture lands where the photo shows it there, through
    /// Distortion and Straighten, and back.
    func testPointsThroughTheGeometry() throws {
        var s = EditSettings()
        s.distortionProfile = LensDistortion.profile(lens: Self.zoom, maker: "FUJIFILM", focal: 18)
        s.lensDistortion = 1
        s.straighten = 2
        let size = CGSize(width: 600, height: 400)
        for p in [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.9, y: 0.3)] {
            let decoded = EditRenderer.decodedPoint(p, settings: s, size: size, cropShown: true)
            let shown = EditRenderer.shownPoint(decoded, settings: s, size: size, cropShown: true)
            XCTAssertEqual(shown.x, p.x, accuracy: 1e-4)
            XCTAssertEqual(shown.y, p.y, accuracy: 1e-4)
        }
        // Distortion alone moves a corner's point: the corrected corner shows more of the inside.
        var only = s
        only.straighten = 0
        let corner = EditRenderer.decodedPoint(CGPoint(x: 0.02, y: 0.02), settings: only, size: size, cropShown: true)
        XCTAssertGreaterThan(corner.x, 0.02)
        XCTAssertGreaterThan(corner.y, 0.02)
    }

    /// New edits start with all of it, with their photo's profile kept; earlier edits open at none;
    /// saved as 36; the Detail tool's; a profile kept through Reset and saving.
    func testDistortionInTheEdit() throws {
        XCTAssertEqual(EditSettings().lensDistortion, 0)
        XCTAssertEqual(EditSettings().cleared.lensDistortion, 0, "no profile: none")
        let old = try JSONDecoder().decode(EditSettings.self, from: Data(#"{"version": 35}"#.utf8))
        XCTAssertEqual(old.lensDistortion, 0)
        XCTAssertNil(old.distortionProfile)
        var s = EditSettings()
        s.distortionProfile = LensDistortion.profile(lens: Self.xf23, focal: 23)
        XCTAssertLessThan(s.forStorage.version, 36, "a profile alone changes nothing")
        s.lensDistortion = 0.6
        XCTAssertEqual(s.forStorage.version, 36)
        let back = try JSONDecoder().decode(EditSettings.self, from: try JSONEncoder().encode(s))
        XCTAssertEqual(back.lensDistortion, 0.6)
        XCTAssertEqual(back.distortionProfile, s.distortionProfile)
        XCTAssertEqual(s.cleared.distortionProfile, s.distortionProfile)
        XCTAssertEqual(s.cleared.lensDistortion, EditSettings.defaultLensDistortion)
        XCTAssertEqual(s.before.lensDistortion, 0.6, "Before keeps the edit's framing")
        XCTAssertTrue(s.differs(in: .detail, from: EditSettings()))
        var other = s
        other.lensDistortion = 1
        XCTAssertTrue(s.sameDecode(as: other), "the amount is geometry, after the decode")
        XCTAssertFalse(s.sameDecode(as: EditSettings()), "using it turns the decoder's own correction off")
    }
}
