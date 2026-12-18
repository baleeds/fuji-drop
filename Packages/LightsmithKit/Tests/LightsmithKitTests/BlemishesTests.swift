import CoreImage
@testable import LightsmithKit
import XCTest

/// Face Enhance's Blemishes (`Blemishes`, `EditRenderer.smoothSkin`), without photos.
final class BlemishesTests: XCTestCase {
    // MARK: The edit

    func testSavedAsVersion33OnlyWhenUsed() throws {
        var s = EditSettings()
        s.faceSkin = 0.4
        XCTAssertLessThan(s.forStorage.version, EditSettings.blemishesVersion, "Smooth Skin alone keeps its old key and version")
        s.faceBlemishes = 0.6
        XCTAssertEqual(s.forStorage.version, EditSettings.blemishesVersion)
        XCTAssertTrue(s.usesFaces)
        let back = try XCTUnwrap(EditSettings.decode(try s.encoded()))
        XCTAssertEqual([back.faceSkin, back.faceBlemishes], [0.4, 0.6])
        let changes = AutoAdjust.changes(from: EditSettings(), to: s, asShot: (5000, 0))
        XCTAssertEqual(changes.first { $0.tool == "Face Enhance" && $0.name == "Blemishes" }?.after, "60")
        var only = EditSettings()
        only.faceBlemishes = 0.3
        XCTAssertTrue(only.usesFaces, "Blemishes alone needs the face parts")
        only.clearFaceEnhance()
        XCTAssertFalse(only.usesFaces)
    }

    func testAnOlderEditOpensWithout() throws {
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":32,"faceSkin":0.2}"#.utf8)))
        XCTAssertEqual(old.faceBlemishes, 0)
        XCTAssertEqual(old.faceSkin, 0.2)
    }

    func testAutoSetsItWithFaces() {
        let (s, _) = AutoAdjust.regions(.init(faces: 1, subject: true), on: EditSettings())
        XCTAssertEqual(s.faceBlemishes, AutoRegionTuning.faceBlemishes)
        XCTAssertEqual(AutoAdjust.regions(.init(faces: 0, subject: true), on: EditSettings()).0.faceBlemishes, 0)
    }

    // MARK: Finding them

    /// Even skin on a 300-px grid, the face 250 wide: a small red spot, a brown one (a mole) and a
    /// long thin red line (a crease, a scratch).
    func testFindsSmallRedSpotsOnly() {
        let n = 300
        var rgb = [Float](repeating: 0, count: n * n * 3), skin = [Float](repeating: 0, count: n * n)
        func disc(_ x: Int, _ y: Int, _ cx: Int, _ cy: Int, _ r: Int) -> Bool { (x - cx) * (x - cx) + (y - cy) * (y - cy) <= r * r }
        for y in 0..<n { for x in 0..<n {
            let i = y * n + x
            var c: SIMD3<Float> = [0.30, 0.20, 0.16]
            if disc(x, y, 150, 120, 3) { c *= [1.5, 0.9, 1] }
            if disc(x, y, 100, 180, 3) { c *= [0.9, 0.85, 0.7] }
            if y == 220, (90..<190).contains(x) { c *= [1.5, 1, 1] }
            (rgb[i * 3], rgb[i * 3 + 1], rgb[i * 3 + 2]) = (c.x, c.y, c.z)
            skin[i] = (10..<290).contains(x) && (10..<290).contains(y) ? 1 : 0
        } }
        let heal = Blemishes.find(rgb: rgb, skin: skin, avoid: [Float](repeating: 0, count: n * n), width: n, height: n, faceWidth: 250)
        XCTAssertGreaterThan(heal[120 * n + 150], 0.9, "the red spot")
        XCTAssertLessThan(heal[180 * n + 100], 0.05, "not the mole")
        XCTAssertLessThan(heal[220 * n + 140], 0.05, "not the line")
        XCTAssertEqual(heal[60 * n + 60], 0, "not the even skin")

        let avoided = Blemishes.find(rgb: rgb, skin: skin, avoid: Blemishes.discs([(CGPoint(x: 150, y: 120), 15)], n, n),
                                     width: n, height: n, faceWidth: 250)
        XCTAssertLessThan(avoided[120 * n + 150], 0.05, "not where it's told to avoid (the nose)")
    }

    func testFindsTheSameUnderexposed() {
        let n = 200
        var rgb = [Float](repeating: 0, count: n * n * 3), skin = [Float](repeating: 1, count: n * n)
        for y in 0..<n { for x in 0..<n {
            let i = y * n + x
            var c: SIMD3<Float> = [0.30, 0.20, 0.16]
            if (x - 100) * (x - 100) + (y - 100) * (y - 100) <= 4 { c *= [1.5, 0.9, 1] }
            (rgb[i * 3], rgb[i * 3 + 1], rgb[i * 3 + 2]) = (c.x, c.y, c.z)
        } }
        let bright = Blemishes.find(rgb: rgb, skin: skin, avoid: [Float](repeating: 0, count: n * n), width: n, height: n, faceWidth: 200)
        let dark = Blemishes.find(rgb: rgb.map { $0 / 16 }, skin: skin, avoid: [Float](repeating: 0, count: n * n),
                                  width: n, height: n, faceWidth: 200)
        XCTAssertGreaterThan(bright[100 * n + 100], 0.9)
        XCTAssertEqual(dark[100 * n + 100], bright[100 * n + 100], accuracy: 0.02, "four stops under, the same spot")
    }

    // MARK: Healing

    func testHealFillsASpotFromTheSkinRoundIt() {
        let n = 160, e = CGRect(x: 0, y: 0, width: n, height: n)
        var px = [Float](repeating: 0, count: n * n * 4), heal = [Float](repeating: 0, count: n * n)
        for y in 0..<n { for x in 0..<n {
            let i = y * n + x, d2 = (x - 80) * (x - 80) + (y - 80) * (y - 80)
            let spot: Float = d2 <= 16 ? 1 : 0
            (px[i * 4], px[i * 4 + 1], px[i * 4 + 2], px[i * 4 + 3]) = (0.30 * (1 + 0.6 * spot), 0.20 * (1 - 0.2 * spot), 0.16, 1)
            heal[i] = d2 <= 49 ? 1 : 0
        } }
        let image = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: n * 16, size: e.size,
                            format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        let skin = CIImage(color: .white).cropped(to: e)
        let map = EditRenderer.lumaImage(heal, width: n, height: n)
        let none = EditRenderer.smoothSkin(image, faceWidth: 300, amount: 0, blemishes: 0, heal: map, skin: skin)
        let out = EditRenderer.smoothSkin(image, faceWidth: 300, amount: 0, blemishes: 1, heal: map, skin: skin)
        let a = EditRenderer.rgbaFloats(none, bounds: e, colorSpace: EditRenderer.linearSRGB)
        let b = EditRenderer.rgbaFloats(out, bounds: e, colorSpace: EditRenderer.linearSRGB)
        let centre = (80 * n + 80) * 4, far = (20 * n + 20) * 4
        XCTAssertEqual(a[centre], 0.48, accuracy: 0.01, "off, the spot as it was")
        XCTAssertEqual(b[centre], 0.30, accuracy: 0.015, "healed: red as the skin round it")
        XCTAssertEqual(b[centre + 1], 0.20, accuracy: 0.01, "and green")
        XCTAssertEqual(b[far], a[far], accuracy: 0.002, "the skin away from it untouched")
    }
}
