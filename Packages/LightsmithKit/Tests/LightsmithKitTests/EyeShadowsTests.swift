import CoreImage
@testable import LightsmithKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Brow Shadow and Under Eyes (`EyeShadows`, docs/EYE-SHADOWS-PLAN.md).
final class EyeShadowsTests: XCTestCase {
    // MARK: The edit

    func testSavedAsVersion31OnlyWhenUsed() throws {
        var s = EditSettings()
        XCTAssertLessThan(s.forStorage.version, EditSettings.eyeShadowsVersion)
        (s.faceBrowShadow, s.faceUnderEyes) = (1, 0.5)
        XCTAssertEqual(s.forStorage.version, EditSettings.eyeShadowsVersion)
        XCTAssertTrue(s.usesFaces, "they need the face parts")
        let back = try XCTUnwrap(EditSettings.decode(try s.encoded()))
        XCTAssertEqual([back.faceBrowShadow, back.faceUnderEyes], [1, 0.5])
        let changes = AutoAdjust.changes(from: EditSettings(), to: s, asShot: (5000, 0))
        XCTAssertEqual(changes.first { $0.tool == "Face Enhance" && $0.name == "Brow Shadow" }?.after, "100")
        XCTAssertEqual(changes.first { $0.tool == "Face Enhance" && $0.name == "Under Eyes" }?.after, "50")
        var off = s
        off.clearFaceEnhance()
        XCTAssertFalse(off.usesFaces)
    }

    func testAnOlderEditOpensWithoutThem() throws {
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":30,"faceSkin":0.2}"#.utf8)))
        XCTAssertEqual([old.faceBrowShadow, old.faceUnderEyes], [0, 0])
        XCTAssertEqual(old.faceSkin, 0.2)
    }

    func testAutoSetsThemOnFaces() {
        let (s, _) = AutoAdjust.regions(.init(faces: 1, subject: true), on: EditSettings())
        XCTAssertEqual(s.faceBrowShadow, AutoRegionTuning.faceBrowShadow)
        XCTAssertEqual(s.faceUnderEyes, AutoRegionTuning.faceUnderEyes)
        let (none, _) = AutoAdjust.regions(.init(sky: 0.4), on: EditSettings())
        XCTAssertEqual([none.faceBrowShadow, none.faceUnderEyes], [0, 0])
    }

    // MARK: The lifts, on a made-up face

