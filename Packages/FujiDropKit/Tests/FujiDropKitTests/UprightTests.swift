import CoreImage
@testable import FujiDropKit
import simd
import XCTest

/// Straighten, Vertical and Horizontal as one warp (`Upright`).
final class UprightTests: XCTestCase {
    let size = CGSize(width: 600, height: 400)
    var extent: CGRect { CGRect(origin: .zero, size: size) }

    /// With no Vertical or Horizontal it's the turn, as before them.
    func testWithoutVerticalOrHorizontalItIsTheTurn() {
        XCTAssertNil(Upright(extent: extent, settings: EditSettings()), "no turn, no warp")
        let up = Upright(extent: extent, straighten: 7)!
        let t = Upright.turn(extent: extent, degrees: 7)
        XCTAssertEqual(up.affine, t)
        for p in [CGPoint(x: 0, y: 0), CGPoint(x: 600, y: 400), CGPoint(x: 123, y: 321)] {
            let a = up.apply(p), b = p.applying(t)
            XCTAssertEqual(a.x, b.x, accuracy: 1e-9)
            XCTAssertEqual(a.y, b.y, accuracy: 1e-9)
        }
    }

    /// A camera tipped up by 12°, as the pixels it'd record: Vertical 12 makes the building's
    /// edges upright again (each a straight up line), and Horizontal does the same for a camera
    /// turned right and a wall's level lines.
    func testUndoesTheCamerasTurn() {
        let f = Upright.focalPixels(35, extent: extent)
        let k = simd_double3x3(rows: [SIMD3(f, 0, 300), SIMD3(0, f, 200), SIMD3(0, 0, 1)])
        func pixel(_ camera: simd_double3x3, _ p: SIMD3<Double>) -> CGPoint {
            let q = k * camera.transpose * p
            return CGPoint(x: q.x / q.z, y: q.y / q.z)
        }
        // Tipped up: the camera's forward turns towards +y, Rx(−12°).
        let tipped = Upright.rotation(-12, axis: [1, 0, 0])
        let up = Upright(extent: extent, straighten: 0, vertical: 12, focal35: 35)!
        for x in [-2.0, -0.5, 1.5] {
            let xs = [-1.0, 0.5, 2.5].map { up.apply(pixel(tipped, SIMD3(x, $0, 8))).x }
            XCTAssertEqual(xs.max()! - xs.min()!, 0, accuracy: 1e-6, "a vertical edge at \(x)")
        }
        let before = [-1.0, 2.5].map { pixel(tipped, SIMD3(-2, $0, 8)).x }
        XCTAssertGreaterThan(abs(before[1] - before[0]), 1, "it leaned in before")
        // Turned right: forward towards +x, Ry(12°).
        let turned = Upright.rotation(12, axis: [0, 1, 0])
        let square = Upright(extent: extent, straighten: 0, horizontal: 12, focal35: 35)!
        for y in [-1.0, 0.3, 1.2] {
            let ys = [-2.0, 0.5, 2.5].map { square.apply(pixel(turned, SIMD3($0, y, 8))).y }
            XCTAssertEqual(ys.max()! - ys.min()!, 0, accuracy: 1e-6, "a level line at \(y)")
        }
    }

    /// Vertical widens the top; Horizontal brings the right side forward.
    func testDirections() {
        let v = Upright(extent: extent, straighten: 0, vertical: 10)!
        let top = v.apply(CGPoint(x: 600, y: 400)).x - v.apply(CGPoint(x: 0, y: 400)).x
        let bottom = v.apply(CGPoint(x: 600, y: 0)).x - v.apply(CGPoint(x: 0, y: 0)).x
        XCTAssertGreaterThan(top, bottom)
        let h = Upright(extent: extent, straighten: 0, horizontal: 10)!
        let right = h.apply(CGPoint(x: 600, y: 400)).y - h.apply(CGPoint(x: 600, y: 0)).y
        let left = h.apply(CGPoint(x: 0, y: 400)).y - h.apply(CGPoint(x: 0, y: 0)).y
        XCTAssertGreaterThan(right, left)
    }