    /// A 240-px grid, the face 160 wide: the region a band across the middle (rows 80…160), its
    /// top half above the eye line; the reference all round it.
    private func masks() -> EyeShadows.Masks {
        let w = 240, h = 240
        var region = [Float](repeating: 0, count: w * h), upper = region, ring = region
        let skin = [Float](repeating: 1, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let inside = (80..<160).contains(y) && (40..<200).contains(x)
                region[i] = inside ? 1 : 0
                ring[i] = inside ? 0 : 1
                upper[i] = y < 120 ? 1 : 0
            }
        }
        let feathered = EyeShadows.blur(region, w, h, 4)
        return EyeShadows.Masks(width: w, height: h, faceWidth: 160, region: feathered, skin: skin, upper: upper,
                                ring: ring, outline: [])
    }

    /// Flat skin at `level` (linear), darkened by `stops` × `shade` (0…1 per pixel).
    private func picture(level: Float = 0.2, shade: (Int, Int) -> Float = { _, _ in 0 }, stops: Float = 0) -> [Float] {
        var rgb = [Float](repeating: 0, count: 240 * 240 * 3)
        for y in 0..<240 {
            for x in 0..<240 {
                let v = level * exp2(-stops * shade(x, y))
                // A skin colour: red over green over blue.
                rgb[(y * 240 + x) * 3] = v * 1.25; rgb[(y * 240 + x) * 3 + 1] = v; rgb[(y * 240 + x) * 3 + 2] = v * 0.8
            }
        }
        return rgb
    }

    private func mean(_ v: [Float], rows: Range<Int>, columns: Range<Int> = 70..<170, stride: Int = 1) -> Float {
        var sum: Float = 0, n: Float = 0
        for y in rows { for x in columns { sum += v[(y * 240 + x) * stride]; n += 1 } }
        return sum / n
    }

    func testEvenLightIsLeftAlone() {
        let l = EyeShadows.lifts(rgb: picture(), width: 240, height: 240, masks: masks())
        XCTAssertLessThan((l.upper + l.lower).map(abs).max() ?? 1, 0.01)
    }

    /// An overhead-sun shadow over the band, a stop deep: mostly lifted on both sides of the eye
    /// line, never past where it was (85 % of the shortfall at most).
    func testAShadowIsLifted() {
        let band: (Int, Int) -> Float = { x, y in (80..<160).contains(y) && (40..<200).contains(x) ? 1 : 0 }
        let l = EyeShadows.lifts(rgb: picture(shade: band, stops: 1), width: 240, height: 240, masks: masks())
        let above = mean(l.upper, rows: 92..<112), below = mean(l.lower, rows: 128..<148)
        print(String(format: "lift above %.2f, below %.2f stops", above, below))
        XCTAssertGreaterThan(above, 0.7)
        XCTAssertGreaterThan(below, 0.7)
        XCTAssertLessThanOrEqual(max(l.upper.max() ?? 0, l.lower.max() ?? 0), 0.86)
        XCTAssertEqual(mean(l.lower, rows: 92..<112), 0, accuracy: 0.01, "above the eye line is Brow Shadow's")
    }

    /// The shadow keeps its shape: deeper at one end than the other, both ends lose the same
    /// share of it (the pixels keep their relationship to each other).
    func testTheShadowKeepsItsShape() {
        let ramp: (Int, Int) -> Float = { x, y in
            (80..<160).contains(y) && (40..<200).contains(x) ? 0.5 + 0.5 * Float(x - 40) / 160 : 0
        }
        let l = EyeShadows.lifts(rgb: picture(shade: ramp, stops: 1), width: 240, height: 240, masks: masks())
        func at(_ cols: Range<Int>) -> Float {
            var sum: Float = 0, count: Float = 0
            for y in 92..<112 { for x in cols { sum += l.upper[y * 240 + x]; count += 1 } }
            return sum / count
        }
        let light = at(80..<90) / ramp(85, 100), dark = at(150..<160) / ramp(155, 100)
        print(String(format: "share of the shadow taken: light end %.2f, dark end %.2f", light, dark))
        XCTAssertEqual(light, dark, accuracy: 0.08)
    }

    /// Light shading above the eye line is what an upper lid has in good light: left alone.
    func testTheAllowanceAboveTheEye() {
        let lid: (Int, Int) -> Float = { x, y in (80..<120).contains(y) && (40..<200).contains(x) ? 1 : 0 }
        let l = EyeShadows.lifts(rgb: picture(shade: lid, stops: 0.3), width: 240, height: 240, masks: masks())
        XCTAssertLessThan(max(l.upper.max() ?? 1, l.lower.max() ?? 1), 0.02)
    }

    /// Lashes and the lid crease are thin and dark: not lighting, nothing lifted.
    func testThinDarkLinesAreNotShadow() {
        let lines: (Int, Int) -> Float = { _, y in y == 100 || y == 101 || y == 140 ? 1 : 0 }
        let l = EyeShadows.lifts(rgb: picture(shade: lines, stops: 2), width: 240, height: 240, masks: masks())
        XCTAssertLessThan(max(l.upper.max() ?? 1, l.lower.max() ?? 1), 0.05)
    }

    /// Under the eye a purple shadow comes back to the skin's colour; above it colour is never
    /// touched (eyeshadow).
    func testColourOnlyBelowTheEye() {
        var rgb = picture()
        for y in 80..<160 { for x in 40..<200 {
            let i = (y * 240 + x) * 3
            (rgb[i], rgb[i + 1], rgb[i + 2]) = (rgb[i] * 0.5, rgb[i + 1] * 0.42, rgb[i + 2] * 0.55)
        } }
        let l = EyeShadows.lifts(rgb: rgb, width: 240, height: 240, masks: masks())
        // Blue was raised against luminance: it's brought down below the eye, kept above.
        XCTAssertLessThan(mean(l.colour.enumerated().filter { $0.offset % 3 == 2 }.map(\.element), rows: 128..<148), -0.05)
        XCTAssertEqual(mean(l.colour.enumerated().filter { $0.offset % 3 == 2 }.map(\.element), rows: 92..<112), 0, accuracy: 0.001)
    }

    // MARK: Creases

    /// A 300-px patch of skin, the face 600 wide (crease scale 12 px, pores 2), with a little
    /// texture, a crease (a dark line 6 px wide, 0.5 stops) and a freckle (a dot 10 px across, as
    /// dark).
    private func creasePatch(crease: Bool = true, freckle: Bool = true) -> [Float] {
        let n = 300
        var rng = SystemRandomNumberGenerator()
        var L = [Float](repeating: -2, count: n * n)
        for i in 0..<(n * n) { L[i] += Float.random(in: -0.04...0.04, using: &rng) }
        for y in 0..<n {
            for x in 0..<n {
                let i = y * n + x
                if crease, (147...152).contains(y), (60..<240).contains(x) { L[i] -= 0.5 }
                if freckle, (x - 150) * (x - 150) + (y - 60) * (y - 60) <= 25 { L[i] -= 0.5 }
            }
        }
        return L
    }

    func testACreaseIsLiftedAndAFreckleIsNot() {
        let n = 300
        let depth = EyeShadows.creaseDepth(creasePatch(), width: n, height: n, faceWidth: 600,
                                           reach: [Float](repeating: 1, count: n * n))
        let onCrease = depth[150 * n + 150], onFreckle = depth[60 * n + 150], onSkin = depth[230 * n + 150]
        print(String(format: "crease %.2f, freckle %.2f, skin %.2f stops", onCrease, onFreckle, onSkin))
        XCTAssertGreaterThan(onCrease, 0.3)
        XCTAssertLessThan(onFreckle, 0.05)
        XCTAssertEqual(onSkin, 0, accuracy: 0.01)
    }

    /// Skin with only its texture: nothing stands out of it, nothing is lifted.
    func testTextureAloneIsLeftAlone() {
        let n = 300
        let depth = EyeShadows.creaseDepth(creasePatch(crease: false, freckle: false), width: n, height: n, faceWidth: 600,
                                           reach: [Float](repeating: 1, count: n * n))
        XCTAssertLessThan(depth.max() ?? 1, 0.05)
    }

    /// A face's grids are kept only when measured over the whole frame: a zoomed view's decode
    /// is the area it shows, stretched past it.
    func testGridsAreKeptFromTheWholeFrame() {
        let kept = FaceParts.Kept()
        let grid = EyeShadows.Grid(width: 1, height: 1, origin: .zero, scale: 1, upper: [0], lower: [0], colour: [0, 0, 0],
                                   strength: 0.5, face: 0)
        XCTAssertEqual(kept.eyeShadows(wholeFrame: false) { [grid] }.count, 1)
        XCTAssertEqual(kept.eyeShadows(wholeFrame: true) { [] }.count, 0, "a zoomed view's grids aren't kept")
        XCTAssertEqual(kept.eyeShadows(wholeFrame: false) { [grid, grid] }.count, 0, "the whole frame's are, for every view")
    }

    func testAGridLiesWhereItWasMeasured() {
        let grid = EyeShadows.Grid(width: 100, height: 50, origin: CGPoint(x: 200, y: 100), scale: 0.5,
                                   upper: [], lower: [], colour: [], strength: 0, face: 0)
        let picture = CGRect(x: 0, y: 0, width: 1000, height: 800)
        // The same picture rendered twice the size: 200 × 100 picture pixels at (200, 100) from the
        // top, i.e. y 600…700 from the bottom, doubled.
        let place = EyeShadows.placement(of: grid, picture: picture, render: CGRect(x: 0, y: 0, width: 2000, height: 1600))
        XCTAssertEqual(place.rect, CGRect(x: 400, y: 1200, width: 400, height: 200))
        // The grid's top-right corner (Core Image coordinates on the grid) at the rect's.
        XCTAssertEqual(CGPoint(x: 100, y: 50).applying(place.transform), CGPoint(x: 800, y: 1400))
    }

    // MARK: Real photos

    /// Brow Shadow and Under Eyes on real faces: the eye region brighter, the rest as it was. Set
    /// `LIGHTSMITH_TEST_FACES` to image paths, and `LIGHTSMITH_TEST_OUT` to keep before | after
    /// crops with the region outlined.
    func testRealPhotos() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["LIGHTSMITH_TEST_FACES"] else { throw XCTSkip("Set LIGHTSMITH_TEST_FACES to image paths.") }
        for path in list.split(separator: ",").map(String.init) {
            let image = try XCTUnwrap(CIImage(contentsOf: URL(fileURLWithPath: path)))
            let k = EditAnalysis.decodeLongEdge / max(image.extent.width, image.extent.height)
            let small = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(small, from: small.extent.integral, format: .RGBA8,
                                                                       colorSpace: SRGB.space))
            let picture = CIImage(cgImage: cg)
            guard let faces = try FaceParts.measure(cg) else { print("\(path): no faces"); continue }
            let guide = EditRenderer.maskGuide(picture)
            let grids = EyeShadows.measure(faces, guide: guide, picture: picture.extent)
            let after = EyeShadows.apply(picture, guide: guide, faces: faces, brow: 1, under: 1)
            let name = (path as NSString).lastPathComponent
            for grid in grids {
                let n = Float(grid.width * grid.height)
                print(String(format: "%@: grid %d×%d, Brow Shadow mean %.3f max %.2f, Under Eyes mean %.3f max %.2f stops",
                             name, grid.width, grid.height, grid.upper.reduce(0, +) / n, grid.upper.max() ?? 0,
                             grid.lower.reduce(0, +) / n, grid.lower.max() ?? 0))
                XCTAssertLessThanOrEqual(max(grid.upper.max() ?? 0, grid.lower.max() ?? 0), Float(EyeShadowTuning.maxLift))
            }
            // Away from faces nothing changes: the top-left corner.
            let corner = CGRect(x: 0, y: picture.extent.height - 40, width: 40, height: 40)
            let a0 = EditRenderer.rgbaFloats(picture, bounds: corner, colorSpace: SRGB.space)
            let a1 = EditRenderer.rgbaFloats(after, bounds: corner, colorSpace: SRGB.space)
            XCTAssertEqual(zip(a0, a1).map { abs($0 - $1) }.max() ?? 1, 0, accuracy: 0.002)
            if let out = env["LIGHTSMITH_TEST_OUT"], let face = faces.faces.max(by: { $0.width < $1.width }) {
                let b = face.bounds.insetBy(dx: -face.width * 0.2, dy: -face.width * 0.1)
                let ci = CGRect(x: b.minX, y: picture.extent.height - b.maxY, width: b.width, height: b.height * 0.7).integral
                let pair = picture.cropped(to: ci).transformed(by: CGAffineTransform(translationX: -ci.minX, y: -ci.minY))
                    .composited(over: after.cropped(to: ci).transformed(by: CGAffineTransform(translationX: ci.width + 8 - ci.minX, y: -ci.minY)))
                    .transformed(by: CGAffineTransform(scaleX: 2, y: 2))
                let cgOut = try XCTUnwrap(EditRenderer.context.createCGImage(pair, from: pair.extent.integral, format: .RGBA8, colorSpace: SRGB.space))
                let url = URL(fileURLWithPath: "\(out)/eyeshadows-\(name).jpg")
                let d = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(d, cgOut, nil)
                XCTAssertTrue(CGImageDestinationFinalize(d))
            }
        }
    }
}