    /// Shown Vertical widens the finished picture's top and shown Horizontal enlarges its right
    /// side, however it's turned or flipped: what's at the finished picture's top (right) edge
    /// spans less of the decoded picture than what's at its bottom (left).
    func testShownUprightFollowsTheTurnAndFlip() {
        func span(_ s: EditSettings, _ a: CGPoint, _ b: CGPoint) -> Double {
            let (p, q) = (EditRenderer.decodedPoint(a, settings: s, size: size, cropShown: false),
                          EditRenderer.decodedPoint(b, settings: s, size: size, cropShown: false))
            return hypot((p.x - q.x) * size.width, (p.y - q.y) * size.height)
        }
        for rotation in 0..<4 { for mirrored in [false, true] {
            var s = EditSettings()
            (s.rotation, s.mirrored, s.focal35) = (rotation, mirrored, 35)
            s.shownVertical = 10
            XCTAssertEqual(s.shownVertical, 10, accuracy: 1e-9)
            XCTAssertEqual(s.shownHorizontal, 0, accuracy: 1e-9)
            let top = span(s, CGPoint(x: 0.2, y: 0.1), CGPoint(x: 0.8, y: 0.1))
            let bottom = span(s, CGPoint(x: 0.2, y: 0.9), CGPoint(x: 0.8, y: 0.9))
            XCTAssertLessThan(top, bottom * 0.98, "vertical, rotation \(rotation) mirrored \(mirrored)")
            (s.shownVertical, s.shownHorizontal) = (0, 10)
            XCTAssertEqual(s.shownVertical, 0, accuracy: 1e-9)
            XCTAssertEqual(s.shownHorizontal, 10, accuracy: 1e-9)
            let right = span(s, CGPoint(x: 0.9, y: 0.2), CGPoint(x: 0.9, y: 0.8))
            let left = span(s, CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.1, y: 0.8))
            XCTAssertLessThan(right, left * 0.98, "horizontal, rotation \(rotation) mirrored \(mirrored)")
        } }
    }

    /// Warped, the picture still covers the frame, and is no larger than it needs to be: some
    /// corner of the frame lies on its edge.
    func testFillsTheFrame() {
        for (r, v, h, focal) in [(0.0, 15.0, 0.0, 35.0), (3, -8, 6, 27), (-4, 20, -12, 50), (0, 0, 25, 24),
                                    // A 13 mm-equivalent lens turned as far as it goes: eased back.
                                    (2, 30, 30, 13), (0, -30, -30, 15)] {
            let up = Upright(extent: extent, straighten: r, vertical: v, horizontal: h, focal35: focal)!
            let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 600, y: 0), CGPoint(x: 0, y: 400), CGPoint(x: 600, y: 400)]
            let back = corners.map(up.unapply)
            for p in back {
                XCTAssertTrue(extent.insetBy(dx: -1e-6, dy: -1e-6).contains(p), "\(r) \(v) \(h): \(p)")
            }
            let touching = back.map { min($0.x, $0.y, 600 - $0.x, 400 - $0.y) }.min()!
            XCTAssertEqual(touching, 0, accuracy: 1e-6, "\(r) \(v) \(h)")
        }
    }

    /// `shownPoint` undoes `decodedPoint` through the warp (a gradient's handles follow it).
    func testShownPointUndoesDecodedPoint() {
        var s = EditSettings()
        (s.straighten, s.vertical, s.horizontal, s.focal35, s.rotation) = (3, 10, -6, 27, 1)
        s.crop = .init(x: 0.2, y: 0.1, width: 0.5, height: 0.6)
        for cropShown in [false, true] {
            let shown = CGPoint(x: 0.3, y: 0.7)
            let decoded = EditRenderer.decodedPoint(shown, settings: s, size: size, cropShown: cropShown)
            let back = EditRenderer.shownPoint(decoded, settings: s, size: size, cropShown: cropShown)
            XCTAssertEqual(back.x, shown.x, accuracy: 1e-9)
            XCTAssertEqual(back.y, shown.y, accuracy: 1e-9)
        }
    }

    /// A wide lens turned far is eased back until every corner stays in front of the lens: its
    /// warped corners keep their places round the frame (the picture doesn't fold).
    func testWideLensDoesNotFold() {
        let up = Upright(extent: extent, straighten: 0, vertical: 30, horizontal: 30, focal35: 13)!
        let p = [CGPoint(x: 0, y: 0), CGPoint(x: 600, y: 0), CGPoint(x: 600, y: 400), CGPoint(x: 0, y: 400)].map(up.apply)
        for i in 0..<4 {
            let (a, b, c) = (p[i], p[(i + 1) % 4], p[(i + 2) % 4])
            let cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            XCTAssertGreaterThan(cross, 0, "corner \(i + 1) turns the wrong way")
        }
    }

    /// The lens is the photo's: Reset keeps it, and Geometry pasted from another photo (its
    /// Vertical and Horizontal) warps with this photo's lens; Geometry back at its start isn't a
    /// change.
    func testTheLensStaysWithThePhoto() {
        var here = EditSettings(), there = EditSettings()
        (here.focal35, there.focal35) = (23, 84)
        (there.vertical, there.horizontal) = (5, -3)
        XCTAssertEqual(here.cleared.focal35, 23)
        let fresh = here.cleared
        here.copy(.geometry, from: there)
        XCTAssertEqual([here.vertical, here.horizontal, here.focal35], [5, -3, 23])
        here.copy(.geometry, from: fresh)
        XCTAssertFalse(here.differs(in: .geometry, from: fresh))
    }

    func testDecodedPointUndoesTheWarpAndCrop() {
        var s = EditSettings()
        (s.straighten, s.vertical, s.horizontal, s.focal35) = (3, 10, -6, 27)
        s.crop = .init(x: 0.2, y: 0.1, width: 0.5, height: 0.6)
        let decoded = CGPoint(x: 0.4, y: 0.55)
        let moved = Upright(extent: extent, settings: s)!.apply(CGPoint(x: decoded.x * 600, y: (1 - decoded.y) * 400))
        let straight = CGPoint(x: moved.x / 600, y: 1 - moved.y / 400)
        let shown = CGPoint(x: (straight.x - 0.2) / 0.5, y: (straight.y - 0.1) / 0.6)
        let back = EditRenderer.decodedPoint(shown, settings: s, size: size, cropShown: true)
        XCTAssertEqual(back.x, decoded.x, accuracy: 1e-9)
        XCTAssertEqual(back.y, decoded.y, accuracy: 1e-9)
    }

    /// geometry() moves pixels where `Upright` says, keeps the size and leaves no empty corners.
    func testGeometryWarpsThePixels() throws {
        // A white dot on grey, opaque throughout.
        let (w, h) = (600, 400)
        var bytes = [UInt8](repeating: 128, count: w * h * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        let dot = (x: 400, y: 120) // top-left origin
        for y in dot.y - 2...dot.y + 2 { for x in dot.x - 2...dot.x + 2 {
            let i = (y * w + x) * 4
            (bytes[i], bytes[i + 1], bytes[i + 2]) = (255, 255, 255)
        } }
        let image = CIImage(bitmapData: Data(bytes), bytesPerRow: w * 4, size: size, format: .RGBA8, colorSpace: nil)
        var s = EditSettings()
        (s.straighten, s.vertical, s.horizontal) = (2, 12, -5)
        let out = EditRenderer.geometry(image, settings: s)
        XCTAssertEqual(out.extent, extent)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        CIContext(options: [.workingColorSpace: NSNull()])
            .render(out, toBitmap: &px, rowBytes: w * 4, bounds: extent, format: .RGBA8, colorSpace: nil)
        for (x, y) in [(1, 1), (w - 2, 1), (1, h - 2), (w - 2, h - 2)] {
            XCTAssertEqual(px[(y * w + x) * 4 + 3], 255, "corner \(x),\(y) filled")
        }
        // Where the dot went (Core Image's y is up).
        let moved = Upright(extent: extent, settings: s)!.apply(CGPoint(x: Double(dot.x) + 0.5, y: Double(h - dot.y) - 0.5))
        let (mx, my) = (Int(moved.x), h - 1 - Int(moved.y))
        XCTAssertGreaterThan(px[(my * w + mx) * 4], 220, "the dot at \(mx),\(my)")
        XCTAssertLessThan(px[(dot.y * w + dot.x) * 4], 160, "not where it was")
    }

    /// Only edits with Vertical or Horizontal are saved as version 21; they round-trip.
    func testSavedVersion() throws {
        func version(_ s: EditSettings) throws -> Int? {
            try (JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])?["version"] as? Int
        }
        var s = EditSettings()
        s.straighten = 2
        XCTAssertEqual(try version(s), 13)
        (s.vertical, s.focal35) = (6, 27)
        XCTAssertEqual(try version(s), 21)
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":13,"straighten":2}"#.utf8)))
        XCTAssertEqual([old.vertical, old.horizontal, old.focal35], [0, 0, 0])
    }
}
